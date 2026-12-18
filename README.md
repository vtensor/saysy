<p align="center">
  <img src=".github/assets/logo.svg" alt="Saysy app icon" width="140">
</p>

<h1 align="center">Saysy</h1>

<p align="center">Talk anywhere. Saysy types for you.</p>

<p align="center">
  <a href="#install"><strong>Install</strong></a> &middot;
  <a href="#usage"><strong>Usage</strong></a> &middot;
  <a href="#speech-engines"><strong>Engines</strong></a> &middot;
  <a href="#privacy"><strong>Privacy</strong></a> &middot;
  <a href="https://github.com/vtensor/saysy/issues/new/choose"><strong>Report an issue</strong></a>
</p>

<p align="center">
  <a href="https://github.com/vtensor/saysy/releases/latest"><img src="https://img.shields.io/github/v/release/vtensor/saysy?color=3a3a3c&label=release" alt="Latest release"></a>
  <a href="https://github.com/vtensor/saysy/actions/workflows/desktop.yml"><img src="https://img.shields.io/github/actions/workflow/status/vtensor/saysy/desktop.yml?branch=main&label=build" alt="Build status"></a>
  <img src="https://img.shields.io/badge/platform-macOS%20%7C%20Windows%20%7C%20Linux-3a3a3c" alt="macOS, Windows and Linux">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-3a3a3c" alt="MIT license"></a>
</p>

Saysy is voice typing for your whole computer. Click into any text field, talk, and your words are typed at the cursor while you speak. It lives in the menu bar or system tray and works in every app: browsers, Slack, Notes, editors, terminals.

It runs on subscriptions you already have. Sign in with Claude Code or Codex and there is nothing new to pay for and no API key to manage. You can also run a speech model fully offline.

## Install

**macOS and Linux**

```bash
curl -fsSL https://vtensor.github.io/saysy/install | bash
```

**Windows** (PowerShell)

```powershell
irm https://vtensor.github.io/saysy/install.ps1 | iex
```

Then open Saysy, press **Connect** next to Claude Code or Codex, and start talking.

<details>
<summary><strong>Homebrew</strong></summary>

```bash
brew tap vtensor/saysy && brew trust vtensor/saysy && brew install --cask saysy
```

Homebrew asks you to trust a tap once before it installs from it. Update with `brew upgrade --cask --greedy saysy`.
</details>

<details>
<summary><strong>npm</strong></summary>

```bash
npm install -g saysy && saysy
```

Works on macOS, Windows and Linux with Node 18 or later. The first `saysy` installs the app and opens it. `saysy install` updates it.
</details>

<details>
<summary><strong>What the installer does</strong></summary>

| Platform | Steps |
| :- | :- |
| macOS 13 or later | Builds Saysy from source with Apple's Command Line Tools, signs it on your Mac so permissions stay granted across updates, and installs it to `~/Applications` |
| Linux x86_64 | Installs the `.deb` on Ubuntu 24.04 or later and Debian 13, or an AppImage in `~/.local/bin` on other distributions |
| Windows 10 and 11 | Runs the installer for your user account. No admin rights needed |

The installers are short shell scripts. Read them first if you like: [`install.sh`](install.sh), [`install.ps1`](install.ps1), [`mac/install.sh`](mac/install.sh).
</details>

<details>
<summary><strong>Uninstall</strong></summary>

**macOS and Linux**

```bash
curl -fsSL https://vtensor.github.io/saysy/uninstall | bash
```

**Windows** (PowerShell)

```powershell
irm https://vtensor.github.io/saysy/uninstall.ps1 | iex
```

This removes the app, its settings, local models and login item. Your screen recordings are kept.
</details>

## Usage

1. Saysy listens while it is on. The icon is white when listening and grey when paused.
2. Click into a text field and talk. Words are typed at the cursor as you speak.
3. Pause or resume with <kbd>⌃</kbd><kbd>⌥</kbd><kbd>D</kbd> on Mac, or <kbd>Ctrl</kbd><kbd>Alt</kbd><kbd>D</kbd> on Windows and Linux.

### Voice commands

