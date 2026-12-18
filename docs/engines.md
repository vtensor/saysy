# Speech engines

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

[Back to README](../README.md)
