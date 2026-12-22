#!/bin/sh
# Install or update ultraclicky (Apple Silicon Mac):
#   curl -fsSL https://raw.githubusercontent.com/awesamarth/ultraclicky/main/scripts/install.sh | sh
# Downloads the latest release, checks its SHA-256 and that it is signed with ultraclicky's certificate,
# installs it to ~/Applications and opens it. ULTRACLICKY_ZIP=<path> installs a local zip instead (testing).
set -eu
REPO="awesamarth/ultraclicky"
# SHA-1 of the "ultraclicky (awesamarth)" certificate every release is signed with.
CERT="8ffd8a4345a3f7ba9a826c71141310dbdfff8bb3"
ZIP="ultraclicky-macos-arm64.zip"
DEST="$HOME/Applications"

if [ "$(uname -s)" != Darwin ] || [ "$(uname -m)" != arm64 ]; then
  echo "ultraclicky needs a Mac with Apple Silicon." >&2
  exit 1
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

if [ -n "${ULTRACLICKY_ZIP:-}" ]; then
  cp "$ULTRACLICKY_ZIP" "$tmp/$ZIP"
  cp "$ULTRACLICKY_ZIP.sha256" "$tmp/$ZIP.sha256"
else
  echo "Downloading ultraclicky…"
  curl -fsSL -o "$tmp/$ZIP" "https://github.com/$REPO/releases/latest/download/$ZIP"
  curl -fsSL -o "$tmp/$ZIP.sha256" "https://github.com/$REPO/releases/latest/download/$ZIP.sha256"
fi

(cd "$tmp" && shasum -a 256 -c "$ZIP.sha256" >/dev/null) || { echo "The download is damaged (checksum mismatch). Try again." >&2; exit 1; }
ditto -x -k "$tmp/$ZIP" "$tmp/unpacked"
app="$tmp/unpacked/ultraclicky.app"
if ! codesign --verify --deep --strict -R="certificate leaf = H\"$CERT\"" "$app" 2>/dev/null; then
  echo "This app isn't signed with ultraclicky's certificate; not installing it." >&2
  exit 1
fi

mkdir -p "$DEST"
pkill -x ultraclicky 2>/dev/null || true
rm -rf "$DEST/ultraclicky.app"
ditto "$app" "$DEST/ultraclicky.app"
version="$(plutil -extract CFBundleShortVersionString raw "$DEST/ultraclicky.app/Contents/Info.plist")"
echo "Installed ultraclicky $version in $DEST."
open "$DEST/ultraclicky.app"

# ultraclicky starts `jevdrive voice` through your login shell.
if ! /bin/zsh -lic 'command -v jevdrive' >/dev/null 2>&1; then
  echo
  echo "ultraclicky does its work through jevdrive, which isn't installed yet:"
  echo "  bun add -g jevdrive && jevdrive setup"
  echo "(No bun? curl -fsSL https://bun.sh/install | bash)"
fi
echo
echo "Then pick your model in ultraclicky's menu bar panel, hold Shift+Control and say what to do."