| Say this on its own | What happens |
| :- | :- |
| "Screenshot" | Captures the screen under your mouse and pastes it |
| "Screen record", then "Stop" | Records the screen and saves the video to Movies or Videos |
| "New line" | Presses Return |
| "Stop listening" | Pauses Saysy |

A command runs only when you say it by itself and then pause. Inside a sentence, the same words are typed as text.

### Typing and the clipboard

Saysy types straight into the app you are using and never touches your clipboard. If you would rather paste yourself, turn on **Copy to clipboard** in Settings. Only then are sentences copied, and they are cleared again after you paste.

## Speech engines

| Engine | Platforms | Needs | How text appears |
| :- | :- | :- | :- |
| **Claude Code** (default) | macOS, Windows, Linux | Claude Code login | Word by word while you speak |
| **Codex** | macOS, Windows, Linux | Codex (ChatGPT) login | Phrase by phrase, about a second after each phrase |
| **Apple** | macOS | Nothing, built in | Word by word while you speak, offline |
| **Local Whisper Large v3 Turbo** | macOS, Windows, Linux | One-time download | Phrase by phrase, offline, many languages |
| **Local Parakeet TDT 0.6B** | macOS, Windows, Linux | One-time download | Phrase by phrase, offline, English |

- The first engine you connect becomes the default. Change it any time in Settings.
- If your Claude Code or Codex login expires, Saysy switches to the other one without interrupting you.
- Claude Code's speech service streams text back while you talk. Codex's service only accepts finished audio, so Saysy sends each phrase the moment you pause and types it as soon as it returns.
- Local models download only when you pick one, after showing their size. Remove deletes them.
- The Claude Code and Codex speech services are the ones those apps use for their own voice input. They are not public APIs and may change. The offline engines keep working if they do.

## Permissions

**macOS**

| Permission | Why | When |
| :- | :- | :- |
| Microphone | To hear you | First launch |
| App control | To type into other apps | First launch |
| Screen Recording | For "screenshot" and "screen record" | First time you use them |

On macOS 27 and later, app control is in System Settings, Privacy and Security, **System and App Protection Override**. Select Saysy and press **Choose Apps** to pick the apps it may type into. On macOS 13 to 26 it is the Accessibility list. If you talk into an app Saysy is not allowed to use, nothing is typed or copied, and Saysy offers a button that opens the right page.

**Windows and Linux**

| Permission | Windows | Linux |
| :- | :- | :- |
| Microphone | Windows privacy settings | Usually allowed |
| Typing into other apps | Not needed | Works on X11. Some Wayland desktops block it |
| Screen recording | Needs ffmpeg | X11, needs ffmpeg |

## Privacy

- Audio is sent only while you speak, and only to the engine you chose.
- With Apple or a local model, nothing leaves your computer.
- Saysy keeps no logs and never stores what you say.
- Codex's service keeps uploaded audio for up to 30 days, according to its responses. Use Claude Code or a local model if that matters to you.

## Building from source

```
mac/            Native Swift app for macOS
desktop/        Tauri 2 and Rust app for Windows and Linux
docs/           Short install links served by GitHub Pages
install.sh      Installer for macOS and Linux
install.ps1     Installer for Windows
uninstall.sh    Uninstaller for macOS and Linux
uninstall.ps1   Uninstaller for Windows
```

**macOS**

```bash
git clone https://github.com/vtensor/saysy && cd saysy/mac && bash install.sh
```

**Windows and Linux** (needs Rust, the Tauri CLI and Python with Pillow)

```bash
git clone https://github.com/vtensor/saysy && cd saysy
python3 desktop/scripts/make_icons.py desktop/src-tauri/icons
cd desktop/src-tauri && cargo test && cargo tauri build
```

On Linux, install the WebKitGTK, GTK, ALSA and xdo development packages first. The full list is in [`.github/workflows/desktop.yml`](.github/workflows/desktop.yml).

Every push is built and tested on Windows and Linux by GitHub Actions, including both local models transcribing a spoken test clip. Tagged versions are published to [Releases](https://github.com/vtensor/saysy/releases) automatically.

## Contributing

Found a bug or have an idea? [Open an issue](https://github.com/vtensor/saysy/issues/new/choose) with your system, the engine you use and the app you were talking into. Pull requests are limited to maintainers for now.

## License

[MIT](LICENSE)
