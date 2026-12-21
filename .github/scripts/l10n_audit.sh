#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  active_dev="$(xcode-select -p 2>/dev/null || true)"
  if [[ "$active_dev" != *.app/Contents/Developer && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  fi
fi

ALL_LOCALES="en,zh-Hans,zh-Hant,de,es,fr,it,ja,ko,pt-BR,ru,tr"
LOCALES="en,zh-Hans,de,fr,ru"
SUITES=(
  "CapsoTests/CaptureLocalizationTests"
  "CapsoTests/RecordingEditorPresentationTests"
  "CapsoTests/LongCaptureOverlayTests"
  "CapsoTests/TranslationResultUXTests"
)

while [[ $# -gt 0 ]]; do
  case "$1" in
    --all)
      LOCALES="$ALL_LOCALES"
      shift
      ;;
    --locales)
      LOCALES="${2:?missing value for --locales}"
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--all | --locales en,de,fr,...]"
      echo "  Builds CapsoTests once, then runs localization & UI layout suites per locale"
      echo "  using test-without-building (default locales: $LOCALES)."
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

region_for_locale() {
  case "$1" in
    en) echo "US" ;;
    zh-Hans) echo "CN" ;;
    zh-Hant) echo "TW" ;;
    de) echo "DE" ;;
    es) echo "ES" ;;
    fr) echo "FR" ;;
    it) echo "IT" ;;
    ja) echo "JP" ;;
    ko) echo "KR" ;;
    pt-BR) echo "BR" ;;
    ru) echo "RU" ;;
    tr) echo "TR" ;;
    *) echo "US" ;;
  esac
}

echo "==> Running static localization guardrails"
python3 .github/scripts/check_guardrails.py

echo "==> Building CapsoTests once"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
if command -v xcodegen >/dev/null 2>&1; then
  xcodegen generate --use-cache
elif [[ ! -d Capso.xcodeproj ]]; then
  echo "Error: Capso.xcodeproj is missing and xcodegen is not installed." >&2
  exit 1
fi
xcodebuild build-for-testing \
  -project Capso.xcodeproj \
  -scheme Capso \
  -destination 'platform=macOS' \
  CODE_SIGN_STYLE=Automatic \
  CODE_SIGN_IDENTITY="-" \
  DEVELOPMENT_TEAM="" \
  -quiet

TESTING_ARGS=()
for suite in "${SUITES[@]}"; do
  TESTING_ARGS+=("-only-testing:$suite")
done

IFS=',' read -r -a LOCALE_LIST <<< "$LOCALES"
for locale in "${LOCALE_LIST[@]}"; do
  region="$(region_for_locale "$locale")"
  echo "==> Testing locale=$locale region=$region"
  xcodebuild test-without-building \
    -project Capso.xcodeproj \
    -scheme Capso \
    -destination 'platform=macOS' \
    -testLanguage "$locale" \
    -testRegion "$region" \
    "${TESTING_ARGS[@]}" \
    -quiet
done

echo "==> Localization audit PASSED for: $LOCALES"
