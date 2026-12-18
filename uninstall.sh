#!/bin/bash
# Saysy uninstaller for macOS and Linux.
#   curl -fsSL https://vtensor.github.io/saysy/uninstall | bash
# Removes the app, its settings, local models and login item. Your screen recordings are kept.
set -euo pipefail
say() { printf "\033[1m▸\033[0m %s\n" "$*"; }

case "$(uname -s)" in
  Darwin)
    say "Quitting Saysy…"
    osascript -e 'tell application id "app.saysy.menubar" to quit' >/dev/null 2>&1 || true
    pkill -x Saysy 2>/dev/null || true
    if command -v brew >/dev/null 2>&1 && brew list --cask saysy >/dev/null 2>&1; then
      say "Removing the Homebrew install…"
      brew uninstall --cask saysy >/dev/null 2>&1 || true
    fi
    APP="$HOME/Applications/Saysy.app"
    if [ -d "$APP" ]; then
      /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$APP" >/dev/null 2>&1 || true
      rm -rf "$APP"
    fi
    say "Removing settings, local models and Saysy's signing key…"
    rm -rf "$HOME/Library/Application Support/Saysy" "$HOME/Library/Caches/app.saysy.menubar" \
           "$HOME/Library/Preferences/app.saysy.menubar.plist" "$HOME/Library/HTTPStorages/app.saysy.menubar"
    for svc in Microphone Accessibility ScreenCapture SpeechRecognition; do
      tccutil reset "$svc" app.saysy.menubar >/dev/null 2>&1 || true
    done
    KEEP="$HOME/Movies/Saysy"
    ;;
  Linux)
    say "Quitting Saysy…"
    pkill -x saysy 2>/dev/null || true
    pkill -x Saysy.AppImage 2>/dev/null || true
    if command -v dpkg >/dev/null 2>&1 && dpkg -s saysy >/dev/null 2>&1; then
      say "Removing the package (asks for your password)…"
      sudo apt-get remove -y saysy >/dev/null
    fi
    rm -f "$HOME/.local/bin/Saysy.AppImage" "$HOME/.local/share/applications/saysy.desktop" \
          "$HOME/.config/autostart/Saysy.desktop" "$HOME/.config/autostart/saysy.desktop"
    say "Removing settings and local models…"
    rm -rf "${XDG_DATA_HOME:-$HOME/.local/share}/Saysy"
    KEEP="$(xdg-user-dir VIDEOS 2>/dev/null || echo "$HOME/Videos")/Saysy"
    ;;
  *)
    echo "On Windows, run this in PowerShell: irm https://vtensor.github.io/saysy/uninstall.ps1 | iex" >&2
    exit 1 ;;
esac

echo
echo "  Saysy is uninstalled."
[ -d "$KEEP" ] && echo "  Your screen recordings are still in $KEEP."
echo
exit 0
