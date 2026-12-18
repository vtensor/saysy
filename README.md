# Saysy

Voice typing for Mac, Windows and Linux. Click into any text field, talk, and Saysy types your words as you speak.

Saysy runs on subscriptions you already have: your Claude Code login or your Codex (ChatGPT) login. It can also run a speech model fully offline on your own machine.

[Install](#install) · [How it works](#how-it-works) · [Speech engines](#speech-engines) · [Permissions](#permissions) · [Privacy](#privacy) · [Build from source](#build-from-source) · [Contributing](#contributing)

## Features

- **Live typing.** Words appear in the focused app about a second behind your voice, phrase by phrase.
- **Works everywhere you type.** Native apps, browsers, Slack, Discord, editors and terminals.
- **No new account.** Uses your existing Claude Code or Codex sign-in. No API keys.
- **Offline option.** Optional local models (Whisper Large v3 Turbo, Parakeet 0.6B), downloaded only when you ask.
- **Voice commands.** Say "screenshot" or "screen record" on their own to capture your screen.
- **Quiet by design.** A small menu bar or tray icon, a soft wave while you talk, no logs.

## Install

macOS and Linux:

```bash
curl -fsSL https://vtensor.github.io/saysy/install | bash
```

Windows (PowerShell):

```powershell
irm https://vtensor.github.io/saysy/install.ps1 | iex
```

Or with a package manager:

```bash
brew tap vtensor/saysy && brew trust vtensor/saysy && brew install --cask saysy   # macOS, Homebrew 6
npm install -g saysy && saysy      # macOS, Linux and Windows, Node 18 or later
```

| Platform | What the installer does |
| :- | :- |
| macOS 13 or later | Builds Saysy from source with Apple's Command Line Tools, signs it locally and installs it to `~/Applications` |
| Linux x86_64 | Installs the `.deb` on Debian and Ubuntu, or an AppImage in `~/.local/bin` elsewhere |
| Windows 10 and 11 | Runs the installer for your user account, so no admin rights are needed |

After installing, sign in to at least one engine. Saysy's Settings has a Connect button for each, or run `claude auth login` or `codex login` yourself.

## How it works

1. Saysy listens while it is on. The icon is white when listening and grey when paused.
2. Click into any text field and talk. Your words are typed at the cursor as you speak.
3. Pause and resume with ⌃⌥D on Mac or Ctrl+Alt+D on Windows and Linux. On a Mac you can also use a trackpad gesture, set in Settings.

### Voice commands

| Say this on its own | What happens |
| :- | :- |
| "Screenshot" | Captures the screen under your mouse and pastes it |
| "Screen record", then "Stop" | Records the screen and saves the video to your Movies or Videos folder |
| "New line" | Presses Return |
| "Stop listening" | Pauses Saysy |

A command only runs when you say it on its own and then pause. Inside a sentence, the same words are typed as text.

### Typing or clipboard

By default Saysy types into the app you are using and never touches your clipboard. If you prefer to paste yourself, choose "Copy to clipboard" in Settings. Saysy then copies each sentence and clears it again after you paste (after 30 seconds on Windows and Linux).

## Speech engines

| Engine | Mac | Windows and Linux | Live typing |
| :- | :- | :- | :- |
| Claude Code | Your Claude Code login | Your Claude Code login | Yes |
| Codex | Your Codex login | Your Codex login | In short pieces |
| Apple | Built in, offline | Not available | In short pieces |
| Local, Multilingual | Whisper Large v3 Turbo 4-bit on MLX | Whisper Large v3 Turbo (GGUF) on transcribe.cpp | In short pieces |
| Local, High accuracy English | Parakeet TDT 0.6B on MLX | Parakeet TDT 0.6B (GGUF) on transcribe.cpp | In short pieces |

- The first engine you connect becomes the default. You can change it in Settings, Engine.
- If the default engine is signed out, Saysy quietly uses the other subscription so dictation keeps working.
- Local models are never downloaded on their own. Picking one shows what will be downloaded and its size, and nothing is fetched until you confirm. Remove deletes it again.
- The Multilingual model handles Hindi and many other languages. The English model is the most accurate for English.

The Claude Code and Codex speech services are the ones those apps use for their own voice input. They are not public APIs and may change without notice. The offline engines keep working if they do.

## Permissions

### macOS

| Permission | Why | When it is asked |
| :- | :- | :- |
| Microphone | To hear you | First run |
| App control | To type into other apps | First run, from Saysy's Get Started page |
| Screen Recording | For "screenshot" and "screen record" | The first time you use them |

On macOS 27 and later, app control lives in System Settings, Privacy and Security, System and App Protection Override. Select Saysy and press Choose Apps to pick the apps it may type into. This is the recommended option. You can instead allow every app, which macOS describes with a stronger warning. On macOS 13 to 26 this is the Accessibility list, and one switch covers every app.

If you talk into an app Saysy is not allowed to use, nothing is typed or copied. Saysy shows a short notice with a button that opens the right page.

### Windows and Linux

| Permission | Windows | Linux |
| :- | :- | :- |
| Microphone | Windows privacy settings | Usually allowed |
| Typing into other apps | Not needed | Works on X11. Wayland may limit it |
| Screen recording | Needs ffmpeg | X11, needs ffmpeg |

## Privacy

- Audio is sent only while you are speaking, and only to the engine you chose.
- With Apple or a local model, nothing leaves your computer.
- Saysy keeps no logs and never stores what you say.
- Codex's service keeps uploaded audio for up to 30 days, according to its responses. Choose Claude Code or a local model if that matters to you.

## Build from source

```
saysy/
  mac/        Native Swift app (macOS)
  desktop/    Tauri 2 and Rust app (Windows and Linux)
  install.sh  Installer for macOS and Linux
  install.ps1 Installer for Windows
```

macOS:

```bash
git clone https://github.com/vtensor/saysy && cd saysy/mac && bash install.sh
```

Windows and Linux (needs Rust and the Tauri CLI):

```bash
python3 desktop/scripts/make_icons.py desktop/src-tauri/icons   # needs Pillow
cd desktop/src-tauri
cargo test
cargo tauri build
```

On Linux, install the WebKitGTK, GTK, ALSA and xdo development packages first. The exact list is in [`.github/workflows/desktop.yml`](.github/workflows/desktop.yml).

Every push is built and tested on Windows and Linux by GitHub Actions: unit tests, both local models transcribing a spoken test clip, and an app launch check. Tagged versions are published to Releases automatically.

## Contributing

Found a problem or have an idea? [Open an issue](https://github.com/vtensor/saysy/issues/new/choose). Please include your system, the engine you use and the app you were talking into.

Pull requests are limited to maintainers for now.

## License

[MIT](LICENSE)
