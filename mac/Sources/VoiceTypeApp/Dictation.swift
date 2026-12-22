import AppKit
import AVFoundation
import Foundation
import VoiceTypeCore

/// One dictation: record -> speech-to-text -> clean-up -> result. Main-thread API.
///
/// Recording starts provisionally on the first trigger key-down (so no word is clipped); the gesture
/// later says finish or cancel. Finished sentences are transcribed and cleaned up in the background
/// while you keep talking (held key or hands-free), so a long dictation is ready almost as soon as you stop.
final class Dictation {
    enum State { case idle, listening, transcribing, polishing }

    struct Target {
        /// The first-run card's box: practice, so never pasted into another app or saved to History.
        let onCard: Bool
        let appName: String?
        let bundleID: String?
        let category: AppCategory
        let style: StyleChoice
        let startsSentence: Bool
        let endsSentence: Bool
    }

    var onState: ((State) -> Void)?
    var onLevel: ((Float) -> Void)?
    var onResult: ((CleanupResult, Target) -> Void)?
    var onMessage: ((String) -> Void)?
    /// The recording stopped by itself (time limit, mic error); the gesture must reset.
    var onEndedByItself: (() -> Void)?
    /// A new dictation was asked for while the last one is still being transcribed or typed.
    var onBusy: (() -> Void)?
    /// A short notice that isn't an error to fix: the call mic was not muted, or may still be.
    var onNotice: ((String) -> Void)?

    private(set) var state: State = .idle {
        didSet {
            speech.dictating.store(state == .listening || state == .transcribing, ordering: .relaxed)
            onState?(state)
        }
    }
    private(set) var handsFree = false
    private(set) var startedAt: Date?

    private let models: ModelStore
    private let speech: SpeechHost
    private let pipeline: CleanupPipeline
    private let polisher: AppleIntelligencePolisher
    private let history: HistoryStore
    private var recorder: Recorder?
    private var target: Target?
    private var spec = AppSettings.engineSpec
    private var generation = 0

    // Background work on a long dictation: finished parts are decoded, then cleaned up (polished)
    // sentence by sentence, while you keep talking.
    private var split = DictationParts()
    private var parts: [Task<CleanupResult, Never>] = []
    private var warmTimer: Timer?
    /// Speakers and the call mic, silenced while you dictate when asked (Settings › Dictation).
    private let mute = DictationMute()
    private var muted = false

    static let holdLimitMillis = 5 * 60_000
    static let handsFreeLimitMillis = 15 * 60_000

    init(models: ModelStore, speech: SpeechHost, polisher: AppleIntelligencePolisher, history: HistoryStore) {
        self.models = models
        self.speech = speech
        self.polisher = polisher
        self.pipeline = CleanupPipeline(polisher: polisher, timeout: .seconds(3))
        self.history = history
        mute.onProblem = { [weak self] in self?.onNotice?($0) }
    }

    var isRecording: Bool { recorder != nil }
    var isRecordingOnCard: Bool { isRecording && target?.onCard == true }
    /// Recording for the card, or still turning that recording into words.
    var isBusyOnCard: Bool { state != .idle && target?.onCard == true }

    /// Silence after speech that ends a hands-free dictation on the card, so its button needs no
    /// second click. The detector itself waits 0.5 s before it calls a pause: about 1.5 s in all.
    static let cardPauseMillis = 1000

    /// Decode chunks for the current engine (the sherpa-onnx Whisper token workaround is skipped for whisper.cpp).
    private func plan(_ samples: [Float], _ segments: [Segment]?) -> [[Float]] {
        let whisper = spec.kind == .hindiEnglish
        let cpp = Recognizers.whisperCppModel(spec, roots: models.roots) != nil
        return DecodePlan.chunks(samples: samples, segments: segments, whisper: whisper, language: spec.language, tokenBudget: !cpp)
    }

    /// The Dictionary's spellings, then names on screen, given to whisper.cpp so it hears those names correctly.
    private var vocabularyPrompt: String? { WhisperPrompt.build(AppSettings.dictionary.entries.map(\.to), extra: screenNames) }
    /// Names read from the window you're dictating into, for this dictation only.
    private var screenNames: [String] = []

    func warmUp() {
        speech.warmUp(AppSettings.engineSpec(models))
        if UserDefaults.standard.bool(forKey: Key.polish) { polisher.warmUp() }
    }

