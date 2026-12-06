#!/bin/bash
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCREEN_SAVER_ROOT="$HOME/Library/Screen Savers"
SCREEN_SAVER_PATH="$SCREEN_SAVER_ROOT/MusicLock.saver"
SCREEN_SAVER_EXECUTABLE="$SCREEN_SAVER_PATH/Contents/MacOS/MusicLock"
APPLICATION_SUPPORT_ROOT="$HOME/Library/Application Support/MusicLock"
AGENT_PATH="$APPLICATION_SUPPORT_ROOT/MusicLockAgent"
LAUNCH_AGENTS_ROOT="$HOME/Library/LaunchAgents"
AGENT_PLIST="$LAUNCH_AGENTS_ROOT/com.mete.musiclockagent.plist"
LABEL="com.mete.musiclockagent"
DOMAIN="gui/$(id -u)"

mkdir -p "$SCREEN_SAVER_ROOT" "$APPLICATION_SUPPORT_ROOT" "$LAUNCH_AGENTS_ROOT" "$HOME/Library/Logs"
STAGE_ROOT="$(mktemp -d "$SCREEN_SAVER_ROOT/.MusicLockUpdate.XXXXXX")"
SAVER_STAGE="$STAGE_ROOT/MusicLock.saver"
AGENT_STAGE="$STAGE_ROOT/MusicLockAgent"
PLIST_STAGE="$STAGE_ROOT/com.mete.musiclockagent.plist"
DEPLOYMENT_STARTED=0
SERVICE_WAS_LOADED=0
PREVIOUS_PROGRAM=""

write_agent_plist() {
    local plist_path="$1"
    local executable_path="$2"

    /usr/libexec/PlistBuddy \
        -c "Add :Label string $LABEL" \
        -c "Add :ProgramArguments array" \
        -c "Add :ProgramArguments:0 string $executable_path" \
        -c "Add :RunAtLoad bool true" \
        -c "Add :KeepAlive bool true" \
        -c "Add :StandardOutPath string $HOME/Library/Logs/musiclockagent.out.log" \
        -c "Add :StandardErrorPath string $HOME/Library/Logs/musiclockagent.err.log" \
        "$plist_path"
}

restore_previous_installation() {
    launchctl bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || true

    if [[ -e "$STAGE_ROOT/previous-MusicLock.saver" ]]; then
        if [[ -e "$SCREEN_SAVER_PATH" ]]; then
            mv "$SCREEN_SAVER_PATH" "$STAGE_ROOT/failed-MusicLock.saver"
        fi
        mv "$STAGE_ROOT/previous-MusicLock.saver" "$SCREEN_SAVER_PATH"
    fi
    if [[ -e "$STAGE_ROOT/previous-MusicLockAgent" ]]; then
        if [[ -e "$AGENT_PATH" ]]; then
            mv "$AGENT_PATH" "$STAGE_ROOT/failed-MusicLockAgent"
        fi
        mv "$STAGE_ROOT/previous-MusicLockAgent" "$AGENT_PATH"
    fi
    if [[ -e "$STAGE_ROOT/previous-com.mete.musiclockagent.plist" ]]; then
        if [[ -e "$AGENT_PLIST" ]]; then
            mv "$AGENT_PLIST" "$STAGE_ROOT/failed-com.mete.musiclockagent.plist"
        fi
        mv "$STAGE_ROOT/previous-com.mete.musiclockagent.plist" "$AGENT_PLIST"
    fi

    if (( SERVICE_WAS_LOADED )); then
        if ! plutil -lint "$AGENT_PLIST" >/dev/null 2>&1; then
            if [[ -x "$PREVIOUS_PROGRAM" ]]; then
                write_agent_plist "$STAGE_ROOT/rollback.plist" "$PREVIOUS_PROGRAM"
                mv "$STAGE_ROOT/rollback.plist" "$AGENT_PLIST"
            else
                echo "Önceki agent yolu bulunamadı; launchd servisi geri yüklenemedi." >&2
                return 1
            fi
        fi
        launchctl bootstrap "$DOMAIN" "$AGENT_PLIST"
    fi
}

