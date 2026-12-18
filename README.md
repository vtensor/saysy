<p align="center">
  <img src=".github/assets/banner.svg" alt="Saysy" width="100%">
</p>

<p align="center">Talk anywhere. Saysy types for you.</p>

<p align="center">
  <a href="https://www.npmjs.com/package/saysy"><img alt="npm" src="https://img.shields.io/npm/v/saysy?style=flat-square&label=npm&color=a68a64"></a>
  <a href="https://github.com/vtensor/saysy/actions/workflows/desktop.yml"><img alt="Build" src="https://img.shields.io/github/actions/workflow/status/vtensor/saysy/desktop.yml?style=flat-square&branch=main&label=build&color=6a8a73"></a>
  <img alt="macOS, Windows and Linux" src="https://img.shields.io/badge/platforms-macOS%20%C2%B7%20Windows%20%C2%B7%20Linux-6a8a73?style=flat-square">
</p>

---

Saysy is voice typing for your whole computer. Click into any text field, talk, and your words appear at the cursor while you speak. It sits quietly in the menu bar or system tray and works in every app: browsers, Slack, Notes, editors, terminals.

It runs on subscriptions you already have. Sign in with **Claude Code** or **Codex** and there is nothing new to pay for and no API key to manage. Prefer offline? Run a local speech model instead.

### Installation

```bash
# macOS and Linux
curl -fsSL https://vtensor.github.io/saysy/install | bash

# Windows (PowerShell)
irm https://vtensor.github.io/saysy/install.ps1 | iex

# Package managers
npm install -g saysy && saysy       # macOS, Windows and Linux (Node 18+)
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
saysy uninstall && npm uninstall -g saysy    # installed with npm
brew uninstall --zap --cask saysy            # installed with Homebrew
```

Each one removes the app, its settings, local models and login item. Your screen recordings are kept.

### Features

- **Live typing.** Words appear about a second behind your voice, in any app.
- **Your subscription, no API keys.** Uses your Claude Code or Codex sign-in, and switches between them if one signs out.
- **Offline when you want it.** Apple's on-device engine on Mac, or Whisper and Parakeet models on any platform.
- **Voice commands.** Say "screenshot", "screen record", "new line" or "stop listening" on their own.
- **Private by design.** No logs, no stored transcripts, audio sent only while you speak.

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
| [Speech engines](docs/engines.md) | Claude Code, Codex, Apple and the local models compared |
| [Permissions](docs/permissions.md) | What each system asks for, and why |
| [Privacy](docs/privacy.md) | What leaves your computer, and what never does |
| [Contributing](CONTRIBUTING.md) | Reporting problems and building from source |

> [!NOTE]
> The Claude Code and Codex speech services are the ones those apps use for their own voice input. They are not public APIs and may change. The offline engines keep working if they do.

### Community

Found a bug or have an idea? [Open an issue](https://github.com/vtensor/saysy/issues/new/choose). For security reports, see [SECURITY.md](SECURITY.md).
