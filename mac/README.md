# VoiceType for Mac: private, offline dictation

A menu-bar app that types what you say into any app. It runs entirely on your Mac: speech
recognition (Whisper large-v3-turbo via whisper.cpp on the GPU by default; Moonshine via sherpa-onnx
optional), the clean-up rules (the same rules and tests as
the Android app), and optional AI polish with Apple's **on-device** model. The app is
**sandboxed with no network entitlement**, so macOS itself blocks it from connecting anywhere.

## Install

Needs an Apple-silicon Mac (M1 or newer) on macOS 15+.

| Download | Size | Speech model |
|---|---|---|
| [VoiceType.dmg](https://github.com/CurlyRishabh/VoiceType/releases/latest/download/VoiceType.dmg) (default) | ~561 MB | Full offline app with Whisper built in. |
| [VoiceType-lite.dmg](https://github.com/CurlyRishabh/VoiceType/releases/latest/download/VoiceType-lite.dmg) | ~23 MB | App only. Reuse an installed model or import one. |
| `brew install --cask curlyrishabh/tap/voicetype` | Lite + 574 MB once | Homebrew installs Whisper separately. |

1. Open the disk image and drag VoiceType to **Applications**.
   No admin rights on this Mac? Drag it to `~/Applications`, the Applications folder in your home folder (make it if it is not there).
2. Open the installed copy, not the disk image. macOS cannot verify the developer, which is expected: click **Done**,
   open **System Settings → Privacy & Security**, click **Open Anyway** in the Security section, and confirm with your
   password or Touch ID. macOS asks this once.
3. A small card opens and macOS asks for the microphone. Click **Allow**.
4. **Hold fn and speak.** Release, and your words appear on the card. Or click **Start dictation**; it stops when you pause.

That is the whole setup. The same steps are in the disk image, in *Open VoiceType the first time.txt*.
Menu bar → **Try dictation…** opens the card again at any time.

The card has two small menus: the language (English, हिंदी, English + Hindi; for Hindi, Latin or Devanagari) and
the dictation key (fn, Right ⌥, ⌥ Space). After your first words it offers two optional upgrades:

* **Use fn in every app.** Outside VoiceType, macOS lets an app see fn and Right ⌥ only with Input Monitoring, and
  asks you to quit and reopen VoiceType once. Until then, use menu bar → **Start hands-free**, or pick **⌥ Space**,
  which needs no permission. VoiceType registers ⌥ Space only when you pick it.
* **Paste automatically.** Without it VoiceType copies the text and you press **⌘V**, which is a complete way to
  work. From macOS 27.3 the switch is under Privacy & Security → System & App Protection Override; the card lists
  the steps before it sends you there.

Lite image with no model installed: the card shows **Download · 574 MB** (your browser downloads it, because
VoiceType has no network access). Drop the downloaded `ggml-large-v3-turbo-q5_0.bin` on the card, or choose it.

The installed full app seeds `~/Library/Application Support/VoiceType/Models` on first launch when the Whisper folder has no model.
On the same APFS volume, the copy can share disk blocks. Later Lite updates reuse it.
To switch to Homebrew, move the full app out of Applications first. Run
`brew install --cask --adopt curlyrishabh/tap/voicetype` to adopt an identical model. Back up custom models before switching.
In Settings → Speech model, use **Change…** to import a different model or **Use built-in model** to remove the override.

> Updated or rebuilt the app? macOS ties permissions to the exact build for ad-hoc-signed apps, and may
> forget them. The card then opens once and says which one. Remove VoiceType from Privacy & Security → Accessibility (from macOS 27.3:
> System & App Protection Override) and add it again. Until then the text is copied and you press ⌘V.

## Use

| Do this | What happens |
|---|---|
| **Hold fn** and talk | Records while you hold, through pauses. Release and the text is typed. |
| **Double-tap fn** | Hands-free: keeps listening until you **tap fn** again (or click ■ on the flow bar). A double-tap can be as slow as your double-click speed (System Settings → Mouse/Trackpad). |
| **⇧⌥ Space** | Also hands-free: press once to start, again to finish. Needs no permission. Pressed while holding fn, it keeps the recording going after you let go. Off by default. Enable it in Settings → Dictation. |
| **esc** (or ✕) | Cancels; nothing is typed. |
| **fn + another key** | Works as normal (fn+arrows, F-keys); dictation ignores it. |
| **⌃⌥R** | Starts or stops a [meeting recording](#meeting-transcription). Off by default (other apps use ⌃⌥R, e.g. Run… in JetBrains IDEs): turn it on in Settings → Meetings. |

* The **flow bar** at the bottom of the screen appears only while you dictate: level bars while you
  talk, a timer with ✕ and ■ in hands-free mode, "Typing…", or a one-line notice with a **Fix**
  button. (Want a small sliver there when idle too? Settings → Advanced → *Show the flow bar when idle*.)
* The **VoiceType window** (menu bar → *Open VoiceType…*) has a sidebar: **Home** (status and your
  week), **Meetings** (see [Meeting transcription](#meeting-transcription)), **Dictionary**,
  **Scratchpad** (quick notes you can dictate into; menu bar → *New Scratchpad note*), **History**
  (search and re-copy what you said), and under *Writing*, **Snippets** and **Styles**. **⌘1** to
  **⌘7** open them too. The **☰** button or **⌃⌘S** hides the sidebar, and VoiceType remembers that.
  The gear, or **⌘,**, opens **Settings**.
* **Snippets**: say a short cue ("my calendar link") and the saved text is typed instead, exactly
  as saved. `{date}`, `{time}` and `{day}` are filled in; "insert date" and "insert time" come ready.
* Long hands-free dictations are transcribed sentence by sentence while you talk, so the text is
  ready almost as soon as you stop (limit: 15 minutes; holding: 5 minutes).
* **Styles** pick the AI-polish tone from the app you're typing in: Messages/Slack/WhatsApp →
  Casual, Mail/Outlook → Formal, Notes/Obsidian/Notion → bullet Notes, everything else → instant
  rules only. Change any of them in VoiceType → Styles.
* The **menu bar** icon has the last dictation (**Paste again** / Copy), the language switch,
  "Start hands-free", and "Pause fn for 1 hour".
* **Quiet while you dictate** (Settings → Dictation, both off by default):
  * *Mute speakers while dictating*: music, videos and calls go silent while VoiceType listens and
    come back when you stop. Only devices VoiceType muted are unmuted; one you muted stays muted.
  * *Mute my mic in calls while dictating*: in a Teams, Slack, Zoom or FaceTime call, VoiceType
    presses the app's own mute button (through Accessibility) and presses it again when you stop,
    so the call doesn't hear what you dictate. Already muted, or unmuted yourself meanwhile: left
    as it is. When it can't tell the call's button from a video's *Mute*, it says so and asks you
    to check. Slack doesn't redraw a huddle window you can't see, so VoiceType then uses Slack's
    small floating huddle panel; with neither in view your mic is left on, and it tells you.
    Calls in a browser are not muted. A quick tap of the key changes nothing: both start
    once the recording is kept (a hold or hands-free).
* No fn key (most external keyboards)? Settings → Dictation key → **Right ⌥**, or **⌥ Space**
  (⌥ Space needs no Input Monitoring permission).

**One-time setup for fn:** System Settings → Keyboard → "Press 🌐 key to" → **Do Nothing**
(otherwise macOS also opens the emoji picker on every press), and allow VoiceType under
Privacy & Security → **Input Monitoring**. It uses a listen-only key tap: it can't block or change
keys and only reacts to fn and esc.

Same clean-up as on the phone: filler removal, self-corrections ("at 5 no wait 6"), spoken
commands ("new line", "comma", "question mark"…), personal dictionary, Hindi / Hinglish with Latin
or Devanagari output, local-only history.

## Meeting transcription

VoiceType can also record a meeting (Zoom, Meet, Teams, Slack huddles: any app) and transcribe it
on the Mac, with no bot joining the call and nothing uploaded. It is a transcript only: paste it
into Claude or Codex for a summary (**Copy for AI** adds the instructions).

**Start / stop:** the menu bar (*Start meeting recording*), the **Meetings** page's *Start
recording*, the call card, or **⌃⌥R** from any app once it is on in Settings → Meetings. While it records, the flow bar shows a pulsing red dot, the
time, a two-tone level meter (white = you, teal = the others) and a ■ button; hover it for the
title and word count. Dictation keeps working during a meeting; the bar returns to the meeting
afterwards.

**How it works**

* **Two channels.** Your microphone is **Me**; the sound of every other app (a Core
  Audio process tap on all output except VoiceType's own) is **Others**.
* **The others told apart.** After *Stop*, two small bundled models tell the voices in the Others
  channel apart (Speaker 1, Speaker 2…; rename one and, with *Remember voices* on, its voice is known in the next meeting). Those models split
  a person into many on a real call, so voices whose prints are alike are joined, two that were both
  heard for long only when they are very alike: six recorded 4-person meetings (AMI corpus, 14 to 25
  minutes) went from 28–70 voices to 4, and the speech under the right voice from 34–65 % to 89–98 %.
* **Names from the call window.** In Teams and Slack VoiceType reads who the window marks as
  speaking, also when the call is on another Space, and names the voices by it. In Teams it also
  reads who is on the call and who is muted: a voice heard while everyone but one was muted gets
  that name as a guess ("Priya?"), renaming a speaker offers the people on the call, and Whisper is
  given their names, so it spells them right. Only names and times are kept, in the meeting's folder;
  the list of people is at the top of the transcript, and so in *Copy for AI*.
* **Stops with the call.** A recording started for a call in an app stops about 6 seconds after the
  app lets go of both the microphone and the sound (12 for Slack). An app that only closes the mic may
  have muted you (Slack does): then it goes on until the others have been quiet for a while too, or
  the next call starts in another app. A call in a browser asks.
* **Written to disk as it records.** Each channel goes to `mic.wav` / `system.wav` (16 kHz, 16-bit)
  in the meeting's folder, aligned on one clock, so a crash, quit or sleep loses nothing. Quitting
  mid-meeting stops and saves it and waits up to 15 s for the transcript; whatever is left after a
  quit or crash is transcribed at the next launch.
* **Devices come and go.** When the default mic or output changes (AirPods connect, a headset is
  unplugged) or a device changes its sample rate, the channel switches over; the new device is
  opened before the old one is let go (it keeps recording until the new one delivers), and a
  failed switch is retried. A channel that delivers no audio at all for 5 s gets one notice ("No
  audio from the microphone: reconnecting…") and another only when audio really arrives again.
* **Transcribed while you talk.** Each channel has its own voice detector; finished stretches of
  speech (up to 25 s) are decoded in the background, one at a time, so a dictation never waits for
  more than one of them. After *Stop* only the last few seconds are left ("Wrapping up…"):
  measured on an M5 Pro, a 10.8-minute two-channel test meeting decoded at **RTF 0.024**
  (English) / **0.045** ("Both": the language is picked per chunk), and fed at 10× real time the
  transcript was ready **0.4 s** after Stop. Roughly 1.5–3 minutes of GPU time per meeting hour,
  spread over the meeting.
* **Same model and settings as dictation:** Whisper large-v3-turbo on the GPU, your language
  setting (English / हिंदी / Both; Hindi in Latin or Devanagari as you chose), and your Dictionary
  as the vocabulary hint and spellings. *Translate to English* doesn't apply to meetings. The
  model stays loaded while a meeting records.
* **Meeting-safe clean-up.** None of dictation's rewriting: "comma" or "new line" stay words, "no
  wait" isn't a correction, nothing is removed as a filler. Only capitals, Hindi script and the
  Dictionary. Whisper's near-silence inventions ("Thank you.") are dropped per chunk, as is a chunk
  that only repeats the one before (hold music, noise), and near-silent chunks aren't decoded.
* **Echo without headphones.** The mic also hears the others through the speakers. What the
  speakers played is known (`system.wav`), so it is taken out of the mic before transcribing, as call
  apps do: an adaptive filter learns the way from the speakers to the mic and subtracts it. What is
  left while the others talk is muted, unless it is louder than that echo usually is and doesn't move
  from pitch to pitch as the others do: that is you. Speakers that distort leave loud scraps of the
  others too, and those follow the others' voices; yours doesn't. On a 19-minute Teams call on laptop speakers, words of the
  others under Me went from 91 to 8, and 104 of 180 words said over someone louder were kept, not 2.
  What you say much more quietly than the speakers is lost. `mic.wav` stays as recorded. Whisper can
  still turn scraps of what is left into words ("Thank you.", or one sentence looping): a line of up to
  four words, or a loop, is dropped when the filter took nearly all of that stretch out and what is
  left is never loud and lies under the others. With headphones the echo the filter expects isn't in the
  mic: within about a second the mic is left as recorded and nothing is dropped this way, also when you
  put them on or take them off during the call.
  After that, a Me line is still dropped when at least 80 % of its words are runs of three or more
  words that the others said *during that line* (short lines: only an exact copy said at the same
  moment, so mirrored replies like "Good morning." – "Good morning." stay). Replies that merely share
  common words with a long turn ("I think we can do that") stay. Settings → Meetings → *Remove echo
  when not using headphones*; headphones avoid the problem entirely.

**Files.** One folder per meeting:
`~/Library/Application Support/VoiceType/Meetings/<YYYY-MM-DD HHmm> <title>/`

| File | What |
|---|---|
| `transcript.md` | Title, date, time, length, model, languages; a short instruction block for Claude/Codex (summary, decisions, action items with owners, open questions, cite timestamps); then `[hh:mm:ss] **Me:** …` / `**Others:** …` lines, consecutive lines of one speaker merged |
| `transcript.json` | Every segment: `start`, `end` (seconds), `channel`, `speaker`, `text`, `language` |
| `meeting.json` | Title, start/end, status, length, decode time, real-time factor, stop reason, system-audio state, word count, failed parts |
| `screen.json` | Who the call app showed talking and muted, and when (Teams, Slack) |
| `mic.wav`, `system.wav` | The audio, while recording. Deleted once the transcript is saved unless **Keep audio after transcription** is on (about 115 MB per channel per hour). Always kept when part of the meeting couldn't be transcribed |

**The Meetings page** lists them (title, date, length, words, Recording / Transcribing / Ready /
Partial (some parts couldn't be transcribed; audio kept) / Failed, search over titles and
transcripts). A meeting opens with an editable title, the
transcript with timestamps and speakers, find (with next/previous), **Copy transcript**, **Copy
for AI**, **Show in Finder** and **Delete**.

**Permissions.** The microphone, as for dictation, plus **System Audio Recording** for the other
side: macOS asks the first time you record a meeting (Privacy & Security → *Screen & System Audio
Recording* → "System Audio Recording Only"). There is no way for an app to check this permission:
when it is off, the other apps' sound is simply silent. VoiceType notices that after a few seconds
and shows **"Recording your mic only"** with a *Turn on* button (it can also mean nothing has played
yet). The first recording also reminds you to tell the others they are being recorded; in many
places and companies that is required.

**Guards.** A maximum length (30 min / 1 h / **2 h** / 3 h, Settings → Meetings), with a warning 5
minutes before and an automatic stop and save; stop and save when the Mac goes to sleep; a warning
when the disk has under an hour of recording left, and a stop when it is nearly full; a
"Started by mistake?" *Discard* offer for a recording under 5 minutes with fewer than 20 words; a
stop when the disk refuses to save audio. While a meeting records, the flow bar and VoiceType's
windows ask macOS to be left out of screen shares and recordings (on by default; check it with
your meeting app, as not every capture method honours it).

**Privacy.** Same as dictation: no network entitlement, so macOS blocks VoiceType from connecting
anywhere; audio and transcripts stay in the folder above. The meetings folder is inside the one
home-folder path VoiceType could already write.

**Limits.** No pause/resume: a stopped meeting is finished. The others are told apart after Stop
(about 20 s for a 20-minute call on an M5 Pro); two people who sound alike can share a number.
Meetings need the
Whisper model (with only Moonshine imported, English meetings work with chunk-level times).

Test the pipeline without a real call (two macOS voices, a Hindi line, echo in the mic channel):
```bash
scripts/test-meeting.sh        # pass/fail checks + timing; MODELS=/path to use another models folder
DYLD_LIBRARY_PATH=vendor/sherpa-onnx/lib VOICETYPE_VAD=vendor/silero_vad.onnx \
  "$(swift build -c release --arch arm64 --show-bin-path)/VoiceType" --meeting mic.wav system.wav ../models auto
```
How it is put together: [`MEETING_DESIGN.md`](MEETING_DESIGN.md). What still needs a real Mac
with permissions: [`MEETING_TEST_PLAN.md`](MEETING_TEST_PLAN.md).

## Models

The same files as the phone (`voiceapk/models`):

| Folder | Files | Notes |
|---|---|---|
| `vad/` | `silero_vad.onnx` | required (auto-stop) |
| `moonshine/` | `preprocess.onnx`, `encode.int8.onnx`, `uncached_decode.int8.onnx`, `cached_decode.int8.onnx`, `tokens.txt` | Fast English (RTF ≈ 0.01 on Apple silicon) |
| `whisper/` | `small-encoder.int8.onnx`, `small-decoder.int8.onnx`, `small-tokens.txt` | Hindi + English |

**Default: whisper.cpp on the GPU.** The full app includes Whisper. **Download** opens your browser for
**`ggml-large-v3-turbo-q5_0.bin`** (574 MB) from this project's
[`models-v1` release](https://github.com/CurlyRishabh/VoiceType/releases/tag/models-v1), the file
Homebrew's `voicetype-model` cask installs too
(SHA-256 `394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2`, checked on import).
Any other whisper.cpp `ggml-*.bin` can be imported the same way; the newest import replaces the old
one. A valid installed binary takes priority over the bundled binary, then VoiceType tries ONNX. Older setups keep working: the sherpa-onnx Whisper ONNX files and Moonshine can still be
imported as a folder (with `vad/`, `moonshine/`, `whisper/` inside), and if only Moonshine is
present, English falls back to it.

Measured on an M5 Pro (synthetic speech, after the first load):

| Engine | Hindi sentence (5.7 s) | English sentence (7.3 s) |
|---|---|---|
| sherpa-onnx Whisper small (CPU) | 2.1 s, many wrong words | 0.6 s |
| **whisper.cpp large-v3-turbo q5_0 (GPU)** | **0.3 s, nearly exact** | **0.2 s** |
| Moonshine Base (CPU, Fast English) | n/a | 0.08 s |

The first dictation after launch takes ~3 s longer while Metal compiles its kernels.

**Your Dictionary helps recognition too.** With whisper.cpp, the spellings on the right-hand side of
your Dictionary (e.g. `Cassie QC agent`, `ChargeBee`) are given to Whisper as a vocabulary prompt,
so it hears them correctly instead of "CASI QC agent" or "charge B". This applies to the Hindi +
English engine (choose it as the English engine in Settings to use it for English too). Moonshine
and the sherpa-onnx Whisper can't take a prompt; the Dictionary still fixes their output afterwards.

**It fills itself.** Fix a name after dictating it ("Rishab" → "Rishabh") and VoiceType adds the fix,
with Undo. The Dictionary page shows the newest entries first and marks the ones it added "Learned".
Replacing an ordinary word ("lean" → "liens") asks first, because it would change that word everywhere.

**So do the names on your screen.** When you start dictating, VoiceType reads the names in the
window you're dictating into: who you're messaging (the window title), people in the conversation,
names in the text around the cursor. They're added to that prompt, so "Kritant" is written as on
screen, not "Crittand". This is read on your Mac, for that dictation only, and never saved
(Settings → Dictation → *Spell names on screen right*). In a test with Indian-English voices, names
came out right 43 times in 54, against 14 without it.

**AI polish** uses Apple Intelligence's on-device model (macOS 26+, Apple silicon, Apple
Intelligence turned on in System Settings). There's nothing to download. The app uses only
`SystemLanguageModel.default` (on-device), never Apple's Private Cloud Compute, and the sandbox has no
network entitlement anyway. If the model isn't available, the instant rules are used.

## Prove it's private

```bash
codesign -d --entitlements - /Applications/VoiceType.app
```
You'll see `com.apple.security.app-sandbox = true`, `device.audio-input`,
`files.user-selected.read-only`, one `temporary-exception.files.home-relative-path.read-write` for
`/Library/Application Support/VoiceType/` (the models folder, nothing else in your home folder), one
`temporary-exception.mach-lookup.local-name` for `com.apple.axserver` (so Accessibility, which you
already allow for pasting, can also read the field you dictated into: sentence context and learning
your spelling fixes; it opens no network or file access), and
**no** `com.apple.security.network.client` or `network.server`.
A sandboxed app without those can't open network connections; the kernel refuses them. You can
also turn Wi-Fi off and dictate normally, or watch `nettop -p VoiceType` (it never shows a
connection). Settings and history live only in `~/Library/Containers/dev.offline.voicetype.mac/`,
models in `~/Library/Application Support/VoiceType/Models`; both are excluded from Time Machine.

## Build from source

Needs the Xcode Command Line Tools (`xcode-select --install`). Full Xcode isn't required.

```bash
cd mac
scripts/build-dmg.sh      # fetches sherpa-onnx + whisper.cpp (checksum-verified), runs unit tests, builds,
                          # signs ad-hoc with the sandbox entitlements, verifies them, makes both DMGs
scripts/build-dmg.sh --lite-only  # skip the Whisper weights and full image
open build/VoiceType.dmg
```

To test the first run without touching your installed VoiceType, build a separate test app. It has
its own bundle id (`dev.offline.voicetype.firstrun`), so its own permissions and settings, and its own
data folder (`~/Library/Application Support/VoiceType First Run`), so its own models, meetings and log:
```bash
FIRSTRUN_TEST=1 scripts/build-dmg.sh     # -> build/firstrun/VoiceType First Run.app (model inside, no DMG)
open --env VOICETYPE_FIRSTRUN_RESET=1 "build/firstrun/VoiceType First Run.app"
```
`VOICETYPE_FIRSTRUN_RESET=1` makes the test app delete its own settings and data at launch; no other
build obeys it. macOS permissions are reset with `tccutil reset All dev.offline.voicetype.firstrun`.
Quit your installed VoiceType first: two copies would both hear the dictation key.

Test the speech stack on real audio (any wav, m4a, mp3 or flac; uses the app's models folder,
or `MODELS=/path`):
```bash
scripts/test-audio.sh                    # built-in pass/fail checks on clips spoken by macOS voices
scripts/test-audio.sh clip.m4a other.wav # what each clip types in every language / translate mode
```
With "Keep recordings" on, the app saves every dictation to
`~/Library/Containers/dev.offline.voicetype.mac/Data/Library/Application Support/VoiceType/recordings`,
so a dictation that came out wrong can be replayed with `scripts/test-audio.sh` directly.

One clip, one mode (unsandboxed dev binary):
```bash
DYLD_LIBRARY_PATH=vendor/sherpa-onnx/lib "$(swift build -c release --arch arm64 --show-bin-path)/VoiceType" \
  --selftest ../models some.wav hi whisper            # add --translate and/or --devanagari
# test the vocabulary prompt (whisper.cpp only):
VOICETYPE_PROMPT="Cassie QC agent, ChargeBee" DYLD_LIBRARY_PATH=vendor/sherpa-onnx/lib ... --selftest ../models some.wav en whisper
```
The models folder must contain real folders (not symlinks).

## Benchmark on real audio

`scripts/bench-asr.sh` measures accuracy and speed of each engine on real recordings, using the same
voice detection, chunking and filtering as live dictation:

```bash
cd mac
scripts/bench-asr.sh                     # 100 clips each of LibriSpeech clean/other + FLEURS Hindi
scripts/bench-asr.sh --n 300 --sets hindi
scripts/bench-asr.sh --cv ~/Downloads/cv-corpus-21.0/hi --cv-lang hi --sets cv   # Common Voice
VOICETYPE_PROMPT="Cassie QC agent, ChargeBee" scripts/bench-asr.sh --sets clean  # with a vocabulary prompt
```

| Dataset | What it tests | Download |
|---|---|---|
| LibriSpeech test-clean | English, clear audiobook speech | automatic (347 MB, MD5-checked) |
| LibriSpeech test-other | English, harder speakers and recordings | automatic (329 MB, MD5-checked) |
| FLEURS hi_in test | Real Hindi speech | automatic (249 MB, SHA-256-checked, CC-BY-4.0) |
| Common Voice | Accents, everyday speech | manual: Mozilla now requires a free account at <https://datacollective.mozillafoundation.org>; extract a language and pass its folder with `--cv` |

It benchmarks every engine whose model it finds in `--models` (default `../models`):
whisper.cpp (`whisper-cpp/*.bin` or `whisper/*.bin`), Moonshine, and sherpa-onnx Whisper. The report
is `bench-data/results/summary.md`, with one TSV per dataset and engine listing every clip's reference
and hypothesis. **WER** = word error rate, **CER** = character error rate (fairer for Hindi), lower
is better. **RTF** = decode time / audio length. The text normaliser is deliberately simple
(lower-case, no punctuation, digits spelled out), so absolute WERs run a little above published
figures; compare engines with each other. Downloads and results live in `bench-data/` (git-ignored).

## Notes

* **Hindi fix (also applied to the Android app):** sherpa-onnx's Whisper decoder allows only 6
  output tokens per second of audio, which cut Hindi sentences off halfway. Hindi/auto chunks are
  now kept ≤ 8 s and padded with silence so the full sentence fits. whisper.cpp has no such cap, so
  with a `ggml-*.bin` model the chunks are plain ≤ 25 s and unpadded.
* **whisper.cpp** is the prebuilt `whisper.xcframework` from the official release (build b5454 =
  v1.9.5), pinned by SHA-256 in `scripts/fetch-whisper-cpp.sh`. Only its Apple-silicon slice is
  bundled. It runs inside the same sandbox with no network entitlement.
* The fn and Right ⌥ keys use Input Monitoring. The ⌥ Space shortcut uses Carbon `RegisterEventHotKey` (no Input Monitoring permission needed). ⌥ Space
  normally types a non-breaking space; pick another shortcut if you need that.
* Clipboard: the pasted text is marked *transient/concealed* so clipboard managers ignore it, and your
  previous clipboard is restored half a second later.
