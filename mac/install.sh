#!/bin/bash
# Saysy installer: builds the menu bar app on your Mac and opens it.
#   curl -fsSL https://raw.githubusercontent.com/vtensor/saysy/main/mac/install.sh | bash
set -euo pipefail

RAW="${SAYSY_RAW:-https://raw.githubusercontent.com/vtensor/saysy/main/mac}"
APP_DIR="${SAYSY_APP_DIR:-$HOME/Applications}"
APP="$APP_DIR/Saysy.app"
SUPPORT="$HOME/Library/Application Support/Saysy"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

say() { printf "\033[1m▸\033[0m %s\n" "$*"; }
die() { printf "\033[1m✗ %s\033[0m\n" "$*" >&2; exit 1; }

[ "$(uname)" = "Darwin" ] || die "This installer is for macOS."

if ! xcrun --find swiftc >/dev/null 2>&1; then
  say "Installing Apple Command Line Tools (needed to build Saysy)…"
  xcode-select --install || true
  die "Run this installer again after the Command Line Tools finish installing."
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Use local files when run from a checkout, otherwise download.
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || echo "")"
if [ -n "$SRC_DIR" ] && [ -f "$SRC_DIR/Sources/main.swift" ]; then
  cp "$SRC_DIR/Sources/main.swift" "$SRC_DIR/Info.plist" "$WORK/"
else
  say "Downloading Saysy…"
  curl -fsSL "$RAW/Sources/main.swift" -o "$WORK/main.swift"
  curl -fsSL "$RAW/Info.plist" -o "$WORK/Info.plist"
fi

say "Building (takes ~30 s)…"
# SAYSY_DEBUG=1 makes a developer build that writes ~/Library/Logs/Saysy.log. Normal installs keep no logs.
DEBUG_FLAG=()
if [ "${SAYSY_DEBUG:-}" = "1" ]; then DEBUG_FLAG=(-D SAYSY_DEBUG); fi
xcrun swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos13.0" ${DEBUG_FLAG[@]+"${DEBUG_FLAG[@]}"} \
  -o "$WORK/Saysy" "$WORK/main.swift" \
  -framework Cocoa -framework AVFoundation -framework Speech -framework Carbon -framework ServiceManagement -framework ScreenCaptureKit -framework CoreMedia

