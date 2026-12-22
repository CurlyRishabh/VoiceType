#!/usr/bin/env bash
# Clean local reinstall for testing: quits VoiceType, clears every macOS permission it has
# (stale entries from differently signed builds look "on" but don't apply), builds, installs
# to ~/Applications and opens it so the first-run card asks for the microphone again.
# Keeps the speech model, the Dictionary, settings and meetings.
set -euo pipefail
cd "$(dirname "$0")/.."
ID=dev.offline.voicetype.mac
APP="$HOME/Applications/VoiceType.app"

osascript -e "quit app id \"$ID\"" 2>/dev/null || true
sleep 2
pkill -x VoiceType 2>/dev/null || true

[[ "${SKIP_BUILD:-0}" == 1 ]] || scripts/build-dmg.sh
tccutil reset All "$ID" || true

rm -rf "$APP"
mkdir -p "$HOME/Applications"
ditto build/VoiceType.app "$APP"
rm -rf build/VoiceType.app # one copy only, so System Settings can't show two "VoiceType"s
xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true
codesign -d -r- "$APP" 2>&1 | tail -1
# The first-run card opens again, so it is checked with the new permissions.
defaults write "$HOME/Library/Containers/$ID/Data/Library/Preferences/$ID" onboarding_done -bool false
open "$APP"
echo "Installed $APP. Allow the microphone on the card. fn in every app and auto-paste are optional; System Audio Recording is asked on the first meeting."
