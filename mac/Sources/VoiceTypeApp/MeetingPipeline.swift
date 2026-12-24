import CoreAudio
import Foundation
import VoiceTypeCore

/// Everything between captured audio and the transcript, for one meeting:
///
/// * per channel (Me = mic, Others = system audio), on its own queue: alignment to the meeting
///   clock, the WAV on disk, for the mic the others' voices taken out (EchoCanceller, into a second
///   WAV that only lives until the transcript is made), Silero VAD and live chunking;
/// * one shared queue of chunks, decoded ONE at a time through SpeechHost (a dictation waits for at
///   most one chunk), each read back from the WAV, filtered and cleaned;
/// * at the end, echo de-dup, merging and the files.
///
/// Used live (fed by the captures), headless (`--meeting`) and to recover a meeting the app didn't
/// finish (fed from the WAVs already on disk). Callbacks come on internal queues.
final class MeetingPipeline {
    struct Config {
        var folder: URL
        var spec: EngineSpec
        var prompt: String?
        var cleanup: MeetingCleanup
        var vadModel: URL
        /// sherpa-onnx Whisper's 6-tokens-per-second workaround (8 s padded chunks); not for whisper.cpp.
        var tokenBudget = false
        /// Take the others' voices, heard through the speakers, out of the mic before transcribing it.
        var cancelEcho = false
    }

    /// What the meeting produced, before echo de-dup.
    struct Outcome {
        var segments: [TranscriptSegment]
        var durationSeconds: Double
        var speechSeconds: [MeetingChannel: Double]
        var decodeMillis: Int
        var languages: [String]
        var engine: String
        var chunks: Int
        var failedChunks: Int
        /// Speech in the chunks that failed.
        var missingSeconds: Double
        var lastError: String?
        /// Live drafts decoded, and their model time (not in `decodeMillis`).
        var draftDecodes = 0
        var draftMillis = 0
    }

    var onLevel: ((MeetingChannel, Float) -> Void)?
    var onSilence: ((MeetingChannel, SilenceWatch.State) -> Void)?
    var onWords: ((Int) -> Void)?
    /// Segments just transcribed (live view), cleaned but before echo de-dup.
    var onSegments: (([TranscriptSegment]) -> Void)?
    /// Audio could not be written (disk full?): the meeting must stop. Once.
    var onWriteFailure: ((MeetingChannel, String) -> Void)?

    /// Live draft: what the speech not yet transcribed for good says so far, redone about once a
    /// second while someone talks, and replaced by the final text when its chunk is decoded.
    struct Draft: Equatable {
        let start: Double
        let end: Double
        let text: String
    }
    /// One channel's draft, `jobs` queue only. `shown`: where the shown draft starts (nil: none shown).
    /// `heard`: the end of the audio last decoded. `generation`: bumped by each final chunk, so a
    /// draft decoded before it is dropped. A long turn: the text up to `anchor` is kept as `prefix`,
    /// and only the audio after it is decoded again (at most `draftMaxSeconds`), so one draft never
    /// holds the model for long.
    private struct DraftState {
        var shown: Int?, shownAt: TimeInterval = 0, heard: Int?, generation = 0
        var anchor: Int?, prefix = "", lastText = ""
    }
    /// nil clears the channel's draft.
    var onDraft: ((MeetingChannel, Draft?) -> Void)?
    /// A dictation is being recorded: drafts wait (it needs the speech model next).
    var draftsPaused: () -> Bool = { false }
    private var draftTimer: DispatchSourceTimer?
    // `jobs` queue only.
    private var drafts: [MeetingChannel: DraftState] = [:]
    private var draftTurn = 0
    /// The language of each channel's last final chunk: drafts decode in it (no language pick each time).
    private var lastLanguage: [MeetingChannel: String] = [:]
    /// A slow draft decode spaces the next one out, so drafts use at most about half of the model's time.
    private var draftNotBefore: TimeInterval = 0
    private var draftDecodes = 0
    private var draftMillis = 0
    static let draftEvery = 0.8
    static let draftMaxSeconds = 8
    /// New speech a draft waits for. 104 s test call ("Both"), real time: 0.5 s gave 88 drafts in
    /// 17.5 s of model time, 1 s 73 in 15.3 s, 1.5 s 66 in 13.4 s (but the first green line 2 s in).
    static let draftNewAudio = sampleRate

