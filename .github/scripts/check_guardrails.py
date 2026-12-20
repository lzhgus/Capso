#!/usr/bin/env python3
"""Fast deterministic guardrails for Capso (CI + pre-commit).

Checks:
1. String catalogs (App/Resources/*.xcstrings):
   - All 11 non-English supported locales exist for every translatable key.
   - printf-style format specifiers match between source/en and every localization.
2. CGEvent.tapCreate call sites handle .tapDisabledByTimeout / .tapDisabledByUserInput.
3. New NSPanel subclasses hosting NSHostingView configure sizingOptions or use installContent(_:).
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

REQUIRED_NON_EN_LOCALES = [
    "de",
    "es",
    "fr",
    "it",
    "ja",
    "ko",
    "pt-BR",
    "ru",
    "tr",
    "zh-Hans",
    "zh-Hant",
]

# printf-style format specifiers used in Apple string catalogs (skipping literal %%)
# Groups: (1) value position, (2) dynamic width '*', (3) width position,
# (4) dynamic precision '*', (5) precision position, (6) length modifier + conversion.
FORMAT_SPEC_RE = re.compile(
    r"%"
    r"(?:(\d+)\$)?"
    r"[-+#0 ]*"
    r"(?:(\*)(?:(\d+)\$)?|\d+)?"
    r"(?:\.(?:(\*)(?:(\d+)\$)?|\d*))?"
    r"((?:hh|h|ll|l|q|z|t|j|L)?[@dDiuUxXoOfeEgGcCsSpPaAF])"
)

# Legacy NSPanel files predating the installContent/sizingOptions guardrail.
# Migrate them when touching their layout; never add new files here.
LEGACY_RAW_NSPANEL_ALLOWLIST = {
    "App/Sources/AnnotationEditor/AnnotationEditorWindow.swift",
    "App/Sources/AnnotationEditor/InlineAnnotationEditorWindow.swift",
    "App/Sources/Capture/CaptureGuide.swift",
    "App/Sources/Capture/SelfTimerHUD.swift",
    "App/Sources/Editor/RecordingEditorWindow.swift",
    "App/Sources/OCR/OCROverlayWindow.swift",
    "App/Sources/Recording/CountdownWindow.swift",
    "App/Sources/Recording/RecordingToolbarWindow.swift",
    "App/Sources/Recording/RecordingWarningPanel.swift",
    "App/Sources/Translation/TypedTranslationInputWindow.swift",
}


def extract_specifiers(text: str) -> tuple[dict[int, str], list[str]]:
    """Return ({1-based arg index: conversion}, errors) for printf-style specifiers."""
    cleaned = text.replace("%%", "")
    numbered: list[tuple[int, str]] = []
    unnumbered: list[str] = []

    def record(pos_str: str | None, conv: str) -> None:
        if pos_str is not None:
            numbered.append((int(pos_str), conv))
        else:
            unnumbered.append(conv)

    for match in FORMAT_SPEC_RE.finditer(cleaned):
        val_pos, width_star, width_pos, prec_star, prec_pos, conv = match.groups()
        if width_star is not None:
            record(width_pos, "d")
        if prec_star is not None:
            record(prec_pos, "d")
        record(val_pos, conv)

    errors: list[str] = []
    if numbered and unnumbered:
        errors.append("mixes positional and unnumbered format specifiers")
        return {}, errors

    if numbered:
        mapping: dict[int, str] = {}
        for pos, conv in numbered:
            if pos < 1:
                errors.append(f"invalid positional index %{pos}${conv}")
                continue
            existing = mapping.get(pos)
            if existing is not None and existing != conv:
                errors.append(
                    f"conflicting conversions for position {pos}: %{pos}${existing} vs %{pos}${conv}"
                )
                continue
            mapping[pos] = conv
        return mapping, errors

    return {idx: conv for idx, conv in enumerate(unnumbered, start=1)}, errors


def collect_unit_values(loc_entry: dict) -> list[tuple[str, str]]:
    """Return (label, value) pairs for a localization entry, including plural variations."""
    results: list[tuple[str, str]] = []
    if "stringUnit" in loc_entry and "value" in loc_entry["stringUnit"]:
        results.append(("value", loc_entry["stringUnit"]["value"]))
    variations = loc_entry.get("variations", {})
    for var_kind, cases in variations.items():
        if isinstance(cases, dict):
            for case_name, case_entry in cases.items():
                if isinstance(case_entry, dict):
                    for sub_label, sub_val in collect_unit_values(case_entry):
                        results.append((f"{var_kind}.{case_name}", sub_val))
    substitutions = loc_entry.get("substitutions", {})
    for sub_name, sub_entry in substitutions.items():
        if isinstance(sub_entry, dict):
            for sub_label, sub_val in collect_unit_values(sub_entry):
                results.append((f"sub.{sub_name}.{sub_label}", sub_val))
    return results


def is_translatable_key(catalog_name: str, key: str, entry: dict) -> bool:
    if entry.get("shouldTranslate") is False:
        return False
    if catalog_name == "InfoPlist.xcstrings" and key in {"CFBundleDisplayName", "CFBundleName"}:
        return False
    locs = entry.get("localizations", {})
    if any(lang != "en" for lang in locs):
        return True
    # Pure punctuation / short unit symbols without translations (e.g. "+", ":", "px") are allowed.
    return bool(re.search(r"[A-Za-z]{3,}", key))


def check_xcstrings() -> list[str]:
    errors: list[str] = []
    catalogs = sorted((ROOT / "App/Resources").glob("*.xcstrings"))
    if not catalogs:
        return ["No .xcstrings files found under App/Resources/"]

    for catalog in catalogs:
        rel = catalog.relative_to(ROOT).as_posix()
        try:
            data = json.loads(catalog.read_text(encoding="utf-8"))
        except Exception as exc:
            errors.append(f"{rel}: invalid JSON ({exc})")
            continue

        strings = data.get("strings", {})
        for key, entry in strings.items():
            if not isinstance(entry, dict) or not is_translatable_key(catalog.name, key, entry):
                continue

            locs = entry.get("localizations", {})
            missing = [lang for lang in REQUIRED_NON_EN_LOCALES if lang not in locs]
            if missing:
                errors.append(
                    f"{rel}: key {key!r} missing {len(missing)} locales: {', '.join(missing)}"
                )

            # Determine expected format specifiers from English entry (or raw key).
            en_entry = locs.get("en", {})
            en_source_text = key
            if "stringUnit" in en_entry and "value" in en_entry["stringUnit"]:
                en_source_text = en_entry["stringUnit"]["value"]

            # Skip specifier count parity for multi-substitution entries (e.g. %#@arg1@),
            # where individual substitutions carry their own %lld specifiers.
            if "%#@" in key or (
                isinstance(en_entry, dict) and "substitutions" in en_entry
            ):
                continue

            en_specs, en_spec_errors = extract_specifiers(en_source_text)
            for spec_err in en_spec_errors:
                errors.append(
                    f"{rel}: key {key!r} [en] {spec_err} (value={en_source_text!r})"
                )

            for lang, loc_entry in locs.items():
                if not isinstance(loc_entry, dict) or "substitutions" in loc_entry:
                    continue
                for label, val in collect_unit_values(loc_entry):
                    if "%#@" in val:
                        continue
                    got_specs, spec_errors = extract_specifiers(val)
                    if spec_errors:
                        for spec_err in spec_errors:
                            errors.append(
                                f"{rel}: key {key!r} [{lang}:{label}] {spec_err} (value={val!r})"
                            )
                        continue
                    # Plural "zero" forms in some locales may omit the numeric placeholder.
                    if label.endswith(".zero") and not got_specs:
                        continue
                    if got_specs != en_specs:
                        errors.append(
                            f"{rel}: key {key!r} [{lang}:{label}] format specifiers "
                            f"{got_specs} != expected {en_specs} (value={val!r})"
                        )
    return errors


def check_cgevent_taps() -> list[str]:
    errors: list[str] = []
    swift_files = sorted(
        list((ROOT / "App/Sources").rglob("*.swift"))
        + list((ROOT / "Packages").rglob("*.swift"))
    )
    for path in swift_files:
        if "/Tests/" in path.as_posix():
            continue
        text = path.read_text(encoding="utf-8")
        # Strip line comments to avoid matching documentation mentions.
        code = "\n".join(
            line for line in text.splitlines() if not line.lstrip().startswith("//")
        )
        if "CGEvent.tapCreate(" in code:
            if "tapDisabledByTimeout" not in code:
                rel = path.relative_to(ROOT).as_posix()
                errors.append(
                    f"{rel}: calls CGEvent.tapCreate without handling .tapDisabledByTimeout "
                    "(see Packages/EffectsKit/Sources/EffectsKit/KeyPressMonitor.swift)"
                )
    return errors


def check_nspanel_hosting() -> list[str]:
    errors: list[str] = []
    for path in sorted((ROOT / "App/Sources").rglob("*.swift")):
        rel = path.relative_to(ROOT).as_posix()
        text = path.read_text(encoding="utf-8")
        has_panel = bool(re.search(r"class\s+\w+\s*:\s*NSPanel\b", text))
        has_hosting = "NSHostingView(" in text
        if has_panel and has_hosting:
            has_safe_sizing = "installContent(" in text or "sizingOptions" in text
            if not has_safe_sizing and rel not in LEGACY_RAW_NSPANEL_ALLOWLIST:
                errors.append(
                    f"{rel}: NSPanel subclass creates NSHostingView without installContent(_:) "
                    "or explicit sizingOptions (see App/Sources/Capture/CaptureChrome.swift)"
                )
    return errors


def main() -> int:
    all_errors: list[str] = []
    all_errors.extend(check_xcstrings())
    all_errors.extend(check_cgevent_taps())
    all_errors.extend(check_nspanel_hosting())

    if all_errors:
        print(f"Guardrail checks FAILED ({len(all_errors)} issue(s)):", file=sys.stderr)
        for err in all_errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print("Guardrail checks PASSED (xcstrings, CGEvent taps, NSPanel hosting).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
