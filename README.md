<p align="center">
  <img src=".github/assets/saysy-banner.svg" alt="Saysy" width="100%">
</p>

<p align="center">Talk anywhere. Saysy types for you.</p>

<p align="center">
  <a href="https://github.com/vtensor/saysy/releases/latest"><img alt="Release" src="https://img.shields.io/github/v/release/vtensor/saysy?style=flat-square&label=release&color=5e7a91"></a>
  <a href="https://github.com/vtensor/saysy/actions/workflows/desktop.yml"><img alt="Build" src="https://img.shields.io/github/actions/workflow/status/vtensor/saysy/desktop.yml?style=flat-square&branch=main&label=build&color=6a8a73"></a>
  <img alt="macOS, Windows and Linux" src="https://img.shields.io/badge/platforms-macOS%20%C2%B7%20Windows%20%C2%B7%20Linux-6a8a73?style=flat-square">
</p>

---

Saysy is voice typing for your whole computer. Click into any text field, talk, and your words appear at the cursor as you speak. It works in every app, from browsers and Slack to Notes, editors and terminals.

**Bring the subscription you already have.** Saysy runs on your Claude Code or Codex subscription. No API keys, nothing extra to pay.

**No subscription? No problem.** Use free, open-source speech models that run right on your computer, fully offline.

### Installation

```bash
# macOS and Linux
curl -fsSL https://vtensor.github.io/saysy/install | bash

# Windows (PowerShell)
irm https://vtensor.github.io/saysy/install.ps1 | iex

# Package managers
npm install -g @vtensor/saysy && saysy   # macOS, Windows and Linux (Node 18+)
brew tap vtensor/saysy && brew trust vtensor/saysy && brew install --cask saysy   # macOS
```

Then open Saysy, press **Connect** next to Claude Code or Codex, and start talking.

> [!TIP]
> Saysy types straight into the app you are using and never touches your clipboard. Prefer to paste yourself? Turn on **Copy to clipboard** in Settings.

### Uninstall

```bash
# macOS and Linux
curl -fsSL https://vtensor.github.io/saysy/uninstall | bash

# Windows (PowerShell)
irm https://vtensor.github.io/saysy/uninstall.ps1 | iex

# Package managers
saysy uninstall && npm uninstall -g @vtensor/saysy   # installed with npm
brew uninstall --zap --cask saysy                    # installed with Homebrew
```

Each one removes the app, its settings, local models and login item. Your screen recordings are kept.

### Features

- **Types as you speak.** Your words land in the app you are using, live, no copy and paste.
- **Claude Code or Codex.** Sign in with either one. Have both? Saysy keeps going if one signs out.
- **Free and offline.** Whisper and Parakeet open-source models on any platform, and Apple's on-device speech on Mac.
- **Voice commands.** Say "screenshot", "screen record", "new line" or "stop listening".
- **Everywhere you work.** macOS, Windows and Linux, from the menu bar or system tray.

### Voice commands

| Say this on its own | What happens |
| :- | :- |
| "Screenshot" | Captures the screen under your mouse and pastes it |
| "Screen record", then "Stop" | Records the screen to your Movies or Videos folder |
| "New line" | Presses Return |
| "Stop listening" | Pauses Saysy |

Pause or resume any time with <kbd>⌃</kbd> <kbd>⌥</kbd> <kbd>D</kbd> on Mac, or <kbd>Ctrl</kbd> <kbd>Alt</kbd> <kbd>D</kbd> on Windows and Linux.

### Documentation

| Guide | What it covers |
| :- | :- |
| [Using Saysy](docs/usage.md) | Listening, voice commands, typing and the clipboard |
| [Speech engines](docs/engines.md) | Claude Code, Codex and the free offline models |
| [Permissions](docs/permissions.md) | What each system asks for, and why |
| [Privacy](docs/privacy.md) | What leaves your computer, and what never does |
| [Contributing](CONTRIBUTING.md) | Reporting problems and building from source |

### Community

Found a bug or have an idea? [Open an issue](https://github.com/vtensor/saysy/issues/new/choose). For security reports, see [SECURITY.md](SECURITY.md).
