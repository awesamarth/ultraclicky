#!/bin/sh
# Build a release of ultraclicky: scripts/release.sh <version>
# Makes dist/ultraclicky-macos-arm64.zip (+ .sha256), signed with the release certificate
# ("ultraclicky (awesamarth)" in the login keychain; override with ULTRACLICKY_SIGN_IDENTITY). Every release is
# signed with that one certificate, so macOS keeps the app's permissions across updates. Publish both files
# on a GitHub release; scripts/install.sh installs the latest one.
set -eu
version="${1:?usage: scripts/release.sh <version>}"
cd "$(dirname "$0")/.."
[ "$(uname -m)" = arm64 ] || { echo "build on Apple Silicon"; exit 1; }
identity="${ULTRACLICKY_SIGN_IDENTITY:-ultraclicky (awesamarth)}"
derived="$HOME/Library/Caches/ultraclicky-release"
dist="dist"

log="$(mktemp -t ultraclicky-build)"
xcodebuild -project ultraclicky.xcodeproj -scheme ultraclicky -configuration Release \
  -derivedDataPath "$derived" -destination 'platform=macOS,arch=arm64' \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM= build > "$log" 2>&1 || { grep -E ' error: |BUILD' "$log" | cut -c1-300; echo "build failed; full log: $log" >&2; exit 1; }

rm -rf "$dist" && mkdir -p "$dist"
app="$dist/ultraclicky.app"
ditto "$derived/Build/Products/Release/ultraclicky.app" "$app"
cp LICENSE "$app/Contents/Resources/LICENSE" # Clicky's MIT license goes with every copy
plutil -replace CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$version" "$app/Contents/Info.plist"
plutil -replace UltraclickySourceCommit -string "$(git rev-parse HEAD)" "$app/Contents/Info.plist"
codesign --force --deep --options runtime --timestamp=none --sign "$identity" \
  --entitlements ultraclicky/ultraclicky.entitlements "$app"
codesign --verify --deep --strict "$app"
codesign -dr - "$app" 2>&1 | tail -1

zip="ultraclicky-macos-arm64.zip"
(cd "$dist" && ditto -c -k --keepParent ultraclicky.app "$zip" && shasum -a 256 "$zip" > "$zip.sha256" && cat "$zip.sha256")
echo "built $dist/$zip (ultraclicky $version) from $(git rev-parse --short HEAD)"