    let config: Config
    private let speech: SpeechHost
    private let pipes: [MeetingChannel: Pipe]
    private let jobs = DispatchQueue(label: "meeting-chunks", qos: .utility)

    // `jobs` queue only.
    private var prompt: String?
    private var pending = Deque<Job>()
    private var readers: [MeetingChannel: WavReader] = [:]
    private var busy = false
    private var finishing = false
    private var whenDone: ((Outcome) -> Void)?
    private var segments: [TranscriptSegment] = []
    private var previous: [MeetingChannel: MeetingTextFilter.Previous] = [:]
    private var lastClean: [MeetingChannel: String] = [:]
    private var decodeMillis = 0
    private var languages: [String] = []
    private var engine = ""
    private var chunks = 0
    private var failed = 0
    private var missingSeconds = 0.0
    private var lastError: String?
    private var words = 0

    struct Job {
        let channel: MeetingChannel
        let plan: ChunkPlan
        let file: URL
        var attempt = 0

        var start: Double { Double(plan.range.lowerBound) / Double(sampleRate) }
        var end: Double { Double(plan.range.upperBound) / Double(sampleRate) }
    }

    /// `startHostTime`: the meeting clock for aligning live channels (nil = sequential, no alignment).
    /// `writeAudio`: false to read audio that is already on disk (recovery).
    init(config: Config, speech: SpeechHost, startHostTime: UInt64?, writeAudio: Bool = true) throws {
        self.config = config
        self.speech = speech
        prompt = config.prompt
        var pipes: [MeetingChannel: Pipe] = [:]
        for ch in MeetingChannel.allCases {
            let url = config.folder.appendingPathComponent(ch.fileName)
            guard let vad = SherpaVAD(model: config.vadModel) else { throw EngineError("Could not load the voice detector.") }
            pipes[ch] = Pipe(channel: ch, file: url, writer: writeAudio ? try WavWriter(url: url) : nil, vad: vad,
                             maxChunk: config.tokenBudget ? WhisperBudget.maxChunkSamples : AudioChunker.maxChunk,
                             startHostTime: startHostTime)
        }
        if config.cancelEcho {
            let others = config.folder.appendingPathComponent(MeetingChannel.others.fileName)
            if let recorded = WavReader(url: others) { // recovery of a meeting without system audio: nothing to take out
                try pipes[.me]?.clean(into: config.folder.appendingPathComponent(MeetingFiles.cleanMic),
                                      // Live: a short wait. Fed from files: as long as it takes. Already recorded: all there is.
                                      MicCleaner(patience: startHostTime != nil ? MicCleaner.patience : writeAudio ? nil : 0,
                                                 available: { recorded.sampleCount }, read: { recorded.read($0) }))
            }
        }
        self.pipes = pipes
        for pipe in pipes.values {
            pipe.onChunks = { [weak self] in self?.enqueue($0) }
            pipe.onLevel = { [weak self] in self?.onLevel?($0, $1) }
            pipe.onSilence = { [weak self] in self?.onSilence?($0, $1) }
            pipe.onWriteFailure = { [weak self] in self?.onWriteFailure?($0, $1) }
        }
    }

    // MARK: feeding

    /// Live or headless audio for one channel (16 kHz mono). `peak`: of the raw buffer, for the
    /// silence watch. `first`: the first buffer after a capture (re)started (aligned exactly).
    func append(_ channel: MeetingChannel, _ samples: [Float], peak: Float, hostTime: UInt64?, first: Bool = false) {
        pipes[channel]?.append(samples, peak: peak, hostTime: hostTime, first: first)
    }

