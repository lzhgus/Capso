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

RUN_APP_TESTS=0
for arg in "$@"; do
  case "$arg" in
    --app) RUN_APP_TESTS=1 ;;
    -h|--help)
      echo "Usage: $0 [--app]"
      echo "  (default)  Run static guardrails and all 13 Swift package test suites."
      echo "  --app      Also regenerate Capso.xcodeproj and run xcodebuild test for CapsoTests."
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

echo "==> Running deterministic guardrails"
python3 .github/scripts/check_guardrails.py

echo "==> Running Swift package tests"
for pkg in Packages/*/; do
  [[ -f "$pkg/Package.swift" ]] || continue
  name="$(basename "$pkg")"
  echo "--> swift test: $name"
  swift test --package-path "$pkg"
done

if [[ "$RUN_APP_TESTS" -eq 1 ]]; then
  export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
  if command -v xcodegen >/dev/null 2>&1; then
    echo "==> Regenerating Xcode project"
    xcodegen generate --use-cache
  elif [[ ! -d Capso.xcodeproj ]]; then
    echo "Error: Capso.xcodeproj is missing and xcodegen is not installed." >&2
    exit 1
  fi
  echo "==> Running CapsoTests"
  xcodebuild test \
    -project Capso.xcodeproj \
    -scheme Capso \
    -destination 'platform=macOS' \
    CODE_SIGN_STYLE=Automatic \
    CODE_SIGN_IDENTITY="-" \
    DEVELOPMENT_TEAM=""
fi
