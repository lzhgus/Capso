#!/usr/bin/env python3
"""Generate the Sparkle appcast from Markdown release notes (stdlib only).

With --release-body, print the notes as Markdown with the "More Mac Apps"
section appended instead, for use as the GitHub Release body.
"""
import argparse
import html
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path
from urllib.parse import urlsplit

# Single source for the appcast footer and the GitHub Release section.
# Add one (name, url, tagline) row per app.
MORE_APPS = [
    ("MacQuit", "https://lzhgus.com/app/macquit",
     "Quit, force quit, and manage running Mac apps from the menu bar"),
    ("Shiguang 拾光", "https://shiguang.lzhgus.com/",
     "Photo viewer that shrinks images with no visible difference"),
    ("Daydreamer", "https://lzhgus.com/app/daydreamer",
     "Open-source eye-care breaks and screen softening for macOS"),
    ("MacWard", "https://macward.lzhgus.com/",
     "Open-source app that shows what AI coding tools can do on your Mac"),
    ("lzhgus.com", "https://lzhgus.com/",
     "Explore all native macOS apps by the author"),
]
MORE_APPS_HEADING = "More Mac Apps by the Author"

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
FEED_URL = "https://lzhgus.github.io/Capso/appcast.xml"

STYLE = """<style>
  :root { color-scheme: light dark; }
  body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; font-size: 13px; line-height: 1.5; margin: 12px 16px; color: #1d1d1f; overflow-wrap: break-word; }
  h2 { font-size: 15px; margin: 0 0 8px; }
  h3 { font-size: 13px; margin: 14px 0 4px; }
  p { margin: 6px 0; }
  ul { margin: 6px 0 12px; padding-left: 18px; }
  li { margin: 5px 0; }
  a { color: #0066cc; text-decoration: none; }
  code { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12px; background: rgba(128,128,128,0.14); padding: 1px 4px; border-radius: 4px; }
  .footer { margin-top: 16px; padding-top: 10px; border-top: 1px solid rgba(128,128,128,0.22); font-size: 12px; color: #6e6e73; }
  @media (prefers-color-scheme: dark) {
    body { color: #f5f5f7; }
    a { color: #4da6ff; }
    .footer { color: #a1a1a6; }
  }
</style>"""

INLINE = re.compile(
    r"`(?P<code>[^`]+)`"
    r"|\*\*(?P<bold>.+?)\*\*"
    r"|\*(?P<em>[^*\s](?:[^*]*[^*\s])?)\*"
    r"|\[(?P<text>[^\[\]]+)\]\((?P<href>[^()\s]*(?:\([^()\s]*\)[^()\s]*)*)\)"
    r"|(?P<bare>https?://[^\s<>\"'`*]*[^\s<>\"'`*.,;:!?)\]])"
)
PULL_REQUEST = re.compile(r"https://github\.com/[\w.-]+/[\w.-]+/pull/(\d+)")
HEADING = re.compile(r"(#{1,6})\s+(.+)")
BULLET = re.compile(r"( *)[-*]\s+(.+)")
RULE = re.compile(r"\s*([-*_])(\s*\1){2,}\s*")
MORE_APPS_SECTION = re.compile(
    rf"^#{{1,6}}[ \t]+{re.escape(MORE_APPS_HEADING)}[ \t]*$.*", re.I | re.M | re.S
)


def is_web_url(url):
    try:
        parts = urlsplit(url)
    except ValueError:
        return False
    return parts.scheme in ("http", "https") and bool(parts.netloc)


def link(url, label_html):
    return f'<a href="{html.escape(url)}">{label_html}</a>'


def render_inline(text, links=True):
    out, pos = [], 0
    for m in INLINE.finditer(text):
        out.append(html.escape(text[pos:m.start()]))
        pos = m.end()
        if m["code"] is not None:
            out.append(f"<code>{html.escape(m['code'])}</code>")
        elif m["bold"] is not None:
            out.append(f"<strong>{render_inline(m['bold'], links)}</strong>")
        elif m["em"] is not None:
            out.append(f"<em>{render_inline(m['em'], links)}</em>")
        elif m["text"] is not None:
            label = render_inline(m["text"], links=False)
            out.append(link(m["href"], label) if links and is_web_url(m["href"]) else label)
        else:
            url = m["bare"]
            pull = PULL_REQUEST.fullmatch(url)
            label = f"#{pull[1]}" if pull else html.escape(url)
            out.append(link(url, label) if links and is_web_url(url) else label)
    out.append(html.escape(text[pos:]))
    return "".join(out)


