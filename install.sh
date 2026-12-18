#!/bin/bash
# Saysy installer for macOS and Linux.
#   curl -fsSL https://raw.githubusercontent.com/vtensor/saysy/main/install.sh | bash
set -euo pipefail
REPO="${SAYSY_REPO:-vtensor/saysy}"
RAW="https://raw.githubusercontent.com/$REPO/main"
say() { printf "\033[1m▸\033[0m %s\n" "$*"; }
die() { printf "\033[1;31m✗ %s\033[0m\n" "$*" >&2; exit 1; }

case "$(uname -s)" in
  Darwin)
    # The Mac app is native Swift and is built on your Mac by its own installer.
    curl -fsSL "$RAW/mac/install.sh" | bash
    exit 0 ;;
  Linux) ;;
  *) die "On Windows, run this in PowerShell: irm $RAW/install.ps1 | iex" ;;
esac

[ "$(uname -m)" = "x86_64" ] || die "Saysy for Linux currently supports x86_64 only."
BASE="https://github.com/$REPO/releases/latest/download"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

if command -v apt-get >/dev/null 2>&1 && command -v dpkg >/dev/null 2>&1; then
  say "Downloading Saysy (.deb)…"
  curl -fsSL -o "$TMP/saysy.deb" "$BASE/Saysy-linux-amd64.deb"
  say "Installing (asks for your password)…"
  sudo apt-get install -y "$TMP/saysy.deb"
  BIN="$(command -v saysy || echo /usr/bin/saysy)"
else
  say "Downloading Saysy (AppImage)…"
  mkdir -p "$HOME/.local/bin" "$HOME/.local/share/applications"
  curl -fsSL -o "$HOME/.local/bin/Saysy.AppImage" "$BASE/Saysy-linux-x86_64.AppImage"
  chmod +x "$HOME/.local/bin/Saysy.AppImage"
  BIN="$HOME/.local/bin/Saysy.AppImage"
  cat > "$HOME/.local/share/applications/saysy.desktop" <<DESK
[Desktop Entry]
Name=Saysy
Comment=Talk anywhere. Saysy types for you.
Exec=$BIN
Terminal=false
Type=Application
Categories=Utility;
DESK
fi

if ! command -v ffmpeg >/dev/null 2>&1; then
  say "Optional: screen recording needs ffmpeg (for example: sudo apt install ffmpeg)."
fi
if [ "${XDG_SESSION_TYPE:-}" = "wayland" ]; then
  say "Note: on Wayland, typing into other apps may be limited. Saysy then copies the text for Ctrl+V."
fi

nohup "$BIN" >/dev/null 2>&1 &
cat <<MSG

  Saysy is installed and running. Look for the waves icon in your tray.

  1. Just talk. Each sentence is typed where your cursor is.
  2. Say "screenshot" on its own to paste the screen.
  3. Ctrl+Alt+D pauses and resumes.

MSG
