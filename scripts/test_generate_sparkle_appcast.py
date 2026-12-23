#!/usr/bin/env python3
"""Run with: python3 scripts/test_generate_sparkle_appcast.py"""
import contextlib
import io
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

import generate_sparkle_appcast as gen

S = f"{{{gen.SPARKLE_NS}}}"
NOTES = """<!-- generated -->
## What's Changed
* feat: add **bold** & `a < b` by @someone in https://github.com/lzhgus/Capso/pull/487
  - *nested* 2 * 3 * 4 [docs](https://example.com/?a=1&b=2)
- <script>alert("x")</script> ]]> \x0b done

**Full Changelog**: https://github.com/lzhgus/Capso/compare/v1...v2
"""


def arguments(output, **overrides):
    values = {
        "output": output, "version": "9.9.9", "build": "99", "min-system-version": "15.0",
        "dmg-url": "https://example.com/Capso.dmg?a=1&b=2", "ed-signature": "abc+/==",
        "length": "123", "pub-date": "Sun, 20 Dec 2026 02:11:35 +0000", **overrides,
    }
    return [part for key, value in values.items() for part in (f"--{key}", str(value))]


class AppcastTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.output = Path(directory.name) / "appcast.xml"
        self.notes = Path(directory.name) / "notes.md"

    def generate(self, notes):
        self.notes.write_text(notes, encoding="utf-8")
        gen.main(arguments(self.output, **{"notes-file": self.notes}))
        return ET.fromstring(self.output.read_bytes()).find("channel/item")

    def test_feed_fields(self):
        item = self.generate(NOTES)
        self.assertEqual(item.findtext(f"{S}version"), "99")
        self.assertEqual(item.findtext(f"{S}shortVersionString"), "9.9.9")
        self.assertEqual(item.findtext(f"{S}minimumSystemVersion"), "15.0")
        self.assertEqual(item.find("enclosure").attrib, {
            "url": "https://example.com/Capso.dmg?a=1&b=2", "type": "application/octet-stream",
            f"{S}edSignature": "abc+/==", "length": "123",
        })

    def test_markdown_and_escaping(self):
        description = self.generate(NOTES).findtext("description")
        for expected in (
            "<h2>What&#x27;s Changed</h2>", "<strong>bold</strong> &amp; <code>a &lt; b</code>",
            '<a href="https://github.com/lzhgus/Capso/pull/487">#487</a>',
            '<a href="https://example.com/?a=1&amp;b=2">docs</a>',
            "<em>nested</em> 2 * 3 * 4 ", "&lt;script&gt;", "]]&gt;", "prefers-color-scheme: dark",
        ):
            self.assertIn(expected, description)
        self.assertNotIn("<script", description)
        self.assertNotIn("generated", description)

    def test_list_nesting_is_balanced(self):
        rendered = gen.markdown_to_html("- a\n    - b\n  - c\n- d\n  more\n\n- e\n\ntext\n### h")
        root = ET.fromstring(f"<r>{rendered.replace('<br>', '<br/>')}</r>")
        self.assertEqual([e.tag for e in root], ["ul", "p", "h3"])
        self.assertEqual(len(root.findall("ul/li")), 3)
        self.assertEqual(len(root.findall(".//li")), 5)

    def test_only_web_links_are_allowed(self):
        for url in ("javascript:alert(1)", "JaVaScRiPt:alert(1)", "data:text/html,x", "file:///etc/passwd",
                    "//example.com", "https://", "http://[bad"):
            rendered = gen.markdown_to_html(f"[click]({url})")
            self.assertNotIn("<a ", rendered, url)
            self.assertIn("click", rendered)
        rendered = gen.markdown_to_html('[x](https://e.com/"onmouseover="alert(1))')
        self.assertNotIn('"onmouseover', rendered)

    def test_empty_notes_use_default_text(self):
        gen.main(arguments(self.output))
        without_file = self.output.read_text(encoding="utf-8")
        self.assertIn("improvements and bug fixes", without_file)
        self.assertIn("improvements and bug fixes", self.generate(" \n").findtext("description"))

    def test_more_apps_appears_once_and_release_body_is_idempotent(self):
        body = gen.release_body(NOTES)
        self.assertEqual(gen.release_body(body), body)
        self.assertIn("Full Changelog", body)
        self.assertIn("- **[MacWard](https://macward.lzhgus.com/)**: "
                      "Open-source app that shows what AI coding tools can do on your Mac", body)
        self.assertLess(body.index("[Daydreamer]"), body.index("[MacWard]"))
        self.assertLess(body.index("[MacWard]"), body.index("[lzhgus.com]"))
        description = self.generate(body).findtext("description")
        self.assertNotIn(gen.MORE_APPS_HEADING, description)
        for name, url, _ in gen.MORE_APPS:
            self.assertEqual(body.count(f"]({url})"), 1)
            self.assertEqual(description.count(f'<a href="{url}">{name}</a>'), 1)

    def test_invalid_input_does_not_touch_existing_feed(self):
        self.output.write_text("existing")
        for bad in ({"ed-signature": ""}, {"dmg-url": "ftp://x"}, {"length": "abc"}):
            with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
                gen.main(arguments(self.output, **bad))
        with self.assertRaises(ET.ParseError):
            gen.main(arguments(self.output, version="1\x01"))
        self.assertEqual(self.output.read_text(), "existing")


if __name__ == "__main__":
    unittest.main()
