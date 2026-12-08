# MusicLock

MusicLock is a macOS screen saver that displays the current Apple Music or Spotify track, synchronized lyrics, and playback controls.

## Features

- Now playing from Spotify or Apple Music (the app that is actually playing wins when both are open)
- Synchronized lyrics from LRCLIB in a smoothly scrolling list, with a fuzzy-search fallback, instrumental detection and a lyrics timing offset
- Playback controls: play/pause, previous/next, ±10 s, seek on the progress bar or by clicking a lyric line
- Volume, shuffle and repeat controls, plus a favorite (heart) button for Apple Music (Spotify offers no scripting API for liking tracks)
- Nine layouts with an accent color taken from the artwork: Classic, Vinyl, Poster, Aurora, Minimal, Cover (full-screen artwork), Cassette (spinning tape reels), Ring (circular visualizer) and Magazine (editorial typography with the current lyric as a pull quote)
- Auto-hiding controls and slow content drift against burn-in
- Settings via **System Settings → Screen Saver → MusicLock → Options…**
- Menu bar icon: now playing, playback and favorite controls, start the screen saver, clear the lyrics/artwork cache, restart the bridge

To hide the menu bar icon use its **Hide Menu Bar Icon** item. To show it again:

```sh
defaults write com.mete.musiclockagent ShowMenuBarIcon -bool true
launchctl kickstart -k gui/$(id -u)/com.mete.musiclockagent
```

### Keyboard shortcuts

| Key | Action |
| --- | --- |
| Space | Play / pause |
| ← / → | Back / forward 10 s |
| N / P | Next / previous track |
| ↑ / ↓ | Volume |
| S / R | Shuffle / repeat |
| L | Favorite (Apple Music) |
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
