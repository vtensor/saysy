# Contributing to Saysy

Thanks for helping make Saysy better.

## Reporting a problem

[Open an issue](https://github.com/vtensor/saysy/issues/new/choose) and include:

- Your system (for example macOS 27.3, Windows 11, Ubuntu 24.04)
- The Saysy version, shown in Settings, About
- The speech engine you use
- The app you were talking into, and what happened

Saysy keeps no logs, so these details are what make a bug fixable.

## Ideas

Feature ideas are welcome as issues too. Say what you were trying to do, not only the feature you have in mind.

## Pull requests

Pull requests are limited to maintainers for now. If you have a fix, open an issue describing it and it will be picked up.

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

### macOS

```bash
git clone https://github.com/vtensor/saysy && cd saysy/mac && bash install.sh
```

### Windows and Linux

Needs Rust, the Tauri CLI and Python with Pillow.

```bash
git clone https://github.com/vtensor/saysy && cd saysy
python3 desktop/scripts/make_icons.py desktop/src-tauri/icons
cd desktop/src-tauri && cargo test && cargo tauri build
```

On Linux, install the WebKitGTK, GTK, ALSA and xdo development packages first. The full list is in [`.github/workflows/desktop.yml`](.github/workflows/desktop.yml).

Every push is built and tested on Windows and Linux by GitHub Actions, including both local models transcribing a spoken test clip. Tagged versions are published to [Releases](https://github.com/vtensor/saysy/releases) automatically.
