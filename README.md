# MusicLock

MusicLock is a macOS screen saver that displays the current Apple Music or Spotify track, synchronized lyrics, and playback controls.

## Features

- Now playing from Spotify or Apple Music (the app that is actually playing wins when both are open)
- Synchronized lyrics from LRCLIB with a fuzzy-search fallback, instrumental detection and a lyrics timing offset
- Playback controls: play/pause, previous/next, ±10 s, seek on the progress bar or by clicking a lyric line
- Volume, shuffle and repeat controls
- Five layouts (Classic, Vinyl, Poster, Aurora, Minimal) with an accent color taken from the artwork
- Clock and date, auto-hiding controls and slow content drift against burn-in
- Settings via **System Settings → Screen Saver → MusicLock → Options…**

### Keyboard shortcuts

| Key | Action |
| --- | --- |
| Space | Play / pause |
| ← / → | Back / forward 10 s |
| N / P | Next / previous track |
| ↑ / ↓ | Volume |
| S / R | Shuffle / repeat |
| [ / ] (or , / .) | Shift lyrics timing by 0.25 s, 0 resets |
| T | Next layout |

## Install with Homebrew

Requires macOS 13 or later and the Xcode Command Line Tools (for `swiftc`):

```sh
xcode-select --install
brew trust --cask kayametehan/musiclock/musiclock
brew install --cask kayametehan/musiclock/musiclock
```

The trust command is required once for Homebrew's custom-tap security prompt.

The installer builds the screen saver locally, installs the MusicLock bridge as a LaunchAgent, and checks that the local bridge starts. Then select **MusicLock** in **System Settings → Screen Saver**.

Homebrew upgrades use:

```sh
brew upgrade --cask musiclock
```

To remove MusicLock's screen saver and LaunchAgent before uninstalling the formula:

```sh
musiclock-uninstall
brew uninstall --cask musiclock
```

The uninstaller leaves MusicLock's lyrics and artwork cache intact.

## Build and install from source

```sh
./build.sh
```

The build script compiles the screen saver and bridge, installs them for the current macOS user, and verifies the local bridge.
