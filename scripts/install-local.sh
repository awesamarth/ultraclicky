#!/bin/sh
# Build Clicky and install it to ~/Applications, signed with a local certificate ("Clicky Local Signing"
# in the login keychain) so macOS keeps its permissions across rebuilds (ad-hoc builds lose them).
set -e
cd "$(dirname "$0")/.."
xcodebuild -project leanring-buddy.xcodeproj -scheme leanring-buddy -configuration Debug \
  -derivedDataPath /tmp/clicky-dd CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM= build | grep -E 'error:|BUILD'
pkill -x Clicky || true
rm -rf ~/Applications/Clicky.app
ditto /tmp/clicky-dd/Build/Products/Debug/Clicky.app ~/Applications/Clicky.app
codesign --force --deep --sign "Clicky Local Signing" --entitlements leanring-buddy/leanring-buddy.entitlements ~/Applications/Clicky.app
codesign -dr - ~/Applications/Clicky.app 2>&1 | tail -1
open ~/Applications/Clicky.app
