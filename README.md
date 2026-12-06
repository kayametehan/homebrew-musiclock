# MusicLock

MusicLock is a macOS screen saver that displays the current Apple Music or Spotify track, synchronized lyrics, and playback controls.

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
