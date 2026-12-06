#!/bin/bash
set -euo pipefail

LABEL="com.mete.musiclockagent"
DOMAIN="gui/$(id -u)"
SCREEN_SAVER_PATH="$HOME/Library/Screen Savers/MusicLock.saver"
AGENT_PATH="$HOME/Library/Application Support/MusicLock/MusicLockAgent"
AGENT_PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

if launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
    launchctl bootout "$DOMAIN/$LABEL"
fi

rm -f "$AGENT_PLIST" "$AGENT_PATH"
rm -rf "$SCREEN_SAVER_PATH"

echo "MusicLock screen saver and LaunchAgent removed. Lyrics and artwork cache preserved."
