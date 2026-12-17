#!/bin/sh
# Build ultraclicky and install it to ~/Applications, signed with a local certificate ("Clicky Local Signing"
# in the login keychain) so macOS keeps its permissions across rebuilds (ad-hoc builds lose them).
set -e
cd "$(dirname "$0")/.."
xcodebuild -project leanring-buddy.xcodeproj -scheme leanring-buddy -configuration Debug \
  -derivedDataPath /tmp/ultraclicky-dd CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM= build | grep -E 'error:|BUILD'
pkill -x ultraclicky || true
pkill -x Clicky || true  # a build from before the rename
rm -rf ~/Applications/Clicky.app ~/Applications/ultraclicky.app
ditto /tmp/ultraclicky-dd/Build/Products/Debug/ultraclicky.app ~/Applications/ultraclicky.app
codesign --force --deep --sign "Clicky Local Signing" --entitlements leanring-buddy/leanring-buddy.entitlements ~/Applications/ultraclicky.app
codesign -dr - ~/Applications/ultraclicky.app 2>&1 | tail -1
open ~/Applications/ultraclicky.app
