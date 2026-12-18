#!/usr/bin/env bash
# Builds VoiceType.app (ad-hoc signed, App Sandbox, no network entitlement) and both disk images.
# Usage: scripts/build-dmg.sh [--lite-only]
#        FIRSTRUN_TEST=1 scripts/build-dmg.sh   only build/firstrun/VoiceType First Run.app: the full
#          app under its own bundle id and data folder, so first-run tests never touch the installed
#          VoiceType. VOICETYPE_FIRSTRUN_RESET=1 in its environment makes it start from nothing.
set -euo pipefail

if [[ $# -gt 1 || ( $# == 1 && "$1" != --lite-only ) ]]; then
  echo "Usage: $0 [--lite-only]" >&2; exit 2
fi
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
OUT="$ROOT/build"
NAME="VoiceType"
BUNDLE_ID="dev.offline.voicetype.mac"
if [[ ${FIRSTRUN_TEST:-0} == 1 ]]; then
  OUT="$ROOT/build/firstrun"
  NAME="VoiceType First Run"
  BUNDLE_ID="dev.offline.voicetype.firstrun"
  # The app finds its data folder from these two values (AppIdentity.swift): they must be the same.
  grep -Fq "\"$BUNDLE_ID\"" Sources/VoiceTypeCore/AppIdentity.swift && grep -Fq "\"$NAME\"" Sources/VoiceTypeCore/AppIdentity.swift \
    || { echo "FIRSTRUN_TEST: id or folder name differs from AppIdentity.swift" >&2; exit 1; }
fi
APP="$OUT/$NAME.app"
# The one folder of the real home the sandbox opens: the app's data folder, named after the app.
ENTITLEMENTS="$OUT/VoiceType.entitlements"
PLUGINS="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"

echo "==> sherpa-onnx libraries"
scripts/fetch-sherpa.sh
echo "==> whisper.cpp framework"
scripts/fetch-whisper-cpp.sh
echo "==> Silero VAD (bundled)"
scripts/fetch-vad.sh
echo "==> speaker models (bundled)"
scripts/fetch-diarization.sh

echo "==> unit tests"
TEST_FLAGS=()
[[ -d "$PLUGINS" ]] && TEST_FLAGS=(-Xswiftc -plugin-path -Xswiftc "$PLUGINS")
TEST_LOG="$(mktemp)"
TEST_OK=1
swift test ${TEST_FLAGS[@]+"${TEST_FLAGS[@]}"} >"$TEST_LOG" 2>&1 || TEST_OK=0 # bash 3.2: an empty array is "unbound"
grep -E "Test run with|error:|✘" "$TEST_LOG" || true
rm -f "$TEST_LOG"
[[ $TEST_OK == 1 ]] || { echo "Unit tests failed" >&2; exit 1; }

echo "==> release build"
swift build -c release --arch arm64

echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
cp "$(swift build -c release --arch arm64 --show-bin-path)/VoiceType" "$APP/Contents/MacOS/VoiceType"
# Without local symbols: 5.9 MB -> 2.5 MB. Crash reports then show addresses for the app's own code:
# its symbols are kept next to the DMG (VoiceType.dSYM.zip, not shipped) to read them.
strip -x "$APP/Contents/MacOS/VoiceType"
rm -f "$OUT/VoiceType.dSYM.zip"
ditto -c -k --keepParent "$(swift build -c release --arch arm64 --show-bin-path)/VoiceType.dSYM" "$OUT/VoiceType.dSYM.zip"
cp vendor/sherpa-onnx/lib/libsherpa-onnx-c-api.dylib vendor/sherpa-onnx/lib/libonnxruntime.dylib "$APP/Contents/Frameworks/"
# Without their local symbols (not needed to run or to link): 32 MB -> 21 MB.
strip -x "$APP/Contents/Frameworks/"*.dylib
# whisper.cpp: Apple-silicon slice only, without headers (not needed at run time).
WFW="$APP/Contents/Frameworks/whisper.framework"
ditto --arch arm64 vendor/whisper.xcframework/macos-arm64_x86_64/whisper.framework "$WFW"
rm -rf "$WFW/Headers" "$WFW/Modules" "$WFW/Versions/A/Headers" "$WFW/Versions/A/Modules"
strip -x "$WFW/Versions/A/whisper"
cp Resources/Info.plist "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" -c "Set :CFBundleName $NAME" \
  -c "Set :CFBundleDisplayName $NAME" "$APP/Contents/Info.plist"
sed "s#/Library/Application Support/VoiceType/#/Library/Application Support/$NAME/#" Resources/VoiceType.entitlements >"$ENTITLEMENTS"
# Silero VAD ships in the app (0.6 MB), in both editions.
mkdir -p "$APP/Contents/Resources/models/vad"
cp vendor/silero_vad.onnx "$APP/Contents/Resources/models/vad/"
# Speaker models (about 17 MB) for telling the other people on a call apart.
mkdir -p "$APP/Contents/Resources/models/diarization"
cp vendor/diarization/segmentation.onnx vendor/diarization/embedding.onnx "$APP/Contents/Resources/models/diarization/"
cp Resources/THIRD_PARTY_NOTICES.txt "$APP/Contents/Resources/THIRD_PARTY_NOTICES.txt"

# App icon
ICONSET="$OUT/AppIcon.iconset"
rm -rf "$ICONSET" && mkdir -p "$ICONSET"
swift scripts/make-icon.swift "$OUT/icon1024.png"
for s in 16 32 128 256 512; do
  sips -z $s $s "$OUT/icon1024.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) "$OUT/icon1024.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# A stable identity keeps macOS permissions (mic, Accessibility, Input Monitoring) across rebuilds;
# ad-hoc ("-") changes identity every build, so macOS asks again. Override: SIGN_ID="Name" scripts/build-dmg.sh
SIGN_ID="${SIGN_ID:-VoiceType Local}"
security find-identity -p codesigning | grep -qF "\"$SIGN_ID\"" || SIGN_ID="-"
echo "==> signing ($([[ $SIGN_ID == "-" ]] && echo "ad-hoc: permissions reset on every build" || echo "$SIGN_ID")) with sandbox entitlements"
codesign --force --sign "$SIGN_ID" "$APP/Contents/Frameworks/"*.dylib
codesign --force --sign "$SIGN_ID" "$APP/Contents/Frameworks/whisper.framework"
sign() {
  echo "==> $1: signing and checking privacy"
  codesign --force --sign "$SIGN_ID" --entitlements "$ENTITLEMENTS" "$APP"
  codesign --verify --deep --strict "$APP"
  local ent
  ent="$(codesign -d --entitlements - --xml "$APP" 2>/dev/null)"
  if ! tr -d '[:space:]' <<<"$ent" | grep -Fq '<key>com.apple.security.app-sandbox</key><true/>'; then
    echo "PRIVACY: sandbox entitlement missing or disabled" >&2; exit 1
  fi
  if grep -Fq "com.apple.security.network" <<<"$ent"; then echo "PRIVACY: network entitlement present!" >&2; exit 1; fi
  if ! grep -Fq "<string>/Library/Application Support/$NAME/</string>" <<<"$ent"; then
    echo "PRIVACY: the sandbox does not open this app's own data folder" >&2; exit 1
  fi
  echo "    App Sandbox: ON · network entitlements: NONE · data folder: ~/Library/Application Support/$NAME"
}

package() {
  local image="$OUT/$1" format="$2" stage="$OUT/dmg"
  sign "$1"
  rm -rf "$stage"
  mkdir -p "$stage"
  cp -R "$APP" "$stage/"
  ln -s /Applications "$stage/Applications"
  cp README.md "$stage/Read Me.md"
  cp "Resources/Open VoiceType the first time.txt" "$stage/"
  hdiutil create -volname "VoiceType" -srcfolder "$stage" -ov -format "$format" "$image" >/dev/null
  rm -rf "$stage"
  echo "==> done: $image ($(stat -f %z "$image") bytes)"
}

rm -rf "$ICONSET" "$OUT/icon1024.png"
bundle_whisper() {
  scripts/fetch-whisper-model.sh
  mkdir -p "$APP/Contents/Resources/models/whisper"
  cp vendor/whisper/ggml-large-v3-turbo-q5_0.bin "$APP/Contents/Resources/models/whisper/"
}
if [[ ${FIRSTRUN_TEST:-0} == 1 ]]; then
  bundle_whisper
  sign "$NAME.app"
  echo "==> done: $APP"
  exit 0
fi
# LZMA for the small app. LZFSE opens much faster for the already quantised Whisper weights.
time package VoiceType-lite.dmg ULMO
if [[ ${1:-} != --lite-only ]]; then
  bundle_whisper
  time package VoiceType.dmg ULFO
fi