finish() {
    local status=$?
    trap - EXIT
    if (( status != 0 && DEPLOYMENT_STARTED )); then
        echo "Güncelleme başarısız; önceki kurulum geri yükleniyor." >&2
        restore_previous_installation || echo "Otomatik geri yükleme tamamlanamadı." >&2
    fi
    rm -rf "$STAGE_ROOT"
    exit "$status"
}
trap finish EXIT

mkdir -p "$SAVER_STAGE/Contents/MacOS"
cp "$PROJECT_ROOT/MusicLockSaver-Info.plist" "$SAVER_STAGE/Contents/Info.plist"

swiftc "$PROJECT_ROOT/MusicLockAgent.swift" -framework AppKit -o "$AGENT_STAGE"
swiftc "$PROJECT_ROOT/MusicLockSaver.swift" \
    -emit-library -Xlinker -bundle \
    -framework ScreenSaver -framework SwiftUI -framework AppKit \
    -o "$SAVER_STAGE/Contents/MacOS/MusicLock"

write_agent_plist "$PLIST_STAGE" "$AGENT_PATH"
plutil -lint "$PLIST_STAGE"
codesign --force --deep --sign - "$SAVER_STAGE"
codesign --verify --deep --strict "$SAVER_STAGE"

if launchctl print "$DOMAIN/$LABEL" >"$STAGE_ROOT/previous-job.txt" 2>&1; then
    SERVICE_WAS_LOADED=1
    PREVIOUS_PROGRAM="$(sed -n 's/^[[:space:]]*program = //p' "$STAGE_ROOT/previous-job.txt" | head -n 1)"
fi

for pid in $(pgrep -x legacyScreenSaver || true); do
    if lsof -p "$pid" 2>/dev/null | grep -Fq "$SCREEN_SAVER_EXECUTABLE"; then
        kill "$pid"
        for _ in {1..50}; do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.1
        done
        if kill -0 "$pid" 2>/dev/null; then
            echo "MusicLock ekran koruyucusu kapanmadı; güncelleme iptal edildi." >&2
            exit 1
        fi
    fi
done

if (( SERVICE_WAS_LOADED )); then
    launchctl bootout "$DOMAIN/$LABEL"
fi

DEPLOYMENT_STARTED=1
[[ ! -e "$SCREEN_SAVER_PATH" ]] || mv "$SCREEN_SAVER_PATH" "$STAGE_ROOT/previous-MusicLock.saver"
[[ ! -e "$AGENT_PATH" ]] || mv "$AGENT_PATH" "$STAGE_ROOT/previous-MusicLockAgent"
[[ ! -e "$AGENT_PLIST" ]] || mv "$AGENT_PLIST" "$STAGE_ROOT/previous-com.mete.musiclockagent.plist"

mv "$SAVER_STAGE" "$SCREEN_SAVER_PATH"
mv "$AGENT_STAGE" "$AGENT_PATH"
mv "$PLIST_STAGE" "$AGENT_PLIST"

codesign --verify --deep --strict "$SCREEN_SAVER_PATH"
plutil -lint "$AGENT_PLIST"
launchctl bootstrap "$DOMAIN" "$AGENT_PLIST"

healthy=0
for _ in {1..20}; do
    if curl --silent --show-error --fail --max-time 1 \
        http://127.0.0.1:27491/nowplaying \
        -o "$STAGE_ROOT/nowplaying.json" 2>/dev/null \
        && grep -q '"playing"' "$STAGE_ROOT/nowplaying.json"; then
        healthy=1
        break
    fi
    sleep 0.25
done

if (( ! healthy )); then
    echo "MusicLock bridge sağlık kontrolünü geçemedi." >&2
    exit 1
fi

if ! launchctl print "$DOMAIN/$LABEL" | grep -Fq "program = $AGENT_PATH"; then
    echo "launchd beklenen MusicLock agent yolunu çalıştırmıyor." >&2
    exit 1
fi

DEPLOYMENT_STARTED=0
echo "MusicLock güncellendi. Yerel güncelleme: $PROJECT_ROOT/build.sh"
echo "Homebrew ile güncelle: brew upgrade kayametehan/homebrew-musiclock/musiclock"