    /// Recovery: runs the VAD over the WAVs already in the folder.
    func ingestRecordedAudio() {
        for pipe in pipes.values { pipe.ingestFile() }
    }

    /// From the next chunk on: the names on the call are known now.
    func setPrompt(_ new: String?) { jobs.async { self.prompt = new } }

    /// Samples recorded so far on the longer channel.
    var recordedSamples: Int { pipes.values.map(\.recorded).max() ?? 0 }

    /// Seals the channels (audio arriving later is ignored), flushes the VAD tails, decodes what is
    /// left, and calls back once (on an internal queue) with every segment.
    func finish(_ completion: @escaping (Outcome) -> Void) {
        // The others first: cleaning the last of the mic needs all of their audio.
        guard let me = pipes[.me], let others = pipes[.others] else { return }
        me.seal()
        others.finish { me.finish { self.jobs.async {
            // Speech is missing from what was transcribed: the meeting is not complete, so its recording stays.
            if let error = me.cleaningError { self.chunks += 1; self.failed += 1; self.lastError = error }
            self.draftTimer?.cancel()
            self.draftTimer = nil
            for ch in MeetingChannel.allCases where self.drafts[ch]?.shown != nil { self.clearDraft(ch) }
            self.finishing = true
            self.whenDone = completion
            self.checkDone()
        } } }
    }

    // MARK: decoding, one chunk at a time

    private func enqueue(_ new: [Job]) {
        jobs.async {
            self.pending.append(contentsOf: new)
            self.pump()
        }
    }

    private func reader(_ channel: MeetingChannel, _ file: URL) -> WavReader? {
        if let r = readers[channel] { return r }
        let r = WavReader(url: file)
        readers[channel] = r
        return r
    }

    // MARK: live drafts

    /// Live meetings and headless runs at real time (`--speed`); not recovery. Not for sherpa-onnx
    /// Whisper (8 s budget).
    func startDrafts() {
        guard !config.tokenBudget else { return }
        jobs.async {
            guard self.draftTimer == nil, !self.finishing else { return }
            let t = DispatchSource.makeTimerSource(queue: self.jobs)
            t.schedule(deadline: .now() + Self.draftEvery, repeating: Self.draftEvery, leeway: .milliseconds(100))
            t.setEventHandler { [weak self] in self?.draftTick() }
            t.resume()
            self.draftTimer = t
        }
    }

    /// Final chunks always go first; a draft is made only when nothing else waits for the model.
    private func draftTick() {
        guard !finishing else { return }
        if draftsPaused() {
            // View hidden or a dictation: a green line shown now would be stale when drafts resume.
            for (ch, d) in drafts where d.shown != nil { clearDraft(ch) }
            return
        }
        guard !busy, pending.isEmpty, ProcessInfo.processInfo.systemUptime >= draftNotBefore else { return }
        let channels = MeetingChannel.allCases
        for k in 0..<channels.count {
            let ch = channels[(draftTurn + k) % channels.count]
            guard let pipe = pipes[ch] else { continue }
            guard var r = pipe.draftRange() else {
                // Normally the final chunk clears it (finalArrived); this only catches a draft left
                // behind by speech too short to become a chunk.
                if let d = drafts[ch], d.shown != nil, ProcessInfo.processInfo.systemUptime - d.shownAt > 6 { clearDraft(ch) }
                continue
            }
            var d = drafts[ch, default: DraftState()]
            if let anchor = d.anchor {
                // A new chunk began, or the VAD trimmed the end back before the anchor: start afresh.
                if r.lowerBound > anchor || anchor >= r.upperBound { d.anchor = nil; d.prefix = "" }
                else { r = anchor..<r.upperBound }
            }
            if r.count > Self.draftMaxSeconds * sampleRate, let heard = d.heard, heard > r.lowerBound, heard < r.upperBound, !d.lastText.isEmpty {
                d.prefix = d.lastText
                d.anchor = heard
                r = heard..<r.upperBound
            }
            drafts[ch] = d
            // Something new to hear, and enough to say something.
            guard r.count >= sampleRate * 3 / 4, r.upperBound - (d.heard ?? 0) >= Self.draftNewAudio else { continue }
            draftTurn = (draftTurn + k + 1) % channels.count
            decodeDraft(ch, r, file: pipe.file)
            return
        }
    }

