#!/usr/bin/env bash
# Build-time only. Prefer an installed model, but never trust a file by name alone.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NAME=ggml-large-v3-turbo-q5_0.bin
SHA256=394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2
DEST="$ROOT/vendor/whisper/$NAME"
LOCAL="$HOME/Library/Application Support/VoiceType/Models/whisper/$NAME"
valid() { [[ -f "$1" && "$(shasum -a 256 "$1" | cut -d ' ' -f1)" == "$SHA256" ]]; }
if valid "$DEST"; then echo "$NAME already verified"; exit 0; fi
mkdir -p "$ROOT/vendor/whisper"
TMP="$(mktemp -d "$ROOT/vendor/whisper/.fetch.XXXXXXXX")"
trap 'rm -rf "$TMP"' EXIT
if [[ -f "$LOCAL" ]]; then
  cp -c "$LOCAL" "$TMP/model" 2>/dev/null || cp "$LOCAL" "$TMP/model"
fi
if ! valid "$TMP/model"; then
  curl -fL --retry 3 -o "$TMP/download" "https://github.com/CurlyRishabh/VoiceType/releases/download/models-v1/$NAME"
  valid "$TMP/download" || { echo 'Whisper checksum mismatch' >&2; exit 1; }
  mv -f "$TMP/download" "$TMP/model"
fi
mv -f "$TMP/model" "$DEST"
echo "$NAME verified"
