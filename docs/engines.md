# Speech engines

Saysy turns your voice into text with whichever engine suits you. Pick one in Settings, Engine.

## With a subscription

| Engine | Platforms | What you need |
| :- | :- | :- |
| **Claude Code** | macOS, Windows, Linux | A Claude Code subscription |
| **Codex** | macOS, Windows, Linux | A Codex (ChatGPT) subscription |

Press **Connect** in Settings and sign in once. There are no API keys and no extra charges: Saysy uses the same speech service those apps use for their own voice input.

The first one you connect becomes your engine, and you can switch any time. If you connect both, Saysy moves to the other one on its own whenever one is signed out.

## Free and offline

| Engine | Platforms | Best for |
| :- | :- | :- |
| **Whisper Large v3 Turbo** | macOS, Windows, Linux | Hindi and many other languages |
| **Parakeet TDT 0.6B** | macOS, Windows, Linux | English, highest accuracy |
| **Apple** | macOS | Built in, nothing to download |

Whisper and Parakeet are open-source models that run on your own computer. Saysy downloads one only when you pick it, after showing its size, and Remove deletes it again. Once downloaded, they work with no internet at all.

## How the text arrives

- Claude Code and Apple type word by word while you speak.
- Codex and the offline models type each phrase the moment you pause.

## Good to know

The Claude Code and Codex speech services are not public APIs, so they may change. The offline engines keep working if they do.

[Back to README](../README.md)