    private func decodeDraft(_ ch: MeetingChannel, _ r: Range<Int>, file: URL) {
        drafts[ch, default: DraftState()].heard = r.upperBound
        let samples = reader(ch, file)?.read(r) ?? []
        guard samples.count > sampleRate / 2, !AudioLevel.isNearSilent(samples) else { return }
        busy = true
        let d = drafts[ch, default: DraftState()]
        let generation = d.generation, prefix = d.prefix, shownFrom = d.shown ?? r.lowerBound
        let start = Double(r.lowerBound) / Double(sampleRate), end = Double(r.upperBound) / Double(sampleRate)
        let began = ProcessInfo.processInfo.systemUptime
        speech.transcribeTimed(config.spec, samples: samples, prompt: prompt, draft: true, language: lastLanguage[ch]) { [weak self] result in
            guard let self else { return }
            self.jobs.async {
                self.busy = false
                if case .success(let t) = result {
                    self.draftDecodes += 1
                    self.draftMillis += t.decodeMillis
                    let took = Double(t.decodeMillis) / 1000
                    self.draftNotBefore = 2 * took > Self.draftEvery ? began + 2 * took : 0
                }
                // Paused meanwhile (view hidden, a dictation): the tick already cleared the line; keep it so.
                if case .success(let t) = result, !self.finishing, !self.draftsPaused(), self.drafts[ch]?.generation ?? 0 == generation {
                    let (kept, _) = MeetingTextFilter.clean(t.segments, speechMillis: samples.count * 1000 / sampleRate,
                                                            previous: nil, start: start, end: end)
                    let raw = kept.map(\.text).joined(separator: " ")
                    let text = raw.isEmpty ? "" : self.config.cleanup.clean(raw, previous: self.lastClean[ch])
                    let full = prefix.isEmpty ? text : text.isEmpty ? prefix : prefix + " " + text
                    if full.isEmpty {
                        if self.drafts[ch]?.shown != nil { self.clearDraft(ch, keepHeard: true) }
                    } else {
                        let from = min(shownFrom, r.lowerBound)
                        self.drafts[ch, default: DraftState()].shown = from
                        self.drafts[ch]?.shownAt = ProcessInfo.processInfo.systemUptime
                        self.drafts[ch]?.lastText = full
                        self.onDraft?(ch, Draft(start: Double(from) / Double(sampleRate), end: end, text: full))
                    }
                }
                self.pump()
            }
        }
    }

    /// A final chunk of `ch` is in (or failed): a draft it covers goes, and later drafts start afresh.
    private func finalArrived(_ job: Job) {
        drafts[job.channel, default: DraftState()].generation += 1
        if let shown = drafts[job.channel]?.shown, shown < job.plan.range.upperBound { clearDraft(job.channel) }
    }

    /// Hides the draft and starts the next one afresh (the generation and, with `keepHeard`, how far it heard stay).
    private func clearDraft(_ ch: MeetingChannel, keepHeard: Bool = false) {
        let old = drafts[ch, default: DraftState()]
        drafts[ch] = DraftState(heard: keepHeard ? old.heard : nil, generation: old.generation)
        onDraft?(ch, nil)
    }

