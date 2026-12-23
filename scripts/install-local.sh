#!/bin/sh
# Build ultraclicky and install it to ~/Applications, signed with the release certificate
# ("ultraclicky (awesamarth)" in the login keychain; override with ULTRACLICKY_SIGN_IDENTITY) so macOS keeps
# its permissions across rebuilds and releases (ad-hoc builds lose them).
set -e
cd "$(dirname "$0")/.."
log="$(mktemp -t ultraclicky-build)"
xcodebuild -project leanring-buddy.xcodeproj -scheme leanring-buddy -configuration Debug \
  -derivedDataPath "$HOME/Library/Caches/ultraclicky-dd" CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM= build > "$log" 2>&1 || { grep -E ' error: |BUILD' "$log" | cut -c1-300; echo "build failed; full log: $log" >&2; exit 1; }
pkill -x ultraclicky || true
pkill -x Clicky || true  # a build from before the rename
rm -rf ~/Applications/Clicky.app ~/Applications/ultraclicky.app
ditto "$HOME/Library/Caches/ultraclicky-dd/Build/Products/Debug/ultraclicky.app" ~/Applications/ultraclicky.app
codesign --force --deep --sign "${ULTRACLICKY_SIGN_IDENTITY:-ultraclicky (awesamarth)}" --entitlements leanring-buddy/leanring-buddy.entitlements ~/Applications/ultraclicky.app
codesign -dr - ~/Applications/ultraclicky.app 2>&1 | tail -1
open ~/Applications/ultraclicky.app