    /// Starts recording (provisionally). Returns false and reports why if it can't.
    @discardableResult
    func begin(onCard: Bool) -> Bool {
        guard state == .idle, recorder == nil else {
            if recorder == nil { onBusy?() }
            return false
        }
        spec = AppSettings.engineSpec(models)
        let slot: ModelSlot = spec.kind == .fastEnglish ? .moonshine : .whisper
        guard models.isReady(slot) else { onMessage?("Speech model not imported"); return false }

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            onMessage?("Allow the microphone, then try again")
            return false
        default:
            onMessage?("Microphone is blocked for VoiceType")
            return false
        }

        let front = NSWorkspace.shared.frontmostApplication
        let rec = Recorder(vadModel: models.vadFile)
        rec.stopsAt(Self.holdLimitMillis)
        rec.onLevel = { [weak self] in self?.onLevel?($0) }
        let gen = generation + 1
        generation = gen
        rec.onAutoStop = { [weak self] in
            guard let self, self.generation == gen else { return }
            self.onEndedByItself?()
            self.finish()
        }
        rec.onSegment = { [weak self] seg in
            guard let self, self.generation == gen else { return }
            self.segmentFinished(seg)
        }
        do {
            try rec.start()
        } catch {
            onMessage?("Microphone error: \(error.localizedDescription)")
            return false
        }
        warmUp()
        Self.cue(Self.startSound) // after the mic is live, so the sound means "speak now"
        recorder = rec
        handsFree = false
        muted = false
        split = DictationParts()
        parts = []
        startedAt = Date()
        state = .listening
        // Only now that the mic is live: the field around the cursor, read through Accessibility, can
        // take a moment when the app in front is busy.
        let category = AppStyleMap.category(bundleID: front?.bundleIdentifier)
        let ctx = Inserter.focusedContext()
        target = Target(onCard: onCard, appName: front?.localizedName, bundleID: front?.bundleIdentifier, category: category,
                        style: AppSettings.styleChoice(category),
                        startsSentence: TextJoin.startsSentence(ctx.before), endsSentence: TextJoin.endsSentence(ctx.after))
        readScreenNames(pid: front?.processIdentifier, field: ctx, gen: gen)
        let cleanup = AppSettings.cleanup(startsSentence: true, endsSentence: true, polishAvailable: polisher.isReady, style: target?.style.polishStyle)
        if cleanup.polishEnabled {
            let polisher = self.polisher, instructions = PolishPrompt.instructions(style: cleanup.polishStyle, script: cleanup.script)
            polisher.keepWarm(instructions: instructions)
            warmTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in polisher.keepWarm(instructions: instructions) }
        }
        return true
    }

    private static let startSound = NSSound(named: "Purr")
    private static let stopSound = NSSound(named: "Pop")

    /// Short system sounds for "listening" and "done"; off in Settings › Dictation.
    private static func cue(_ sound: NSSound?) {
        guard UserDefaults.standard.bool(forKey: Key.sounds), let sound else { return }
        sound.stop() // a quick second dictation restarts the sound instead of being silent
        sound.volume = 0.5
        sound.play()
    }

    func enterHandsFree() {
        guard let rec = recorder else { return }
        handsFree = true
        rec.stopsAt(Self.handsFreeLimitMillis, afterSilence: target?.onCard == true ? Self.cardPauseMillis : nil)
        kept()
    }

    /// The recording is a real dictation (a hold or hands-free), not a quick tap: mute the speakers
    /// and the call mic if asked. Not on key-down, so a tap or a double-tap's first tap changes nothing.
    func kept() {
        guard recorder != nil, !muted else { return }
        let d = UserDefaults.standard
        let speakers = d.bool(forKey: Key.muteSpeakers), callMic = d.bool(forKey: Key.muteCallMic)
        guard speakers || callMic else { return }
        muted = true
        // Let the start sound finish first.
        let played = startedAt.map { Date().timeIntervalSince($0) } ?? 0
        let sound = d.bool(forKey: Key.sounds) ? (Self.startSound?.duration ?? 0) : 0
        mute.begin(speakers: speakers, callMic: callMic, speakersAfter: max(0, sound - played))
    }

    /// Speakers back on (before the stop sound), call mic back on.
    private func unmute() {
        guard muted else { return }
        muted = false
        mute.end()
    }

    /// At quit: everything back on before the app exits, also a call unmute still queued from the
    /// last dictation.
    func unmuteAndWait() {
        muted = false
        mute.end(wait: true)
    }

    /// Throws the recording away (single tap, fn+key shortcut, esc, ✕).
    func cancel() {
        generation += 1
        recorder?.cancel()
        recorder = nil
        warmTimer?.invalidate()
        unmute()
        handsFree = false
        parts.forEach { $0.cancel() }
        split = DictationParts()
        parts = []
        state = .idle
    }

    /// Stops and types what was said.
    func finish() {
        guard state == .listening, let rec = recorder else { return }
        recorder = nil
        warmTimer?.invalidate()
        state = .transcribing
        let gen = generation
        let captured = rec.stop()
        unmute()
        Self.cue(Self.stopSound) // after stopping, so the sound isn't recorded
        let spec = self.spec

        // Only the part not already transcribed in the background is left.
        let start = min(split.decodedUpTo, captured.samples.count)
        let rest = Array(captured.samples[start...])
        let restSegments = captured.segments.map { DictationParts.relative($0, to: start..<captured.samples.count) }
        if !captured.speechDetected && split.decodedUpTo == 0 {
            done(gen) { self.onMessage?("Didn't catch that") }
            return
        }
        if UserDefaults.standard.bool(forKey: Key.keepRecordings) { saveRecording(captured.samples) }

        let chunks = (restSegments?.isEmpty ?? false) ? [] :
            plan(rest, restSegments)
        let speechMs = captured.speechMillis
        let audioMs = captured.durationMillis
        let collect: (String) -> Void = { [weak self] tail in
            guard let self, gen == self.generation else { return }
            // After earlier parts, a short tail ("thank you") is part of a long dictation: judge it on the whole.
            let rest = self.split.finish(HallucinationFilter.clean(tail, speechMillis: speechMs))
            let tasks = self.parts + (rest.isEmpty ? [] : [self.cleanUpPart(rest, first: self.parts.isEmpty, last: true)])
            self.parts = []
            self.deliver(tasks, audioMillis: audioMs, gen: gen)
        }
        if chunks.isEmpty {
            // Wait for in-flight background chunks: an empty job on the same serial queue runs after them.
            speech.transcribe(spec, chunks: [], audioMillis: 0) { _ in DispatchQueue.main.async { collect("") } }
            return
        }
        speech.transcribe(spec, chunks: chunks, audioMillis: rest.count * 1000 / sampleRate, prompt: vocabularyPrompt) { [weak self] result in
            DispatchQueue.main.async {
                switch result {
                case .success(let text): collect(text)
                case .failure(let e): self?.done(gen) { self?.onMessage?(e.localizedDescription) }
                }
            }
        }
    }

    /// Reads names on screen while you speak (ready long before the first transcription): the window
    /// title, the text around the cursor, the window's visible text.
    private func readScreenNames(pid: pid_t?, field: (before: String?, after: String?), gen: Int) {
        screenNames = []
        guard UserDefaults.standard.bool(forKey: Key.screenNames), Inserter.isTrusted, let pid else { return }
        let near = String((field.before ?? "").suffix(3000)) + " " + String((field.after ?? "").prefix(1000))
        // VoiceType's own windows (Scratchpad): just the note around the cursor.
        let own = pid == ProcessInfo.processInfo.processIdentifier
        DispatchQueue.global(qos: .userInitiated).async {
            let t0 = ProcessInfo.processInfo.systemUptime
            let w = own ? (title: nil, texts: []) : ScreenContext.windowTexts(pid: pid)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == gen else { return }
                // On the main thread: the spell checker isn't safe elsewhere.
                self.screenNames = ScreenNames.extract([w.title ?? "", near, w.texts.joined(separator: "\n")], isWord: Self.isWord)
                let ms = Int((ProcessInfo.processInfo.systemUptime - t0) * 1000)
                Diagnostics.log("screen names: \(self.screenNames.count) from \(w.texts.count) texts in \(ms) ms")
            }
        }
    }

    /// The spell checker's answers, kept across dictations (main thread).
    private static var wordCache: [String: Bool] = [:]
    private static func isWord(_ w: String) -> Bool {
        if let known = wordCache[w] { return known }
        if wordCache.count > 20_000 { wordCache.removeAll() }
        let answer = CorrectionWatch.isSpelledRight(w) // up to 150 a window: the plain, fast check
        wordCache[w] = answer
        return answer
    }

    /// Transcribes and cleans up completed sentences while the user keeps talking. Measured on 40 real
    /// dictations (3-83 s, played back in real time): see the PR.
    private func segmentFinished(_ seg: Segment) {
        guard let rec = recorder, let part = split.segmentFinished(seg) else { return }
        let samples = rec.snapshot(part.range)
        let chunks = plan(samples, part.segments)
        guard !chunks.isEmpty else { return }
        let gen = generation
        let speechMs = part.segments.reduce(0) { $0 + $1.length } * 1000 / sampleRate
        // Decodes finish in order (one serial queue, then the main queue), so the text joins in order.
        speech.transcribe(spec, chunks: chunks, audioMillis: samples.count * 1000 / sampleRate, prompt: vocabularyPrompt) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                let raw = (try? result.get()).map { HallucinationFilter.clean($0, speechMillis: speechMs) } ?? ""
                if let sentences = self.split.decoded(raw) {
                    self.parts.append(self.cleanUpPart(sentences, first: self.parts.isEmpty, last: false))
                }
            }
        }
    }

    /// Clean-up (and polish) of one part, started as soon as its text is known. A part that isn't the
    /// first starts a sentence; one that isn't the last ends one.
    private func cleanUpPart(_ raw: String, first: Bool, last: Bool) -> Task<CleanupResult, Never> {
        guard !raw.isEmpty, let target else { return Task { CleanupResult.joined([], separator: "") } }
        let settings = AppSettings.cleanup(startsSentence: first ? target.startsSentence : true, endsSentence: last ? target.endsSentence : true,
                                           polishAvailable: polisher.isReady, style: target.style.polishStyle)
        let pipeline = self.pipeline
        // Spoken commands off: "new paragraph" stays as words, so no break either.
        let lineBreak = first || !settings.options.applySpokenCommands ? nil : DictationParts.leadingBreak(raw)
        return Task { await pipeline.process(raw, settings).after(lineBreak) }
    }

    /// Waits for every part's clean-up (only the last is usually left), then types them as one text.
    private func deliver(_ tasks: [Task<CleanupResult, Never>], audioMillis: Int, gen: Int) {
        guard gen == generation, let target else { return }
        if tasks.isEmpty { done(gen) { self.onMessage?("Didn't catch that") }; return }
        let polishOn = UserDefaults.standard.bool(forKey: Key.polish) && polisher.isReady && target.style.polishStyle != nil
        if polishOn { state = .polishing }
        let handsFree = self.handsFree
        let spec = self.spec
        let separator = target.style.polishStyle == .notes ? "\n" : " "
        Task {
            var results: [CleanupResult] = []
            for t in tasks { results.append(await t.value) }
            let result = CleanupResult.joined(results, separator: separator)
            let raw = result.raw
            await MainActor.run {
                guard gen == self.generation else { return }
                if result.text.isEmpty { self.done(gen) { self.onMessage?("Didn't catch that") }; return }
                PerfLog.shared.annotateLatest(polishMillis: polishOn ? result.polishMillis : -1, note: result.fallbackReason)
                if UserDefaults.standard.bool(forKey: Key.history), !target.onCard {
                    self.history.add(.init(date: Date(), text: result.text, raw: raw, engine: spec.kind.rawValue, polished: result.polished,
                                           app: target.appName, style: result.polished ? target.style.title : nil,
                                           audioMillis: audioMillis, handsFree: handsFree))
                }
                self.done(gen) { self.onResult?(result, target) }
            }
        }
    }

    private func done(_ gen: Int, _ then: () -> Void) {
        guard gen == generation else { return }
        handsFree = false
        state = .idle
        then()
    }

    private func saveRecording(_ samples: [Float]) {
        // Debug recordings stay private, in the app's container (not next to the shared models).
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VoiceType/recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("rec-\(Int(Date().timeIntervalSince1970)).wav")
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 1, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let file = try? AVAudioFile(forWriting: url, settings: format.settings) else { return }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        try? file.write(from: buf)
    }
}