    private func pump() {
        guard !busy else { return }
        var next: (Job, [Float])?
        while next == nil, let job = pending.popFirst() {
            let samples = reader(job.channel, job.file)?.read(job.plan.range) ?? []
            // Near-silent where the VAD heard speech: only room for Whisper to invent text.
            if !samples.isEmpty, !AudioLevel.isNearSilent(samples, speech: job.plan.speechInChunk) {
                next = (job, samples)
            } else {
                previous[job.channel] = .init(text: "", end: job.end) // still separates the chunks around it
                finalArrived(job) // its draft goes too
            }
        }
        guard let (job, audio) = next else { checkDone(); return }
        var samples = audio
        if config.tokenBudget, WhisperBudget.needsPadding(whisper: config.spec.kind == .hindiEnglish, language: config.spec.language) {
            samples = WhisperBudget.pad(samples)
        }
        busy = true
        if job.attempt == 0 { chunks += 1 }
        speech.transcribeTimed(config.spec, samples: samples, prompt: prompt) { [weak self] result in
            guard let self else { return }
            self.jobs.async {
                self.busy = false
                switch result {
                case .success(let r): self.add(r, job); self.finalArrived(job)
                case .failure(let e): self.failedChunk(job, e); self.finalArrived(job)
                }
                self.pump()
            }
        }
    }

    /// One retry (a model reload after a memory-pressure release can fail once); then the chunk is
    /// counted as missing, and the meeting keeps its audio.
    private func failedChunk(_ job: Job, _ e: Error) {
        NSLog("VoiceType meeting: chunk at %.1fs (%@) failed, attempt %d: %@", job.start, job.channel.rawValue, job.attempt + 1, e.localizedDescription)
        if job.attempt == 0 {
            var again = job
            again.attempt = 1
            pending.pushFront(again)
            return
        }
        failed += 1
        missingSeconds += Double(job.plan.speechSamples) / Double(sampleRate)
        lastError = e.localizedDescription
        previous[job.channel] = .init(text: "", end: job.end)
    }

    private func add(_ r: SpeechHost.TimedChunk, _ job: Job) {
        decodeMillis += r.decodeMillis
        engine = r.engine
        let length = job.end - job.start
        let (kept, next) = MeetingTextFilter.clean(r.segments, speechMillis: job.plan.speechSamples * 1000 / sampleRate,
                                                   previous: previous[job.channel], start: job.start, end: job.end)
        previous[job.channel] = next
        guard !kept.isEmpty, !isLeak(kept, job) else { return }
        if !r.language.isEmpty, r.language != "auto" { lastLanguage[job.channel] = r.language }
        if !r.language.isEmpty, !languages.contains(r.language) { languages.append(r.language) }
        let before = segments.count
        for t in kept {
            let text = config.cleanup.clean(t.text, previous: lastClean[job.channel])
            guard !text.isEmpty else { continue }
            lastClean[job.channel] = text
            segments.append(TranscriptSegment(start: job.start + min(max(0, t.start), length), end: job.start + min(max(t.start, t.end), length),
                                              channel: job.channel, text: text, language: r.language))
            words += MeetingTranscript.wordCount(text)
        }
        let w = words
        onWords?(w)
        if segments.count > before { onSegments?(Array(segments[before...])) }
    }

    /// Scraps of the others' voices on the mic, not you (`MicLeak`).
    private func isLeak(_ kept: [TimedText], _ job: Job) -> Bool {
        guard config.cancelEcho, job.channel == .me, MicLeak.isSuspect(kept.map(\.text).joined(separator: " ")),
              let raw = WavReader(url: config.folder.appendingPathComponent(MeetingChannel.me.fileName))?.read(job.plan.range),
              let mine = reader(.me, job.file)?.read(job.plan.range),
              let theirs = reader(.others, config.folder.appendingPathComponent(MeetingChannel.others.fileName))?.read(job.plan.range)
        else { return false }
        return MicLeak.isLeak(raw: raw, mine: mine, theirs: theirs)
    }

