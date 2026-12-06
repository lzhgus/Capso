#!/bin/zsh
# Build this fork of Capso for personal use and install it to /Applications.
#
# Signs with a self-signed "Capso Local Signing" certificate from the login
# keychain so macOS privacy permissions (Screen Recording etc.) survive
# rebuilds: the designated requirement stays tied to the same certificate.
# A self-signed certificate has no Team ID, so the hardened runtime's library
# validation would refuse the embedded Sparkle.framework; it is turned off for
# this local build only.
#
# Usage: tools/build-local.sh [--install]
set -euo pipefail

repo=${0:A:h:h}
identity="Capso Local Signing"
derived=${CAPSO_DERIVED_DATA:-$HOME/Library/Developer/Xcode/DerivedData/CapsoLocal}
app="$derived/Build/Products/Release/Capso.app"

if ! security find-certificate -c "$identity" >/dev/null 2>&1; then
  echo "Missing code signing certificate: $identity" >&2
  exit 1
fi

cd "$repo"
xcodegen generate --quiet
xcodebuild -project Capso.xcodeproj -scheme Capso -configuration Release \
  -derivedDataPath "$derived" \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="$identity" \
  DEVELOPMENT_TEAM="" \
  ENABLE_HARDENED_RUNTIME=NO \
  OTHER_CODE_SIGN_FLAGS="--timestamp=none" \
  build | tail -n 3

codesign --verify --deep --strict "$app"
echo "Built: $app"

if [[ ${1:-} == --install ]]; then
  osascript -e 'tell application "Capso" to quit' >/dev/null 2>&1 || true
  for _ in {1..20}; do pgrep -x Capso >/dev/null || break; sleep 0.5; done
  if [[ -e /Applications/Capso.app ]]; then
    mv /Applications/Capso.app "$HOME/.Trash/Capso-$(date +%Y%m%d-%H%M%S).app"
  fi
  ditto "$app" /Applications/Capso.app
  open -g /Applications/Capso.app
  echo "Installed: /Applications/Capso.app (previous copy moved to Trash)"
fi