# Saysy used to be called DicTate. Move its local models and recordings over, and remove the old app
# so there is only one. Old files are moved, never deleted, except the old app itself (it is rebuilt here).
migrate_dictate() {
  local old="$HOME/Library/Application Support/DicTate"
  if [ -d "$HOME/Applications/DicTate.app" ] || [ -d "$old" ]; then
    say "Replacing DicTate with Saysy…"
    pkill -x DicTate 2>/dev/null || true
    if [ -d "$HOME/Applications/DicTate.app" ]; then
      "$LSREGISTER" -u "$HOME/Applications/DicTate.app" >/dev/null 2>&1 || true
      rm -rf "$HOME/Applications/DicTate.app"
    fi
    for svc in Accessibility ScreenCapture Microphone SpeechRecognition; do
      tccutil reset "$svc" app.dictate.menubar >/dev/null 2>&1 || true
    done
    mkdir -p "$SUPPORT"
    if [ -d "$old/mlx" ] && [ ! -e "$SUPPORT/mlx" ]; then mv "$old/mlx" "$SUPPORT/mlx"; fi
    if [ -d "$old" ]; then mkdir -p "$SUPPORT/from-dictate"; mv "$old"/* "$SUPPORT/from-dictate/" 2>/dev/null || true; rmdir "$old" 2>/dev/null || true; fi
    if [ -d "$HOME/Movies/DicTate" ] && [ ! -e "$HOME/Movies/Saysy" ]; then mv "$HOME/Movies/DicTate" "$HOME/Movies/Saysy"; fi
    rm -f "$HOME/Library/Logs/DicTate.log"   # Saysy keeps no logs
  fi
}
migrate_dictate

# Stable signing: a self-signed identity kept in Saysy's own keychain, reused on every build,
# so macOS keeps the Microphone / Accessibility / Screen Recording grants across reinstalls.
SIGN_DIR="$SUPPORT/signing"
SIGN_KC="$SIGN_DIR/saysy-signing.keychain-db"
SIGN_NAME="Saysy Local Signing"
setup_signing() {
  mkdir -p "$SIGN_DIR"; chmod 700 "$SIGN_DIR"
  if [ ! -f "$SIGN_KC" ] || [ ! -f "$SIGN_DIR/cert.pem" ] || [ ! -f "$SIGN_DIR/kcpass" ]; then
    rm -f "$SIGN_KC" "$SIGN_DIR/cert.pem" "$SIGN_DIR/kcpass"
    local t; t="$(mktemp -d)"
    cat > "$t/ext.cnf" <<CNF
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=$SIGN_NAME
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
CNF
    /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout "$t/k.pem" -out "$t/c.pem" -days 7300 -config "$t/ext.cnf" >/dev/null 2>&1 || { rm -rf "$t"; return 1; }
    /usr/bin/openssl pkcs12 -export -inkey "$t/k.pem" -in "$t/c.pem" -out "$t/id.p12" -passout pass:saysy -name "$SIGN_NAME" >/dev/null 2>&1 || { rm -rf "$t"; return 1; }
    (umask 077; /usr/bin/openssl rand -hex 24 > "$SIGN_DIR/kcpass")
    local pw; pw="$(cat "$SIGN_DIR/kcpass")"
    security create-keychain -p "$pw" "$SIGN_KC" >/dev/null 2>&1 &&
    security set-keychain-settings "$SIGN_KC" &&
    security unlock-keychain -p "$pw" "$SIGN_KC" &&
    security import "$t/id.p12" -k "$SIGN_KC" -P saysy -T /usr/bin/codesign >/dev/null 2>&1 &&
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$pw" "$SIGN_KC" >/dev/null 2>&1 &&
    cp "$t/c.pem" "$SIGN_DIR/cert.pem"
    local rc=$?; rm -rf "$t"; [ $rc -eq 0 ] || return 1
  fi
  security unlock-keychain -p "$(cat "$SIGN_DIR/kcpass")" "$SIGN_KC" >/dev/null 2>&1 || return 1
  SIGN_HASH="$(/usr/bin/openssl x509 -in "$SIGN_DIR/cert.pem" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')"
  [ -n "$SIGN_HASH" ]
}

say "Installing to $APP…"
OLD_REQ="$(codesign -d -r- "$APP" 2>&1 | sed -n 's/^designated => //p' || true)"
pkill -x Saysy 2>/dev/null || true
mkdir -p "$APP_DIR"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$WORK/Saysy" "$APP/Contents/MacOS/Saysy"
cp "$WORK/Info.plist" "$APP/Contents/Info.plist"
# App icon, drawn by the app itself.
if "$WORK/Saysy" --make-icons "$WORK/AppIcon.iconset" && iconutil -c icns -o "$APP/Contents/Resources/AppIcon.icns" "$WORK/AppIcon.iconset"; then :; else say "Skipped the app icon."; fi
if setup_signing && codesign --force --keychain "$SIGN_KC" --sign "$SIGN_HASH" --identifier app.saysy.menubar "$APP" >/dev/null 2>&1; then
  say "Signed. Permissions carry over to future updates."
else
  say "Using ad-hoc signing. You may need to allow permissions again after updates."
  codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || say "(codesign skipped)"
fi
# Make macOS pick up the icon now, not from an old cached copy.
touch "$APP"
"$LSREGISTER" -f "$APP" >/dev/null 2>&1 || true
NEW_REQ="$(codesign -d -r- "$APP" 2>&1 | sed -n 's/^designated => //p' || true)"

# Only when the signature identity changed are old grants stale: reset them so the prompts show again.
if [ "$OLD_REQ" != "$NEW_REQ" ]; then
  for svc in Accessibility ScreenCapture Microphone; do
    tccutil reset "$svc" app.saysy.menubar >/dev/null 2>&1 || true
  done
fi

open "$APP"
cat <<MSG

  Saysy is installed and running. Look for its icon in the menu bar.

  1. Allow the microphone, then Accessibility, when asked. Settings opens on first launch.
  2. Click into any text field and talk. Saysy types what you say.
     Without Accessibility, each sentence is copied instead, so press ⌘V.
  3. Say "screenshot" or "screen record" on its own to capture the screen.

  A small wave at the bottom of the screen shows when Saysy is listening.
  ⌃⌥D pauses and resumes. Settings is in the menu bar icon.
  Transcription uses your Claude Code login. You can switch to Codex, Apple or a local model in Settings.
MSG