    private func checkDone() {
        guard finishing, !busy, pending.isEmpty, let done = whenDone else { return }
        whenDone = nil
        readers = [:]
        try? FileManager.default.removeItem(at: config.folder.appendingPathComponent(MeetingFiles.cleanMic))
        let speechSeconds = pipes.mapValues { Double($0.speechSamples) / Double(sampleRate) }
        done(Outcome(segments: segments.sorted { $0.start < $1.start }, durationSeconds: Double(recordedSamples) / Double(sampleRate),
                     speechSeconds: speechSeconds, decodeMillis: decodeMillis, languages: languages, engine: engine,
                     chunks: chunks, failedChunks: failed, missingSeconds: missingSeconds, lastError: lastError,
                     draftDecodes: draftDecodes, draftMillis: draftMillis))
    }

    // MARK: the files

    /// Echo de-dup, then transcript.md / transcript.json, then meeting.json, and only then (if all
    /// of that is on disk and every chunk worked) the audio is deleted, unless it is kept. A crash at
    /// any point leaves either the audio or a finished transcript. Returns the finished info.
    @discardableResult
    static func write(_ outcome: Outcome, info base: MeetingInfo, folder: URL, echoFilter: Bool, keepAudio: Bool,
                      stoppedAt: Date?) -> MeetingInfo {
        var info = base
        if let onDisk = MeetingFiles.readInfo(folder) { info.title = onDisk.title } // renamed while wrapping up
        let (segments, removed) = echoFilter ? EchoFilter.apply(outcome.segments) : (outcome.segments, 0)
        info.durationSeconds = outcome.durationSeconds
        info.endedAt = info.endedAt ?? info.startedAt.addingTimeInterval(outcome.durationSeconds)
        info.decodeSeconds = Double(outcome.decodeMillis) / 1000
        info.rtf = outcome.durationSeconds > 0 ? info.decodeSeconds / outcome.durationSeconds : nil
        info.tailSeconds = stoppedAt.map { Date().timeIntervalSince($0) }
        if !outcome.engine.isEmpty { info.model = outcome.engine }
        info.languages = outcome.languages.sorted()
        info.wordCount = MeetingTranscript.wordCount(segments)
        info.echoLinesRemoved = removed
        // New segments carry no voices yet: the old count and names would describe other people.
        if !info.speakerNames.isEmpty { VoiceStore.shared.detach(meeting: info) }
        info.speakers = 0
        info.speakerNames = [:]
        info.failedChunks = outcome.failedChunks
        info.missingSeconds = outcome.missingSeconds
        info.status = .after(chunks: outcome.chunks, failed: outcome.failedChunks)
        switch info.status {
        case .failed: info.error = outcome.lastError ?? "Speech recognition failed."
        case .partial: info.error = "\(outcome.failedChunks) of \(outcome.chunks) parts couldn’t be transcribed: \(outcome.lastError ?? "unknown error")"
        default: info.error = nil
        }
        do {
            try MeetingFiles.writeTranscript(segments, info: info, to: folder)
        } catch {
            info.status = .failed
            info.error = "Could not write the transcript: \(error.localizedDescription)"
        }
        // Audio goes only once a complete transcript is safely written: a partial or failed meeting keeps it.
        info.audioKept = info.status.keepsAudio(setting: keepAudio)
        do {
            try MeetingFiles.writeInfo(info, to: folder)
        } catch {
            info.audioKept = true // meeting.json still says "transcribing": recovery needs the audio
        }
        if !info.audioKept { MeetingFiles.deleteAudio(folder) }
        NSLog("VoiceType meeting: %.0fs, %d chunks (%d failed), decode %.1fs, RTF %.3f, tail %.1fs, %d words, %d echo lines removed",
              info.durationSeconds, outcome.chunks, outcome.failedChunks, info.decodeSeconds, info.rtf ?? 0, info.tailSeconds ?? 0,
              info.wordCount, removed)
        PerfLog.shared.add(.init(date: Date(), engine: "meeting · " + (outcome.engine.isEmpty ? "–" : outcome.engine),
                                 audioMillis: Int(outcome.durationSeconds * 1000), decodeMillis: outcome.decodeMillis))
        return info
    }
}