# Supported Markdown: headings, nested bullets, and paragraphs only; no code fences, tables, or ordered lists.
def markdown_to_html(markdown):
    out = []
    indents = []  # indentation of each open <ul>; its last <li> is still open
    paragraph = []
    after_blank = False

    def flush_paragraph():
        if paragraph:
            out.append("<p>" + "<br>".join(paragraph) + "</p>")
            paragraph.clear()

    def close_lists():
        out.extend("</li></ul>" for _ in indents)
        indents.clear()

    for raw in markdown.splitlines():
        line = raw.expandtabs(4).rstrip()
        heading, bullet = HEADING.fullmatch(line), BULLET.fullmatch(line)
        if not line:
            flush_paragraph()
        elif RULE.fullmatch(line):
            flush_paragraph()
            close_lists()
        elif heading:
            flush_paragraph()
            close_lists()
            tag = "h2" if len(heading[1]) <= 2 else "h3"
            out.append(f"<{tag}>{render_inline(heading[2])}</{tag}>")
        elif bullet:
            flush_paragraph()
            indent = len(bullet[1])
            while indents and indent < indents[-1]:
                out.append("</li></ul>")
                indents.pop()
            if indents and indent == indents[-1]:
                out.append("</li>")
            else:
                out.append("<ul>")
                indents.append(indent)
            out.append(f"<li>{render_inline(bullet[2])}")
        elif indents and (line.startswith(" ") or not after_blank):
            out.append(f"<br>{render_inline(line.strip())}")
        else:
            close_lists()
            paragraph.append(render_inline(line.strip()))
        after_blank = not line
    flush_paragraph()
    close_lists()
    return "\n".join(out)


def clean_notes(markdown):
    """Drop HTML comments, XML-illegal characters, and any existing More Apps section."""
    text = markdown.replace("\r\n", "\n")
    text = re.sub(r"[^\t\n\r\x20-\uD7FF\uE000-\uFFFD\U00010000-\U0010FFFF]", "", text)
    text = re.sub(r"<!--.*?-->", "", text, flags=re.S)
    text, removed = MORE_APPS_SECTION.subn("", text)
    text = text.strip()
    return re.sub(r"\n\s*-{3,}$", "", text).rstrip() if removed else text


def release_body(markdown):
    section = "\n".join(f"- **[{name}]({url})**: {tagline}" for name, url, tagline in MORE_APPS)
    return f"{clean_notes(markdown)}\n\n---\n\n### {MORE_APPS_HEADING}\n{section}\n".lstrip()


def render_description(version, markdown):
    notes = clean_notes(markdown)
    body = markdown_to_html(notes) or "<p>This update includes improvements and bug fixes.</p>"
    if not body.startswith("<h"):
        body = f"<h2>What’s New in Capso {html.escape(version)}</h2>\n{body}"
    apps = " · ".join(link(url, html.escape(name)) for name, url, _ in MORE_APPS)
    footer = f'<div class="footer">More native Mac apps by the author: {apps}</div>'
    return f"{STYLE}\n{body}\n{footer}"


def build_appcast(*, version, build, min_system_version, dmg_url, ed_signature, length, pub_date, notes=""):
    ET.register_namespace("sparkle", SPARKLE_NS)

    def add(parent, tag, text):
        ET.SubElement(parent, tag).text = text

    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    add(channel, "title", "Capso Updates")
    add(channel, "link", FEED_URL)
    add(channel, "description", "Open-source screenshot and screen recording for macOS")
    add(channel, "language", "en")
    item = ET.SubElement(channel, "item")
    add(item, "title", f"Version {version}")
    add(item, "pubDate", pub_date)
    add(item, f"{{{SPARKLE_NS}}}version", build)
    add(item, f"{{{SPARKLE_NS}}}shortVersionString", version)
    add(item, f"{{{SPARKLE_NS}}}minimumSystemVersion", min_system_version)
    add(item, "description", render_description(version, notes))
    ET.SubElement(item, "enclosure", {
        "url": dmg_url,
        "type": "application/octet-stream",
        f"{{{SPARKLE_NS}}}edSignature": ed_signature,
        "length": str(length),
    })
    ET.indent(rss)
    xml = ET.tostring(rss, encoding="utf-8", xml_declaration=True) + b"\n"
    ET.fromstring(xml)  # raises before anything is written if the feed is malformed
    return xml


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--release-body", action="store_true")
    parser.add_argument("--notes-file", type=Path)
    required = ["output", "version", "build", "min-system-version", "dmg-url",
                "ed-signature", "length", "pub-date"]
    for name in required:
        parser.add_argument(f"--{name}", type=int if name == "length" else str)
    args = parser.parse_args(argv)

    notes = args.notes_file.read_text(encoding="utf-8") if args.notes_file else ""
    if args.release_body:
        sys.stdout.buffer.write(release_body(notes).encode("utf-8"))
        return

    # An empty value (an unsigned DMG, for example) would publish an update no client can install.
    missing = [f"--{n}" for n in required if not getattr(args, n.replace("-", "_"))]
    if missing:
        parser.error(f"missing or empty: {', '.join(missing)}")
    if not is_web_url(args.dmg_url):
        parser.error("--dmg-url must be an http(s) URL")

    Path(args.output).write_bytes(build_appcast(
        version=args.version, build=args.build, min_system_version=args.min_system_version,
        dmg_url=args.dmg_url, ed_signature=args.ed_signature, length=args.length,
        pub_date=args.pub_date, notes=notes,
    ))


if __name__ == "__main__":
    main()