/// One channel: aligned audio -> WAV (-> the others' voices taken out -> a second WAV) -> VAD -> chunks.
/// Everything on its own serial queue.
private final class Pipe {
    let channel: MeetingChannel
    private let recording: URL
    /// Where the chunks are read from: the recording, or the cleaned one.
    private(set) var file: URL
    var onChunks: (([MeetingPipeline.Job]) -> Void)?
    var onLevel: ((MeetingChannel, Float) -> Void)?
    var onSilence: ((MeetingChannel, SilenceWatch.State) -> Void)?
    var onWriteFailure: ((MeetingChannel, String) -> Void)?

    private let queue: DispatchQueue
    private let writer: WavWriter?
    private var cleaner: (cleaner: MicCleaner, writer: WavWriter)?
    /// The cleaned audio could not all be written (the recording was).
    private(set) var cleaningError: String?
    private let vad: SherpaVAD
    private var chunker: LiveChunker
    private let aligner = ChannelAligner()
    private let startHostTime: UInt64?
    private var silence = SilenceWatch()
    /// Samples recorded, and samples the VAD has seen (fewer while the cleaner holds some back).
    private var written = 0, position = 0
    private var levelSamples = 0
    private var levelPeak: Float = 0
    /// Finished, or the disk refused audio: nothing more goes in.
    private var sealed = false
    private(set) var speechSamples = 0
    /// Live draft: where the speech going on now began, and the end of the last chunk sent.
    private var speechStart: Int?
    private var sentUpTo = 0
    private static let zeros = [Float](repeating: 0, count: sampleRate)

    init(channel: MeetingChannel, file: URL, writer: WavWriter?, vad: SherpaVAD, maxChunk: Int, startHostTime: UInt64?) {
        self.channel = channel
        recording = file
        self.file = file
        self.writer = writer
        self.vad = vad
        chunker = LiveChunker(maxChunk: maxChunk)
        self.startHostTime = startHostTime
        queue = DispatchQueue(label: "meeting-\(channel.rawValue)", qos: .userInitiated)
    }

    /// Before any audio: transcribe the cleaned recording, not the recording.
    func clean(into url: URL, _ cleaner: MicCleaner) throws {
        self.cleaner = (cleaner, try WavWriter(url: url))
        file = url
    }

    var recorded: Int { queue.sync { written } }

    /// Audio arriving later is ignored.
    func seal() { queue.async { self.sealed = true } }

    func append(_ samples: [Float], peak: Float, hostTime: UInt64?, first: Bool) {
        queue.async {
            guard !self.sealed else { return }
            if let start = self.startHostTime, let host = hostTime {
                // Never later than now: a buffer can't have been captured in the future.
                let stamp = min(host, AudioGetCurrentHostTime())
                let expected = stamp > start ? ChannelAligner.position(nanosSinceStart: AudioConvertHostTimeToNanos(stamp - start)) : 0
                let gap = self.aligner.gap(written: self.written, expected: expected, exact: first)
                if gap > 0 { self.padSilence(gap) }
            }
            guard !samples.isEmpty, !self.sealed else { return }
            if let state = self.silence.feed(peak: peak, count: samples.count) { self.onSilence?(self.channel, state) }
            if self.write(samples) { self.take(samples) }
            self.meter(samples)
        }
    }

    /// Recovery: the WAV is already there; run it through the VAD a second at a time.
    func ingestFile() {
        queue.async {
            WavReader.repairHeader(self.recording)
            guard let reader = WavReader(url: self.recording) else { return }
            let total = reader.sampleCount
            var at = 0
            while at < total {
                let block = reader.read(at..<min(total, at + sampleRate))
                if block.isEmpty { break }
                self.take(block)
                at += block.count
            }
        }
    }

    /// A gap on the meeting clock (late start, device switch): silence on disk and for the VAD.
    private func padSilence(_ count: Int) {
        if let writer {
            do { try writer.appendSilence(count) } catch { failed(error); return }
        }
        var left = count
        while left > 0 {
            let n = min(left, Self.zeros.count)
            take(n == Self.zeros.count ? Self.zeros : Array(Self.zeros.prefix(n)))
            left -= n
        }
    }

    /// False (and the meeting is told to stop) when the disk refuses the audio.
    private func write(_ samples: [Float]) -> Bool {
        guard let writer else { return true }
        do { try writer.append(samples); return true } catch { failed(error); return false }
    }

    private func failed(_ error: Error) {
        guard !sealed else { return }
        sealed = true // later chunks would point at audio that isn't on disk
        NSLog("VoiceType meeting: writing %@ failed: %@", channel.fileName, error.localizedDescription)
        onWriteFailure?(channel, error.localizedDescription)
    }

    /// Recorded audio on its way to the VAD.
    private func take(_ samples: [Float]) {
        written += samples.count
        if let cleaner { cleaned(cleaner.cleaner.feed(samples)) } else { analyze(samples) }
    }

    private func cleaned(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        do { try cleaner?.writer.append(samples) } catch {
            cleaningError = error.localizedDescription
            failed(error)
            return
        }
        analyze(samples)
    }

    private func analyze(_ samples: [Float]) {
        position += samples.count
        vad.accept(samples)
        if vad.isSpeech {
            if speechStart == nil { speechStart = max(0, position - samples.count - LiveChunker.lookback) }
        } else {
            speechStart = nil
        }
        var plans: [ChunkPlan] = []
        for seg in vad.drain() {
            speechSamples += seg.length
            plans += chunker.add(seg)
        }
        if !vad.isSpeech { plans += chunker.flush(position: position) }
        send(plans)
    }

    /// Audio not yet sent for decoding: the open chunk and the speech going on now (live draft).
    /// At most the last `maxChunk` samples. Nil when nobody is talking and nothing is open.
    func draftRange() -> Range<Int>? {
        queue.sync {
            guard !sealed else { return nil }
            let lower = chunker.open?.lowerBound ?? speechStart
            guard var lo = lower else { return nil }
            let hi = speechStart != nil ? position : (chunker.open?.upperBound ?? position)
            lo = max(lo, sentUpTo, hi - chunker.maxChunk)
            return hi > lo ? lo..<hi : nil
        }
    }

    private func send(_ plans: [ChunkPlan]) {
        guard !plans.isEmpty else { return }
        sentUpTo = max(sentUpTo, plans.map(\.range.upperBound).max() ?? 0)
        onChunks?(plans.map { MeetingPipeline.Job(channel: channel, plan: $0, file: file) })
    }

    /// About 20 level updates a second (the loudest buffer in each twentieth).
    private func meter(_ samples: [Float]) {
        levelSamples += samples.count
        levelPeak = max(levelPeak, AudioLevel.rms(samples))
        guard levelSamples >= sampleRate / 20 else { return }
        onLevel?(channel, AudioLevel.meter(levelPeak))
        levelSamples = 0
        levelPeak = 0
    }

    func finish(_ done: @escaping () -> Void) {
        queue.async {
            self.sealed = true
            if let cleaner = self.cleaner { self.cleaned(cleaner.cleaner.finish()) }
            self.vad.flush()
            var plans: [ChunkPlan] = []
            for seg in self.vad.drain() {
                self.speechSamples += seg.length
                plans += self.chunker.add(seg)
            }
            plans += self.chunker.finish(total: self.position)
            self.writer?.close()
            self.cleaner?.writer.close()
            self.send(plans)
            done()
        }
    }
}
