import CSherpaOnnx
import Foundation
import Synchronization
import VoiceTypeCore

enum EngineKind: String, CaseIterable {
    case fastEnglish = "fast_english"   // Moonshine Base int8
    case hindiEnglish = "hindi_english" // Whisper small int8
}

struct EngineSpec: Equatable {
    var kind: EngineKind
    /// Whisper language: "en", "hi" or "" (auto-detect).
    var language: String
    /// Inference threads (4 on the phone; up to 8 performance cores on a Mac).
    var threads: Int = min(8, max(4, ProcessInfo.processInfo.activeProcessorCount - 2))
    /// Translate to English: Hindi speech decoded as English (see `AppSettings.translatingSpec`).
    var translating = false
}

/// Keeps C strings alive for the duration of a sherpa-onnx create call.
private final class CStrings {
    private var ptrs: [UnsafeMutablePointer<CChar>] = []
    func callAsFunction(_ s: String) -> UnsafePointer<CChar> {
        let p = strdup(s)!
        ptrs.append(p)
        return UnsafePointer(p)
    }
    deinit { ptrs.forEach { free($0) } }
}

struct EngineError: LocalizedError {
    let errorDescription: String?
    init(_ m: String) { errorDescription = m }
}

/// A loaded speech model. Not thread-safe: SpeechHost serialises use.
protocol SpeechRecognizing: AnyObject {
    var spec: EngineSpec { get }
    /// Short engine name for logs and the Debug tab.
    var name: String { get }
    /// True when the language is picked per call (whisper.cpp), so dictation and a meeting can use
    /// different languages without reloading the model. sherpa-onnx fixes it when the model loads.
    var languagePerCall: Bool { get }
    /// `language`: "en", "hi" or "" (auto-detect). `prompt`: vocabulary hint (only whisper.cpp uses it).
    func transcribe(_ samples: [Float], prompt: String?, language: String) -> String
    /// The same, with times relative to the start of `samples`, and the language it was decoded in.
    /// Throws when the decoder itself fails (a meeting then counts the chunk as missing).
    func transcribeTimed(_ samples: [Float], prompt: String?, language: String) throws -> (segments: [TimedText], language: String)
    /// Dictation: `transcribe`, made cheaper where the engine can (whisper.cpp: a shorter encoder
    /// window for short clips). `shortWindow` false: Hindi speech told to write English (not measured).
    func transcribeDictation(_ samples: [Float], prompt: String?, language: String, shortWindow: Bool) -> String
    /// A live draft: the same, made cheaper where the engine can (a shorter encoder window). The text
    /// may differ a little from `transcribeTimed`; it is replaced by the final text.
    func transcribeDraft(_ samples: [Float], prompt: String?, language: String) throws -> (segments: [TimedText], language: String)
}

extension SpeechRecognizing {
    func transcribeDictation(_ samples: [Float], prompt: String?, language: String, shortWindow: Bool) -> String {
        transcribe(samples, prompt: prompt, language: language)
    }

    func transcribeDraft(_ samples: [Float], prompt: String?, language: String) throws -> (segments: [TimedText], language: String) {
        try transcribeTimed(samples, prompt: prompt, language: language)
    }
}

enum Recognizers {
    /// Hindi + English uses whisper.cpp (Metal GPU) when a `ggml-*.bin` model is available, otherwise
    /// sherpa-onnx Whisper. Fast English is always sherpa-onnx Moonshine.
    static func make(_ spec: EngineSpec, roots: ModelRoots) throws -> SpeechRecognizing {
        if let model = whisperCppModel(spec, roots: roots) {
            do { return try WhisperCppRecognizer(spec: spec, model: model) } catch {
                // An installed model that is damaged must not stop an app that has a good one inside.
                guard let builtIn = roots.bundledWhisper, builtIn != model else { throw error }
                NSLog("VoiceType: the installed speech model did not load; using the built-in one")
                return try WhisperCppRecognizer(spec: spec, model: builtIn)
            }
        }
        return try SherpaRecognizer(spec: spec, roots: roots)
    }

    static func whisperCppModel(_ spec: EngineSpec, roots: ModelRoots) -> URL? {
        guard spec.kind == .hindiEnglish else { return nil }
        return roots.whisperCpp
    }
}

/// sherpa-onnx offline recogniser (Moonshine or Whisper). Not thread-safe: SpeechHost serialises use.
final class SherpaRecognizer: SpeechRecognizing {
    let spec: EngineSpec
    private let recognizer: OpaquePointer
    var name: String { spec.kind == .fastEnglish ? "moonshine" : "whisper-onnx" }

    init(spec: EngineSpec, roots: ModelRoots) throws {
        self.spec = spec
        let s = CStrings()
        var config = SherpaOnnxOfflineRecognizerConfig()
        config.feat_config.sample_rate = Int32(sampleRate)
        config.feat_config.feature_dim = 80
        config.decoding_method = s("greedy_search")
        config.model_config.num_threads = Int32(spec.threads)
        config.model_config.provider = s("cpu")

        switch spec.kind {
        case .fastEnglish:
            guard let f = roots.moonshine else {
                throw EngineError("Fast English model not imported (Settings → Models).")
            }
            config.model_config.tokens = s(f.tokens)
            switch f.kind {
            case let .moonshineV1(pre, enc, unc, cac):
                config.model_config.moonshine.preprocessor = s(pre)
                config.model_config.moonshine.encoder = s(enc)
                config.model_config.moonshine.uncached_decoder = s(unc)
                config.model_config.moonshine.cached_decoder = s(cac)
            case let .moonshineV2(enc, merged):
                config.model_config.moonshine.encoder = s(enc)
                config.model_config.moonshine.merged_decoder = s(merged)
            case .whisper: break
            }
        case .hindiEnglish:
            guard let f = roots.whisperONNX,
                  case let .whisper(enc, dec) = f.kind else {
                throw EngineError("Hindi + English model not imported (Settings → Models).")
            }
            config.model_config.tokens = s(f.tokens)
            config.model_config.model_type = s("whisper")
            config.model_config.whisper.encoder = s(enc)
            config.model_config.whisper.decoder = s(dec)
            config.model_config.whisper.language = s(spec.language) // "" = auto-detect
            config.model_config.whisper.task = s("transcribe")       // translation = decoding as "en"; see AppSettings.engineSpec
            config.model_config.whisper.tail_paddings = -1 // sherpa default; see WhisperBudget for the real fix
        }
        // `s` owns the C strings in `config`: keep it alive through the call (-O may free it after its last use).
        guard let r = withExtendedLifetime(s, { SherpaOnnxCreateOfflineRecognizer(&config) }) else {
            throw EngineError("Could not load the speech model (files damaged or incomplete?).")
        }
        recognizer = r
    }

    var languagePerCall: Bool { false }

    func transcribe(_ samples: [Float], prompt: String?, language: String) -> String { (try? decode(samples)) ?? "" }

    /// sherpa-onnx gives no times: the chunk is one segment. A decode that fails throws (a meeting
    /// counts the chunk as missing); dictation's `transcribe` still types nothing, as before.
    func transcribeTimed(_ samples: [Float], prompt: String?, language: String) throws -> (segments: [TimedText], language: String) {
        let text = try decode(samples)
        let seconds = Double(samples.count) / Double(sampleRate)
        return (text.isEmpty ? [] : [TimedText(text: text, start: 0, end: seconds)], spec.language)
    }

    private func decode(_ samples: [Float]) throws -> String {
        guard !samples.isEmpty else { return "" }
        guard let stream = SherpaOnnxCreateOfflineStream(recognizer) else { throw EngineError("sherpa-onnx could not create a decoding stream.") }
        defer { SherpaOnnxDestroyOfflineStream(stream) }
        samples.withUnsafeBufferPointer { SherpaOnnxAcceptWaveformOffline(stream, Int32(sampleRate), $0.baseAddress, Int32($0.count)) }
        SherpaOnnxDecodeOfflineStream(recognizer, stream)
        guard let result = SherpaOnnxGetOfflineStreamResult(stream) else { throw EngineError("sherpa-onnx returned no result.") }
        defer { SherpaOnnxDestroyOfflineRecognizerResult(result) }
        return result.pointee.text.map { String(cString: $0) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    deinit { SherpaOnnxDestroyOfflineRecognizer(recognizer) }
}

/// Silero VAD. Used only from the audio queue.
final class SherpaVAD {
    static let window = 512
    private static let minSilence: Float = 0.5
    private let vad: OpaquePointer
    private var pending: [Float] = []

    init?(model: URL) {
        let s = CStrings()
        var c = SherpaOnnxVadModelConfig()
        c.silero_vad.model = s(model.path)
        c.silero_vad.threshold = 0.45
        c.silero_vad.min_silence_duration = Self.minSilence
        c.silero_vad.min_speech_duration = 0.2
        c.silero_vad.window_size = Int32(Self.window)
        c.silero_vad.max_speech_duration = 8 // short segments: Whisper token budget + natural split points
        c.sample_rate = Int32(sampleRate)
        c.num_threads = 1
        c.provider = s("cpu")
        guard let v = withExtendedLifetime(s, { SherpaOnnxCreateVoiceActivityDetector(&c, 60) }) else { return nil }
        vad = v
    }

    func accept(_ samples: [Float]) {
        pending.append(contentsOf: samples)
        var offset = 0
        while pending.count - offset >= Self.window {
            pending.withUnsafeBufferPointer { p in
                SherpaOnnxVoiceActivityDetectorAcceptWaveform(vad, p.baseAddress! + offset, Int32(Self.window))
            }
            offset += Self.window
        }
        pending.removeFirst(offset)
    }

    var isSpeech: Bool { SherpaOnnxVoiceActivityDetectorDetected(vad) != 0 }

    func drain() -> [Segment] {
        var out: [Segment] = []
        while SherpaOnnxVoiceActivityDetectorEmpty(vad) == 0 {
            if let seg = SherpaOnnxVoiceActivityDetectorFront(vad) {
                out.append(Segment(start: Int(seg.pointee.start), length: Int(seg.pointee.n)))
                SherpaOnnxDestroySpeechSegment(seg)
            }
            SherpaOnnxVoiceActivityDetectorPop(vad)
        }
        return out
    }

    func flush() { SherpaOnnxVoiceActivityDetectorFlush(vad) }

    deinit { SherpaOnnxDestroyVoiceActivityDetector(vad) }
}

/// sherpa-onnx offline speaker diarization (pyannote segmentation + CAM++ embeddings + clustering):
/// which stretches of a recording belong to which voice. CPU only; not thread-safe.
final class SherpaDiarizer {
    private let sd: OpaquePointer

    /// `threshold`: clustering distance when the number of people isn't known (lower = more speakers).
    init?(segmentation: URL, embedding: URL, threshold: Float = 0.5) {
        let s = CStrings()
        var config = SherpaOnnxOfflineSpeakerDiarizationConfig()
        config.segmentation.pyannote.model = s(segmentation.path)
        config.segmentation.num_threads = Int32(min(4, ProcessInfo.processInfo.activeProcessorCount))
        config.segmentation.provider = s("cpu")
        config.embedding.model = s(embedding.path)
        config.embedding.num_threads = Int32(min(4, ProcessInfo.processInfo.activeProcessorCount))
        config.embedding.provider = s("cpu")
        config.clustering.num_clusters = -1 // found from the threshold
        config.clustering.threshold = threshold
        config.min_duration_on = 0.3
        config.min_duration_off = 0.5
        // The C strings must outlive the create call.
        guard let p = withExtendedLifetime(s, { SherpaOnnxCreateOfflineSpeakerDiarization(&config) }) else { return nil }
        sd = p
    }

    deinit { SherpaOnnxDestroyOfflineSpeakerDiarization(sd) }

    /// 16 kHz mono samples → turns, times in seconds from the start of `samples`.
    func process(_ samples: [Float]) -> [SpeakerTurn] {
        guard !samples.isEmpty else { return [] }
        let result = samples.withUnsafeBufferPointer { SherpaOnnxOfflineSpeakerDiarizationProcess(sd, $0.baseAddress, Int32($0.count)) }
        guard let result else { return [] }
        defer { SherpaOnnxOfflineSpeakerDiarizationDestroyResult(result) }
        let n = Int(SherpaOnnxOfflineSpeakerDiarizationResultGetNumSegments(result))
        guard n > 0, let segs = SherpaOnnxOfflineSpeakerDiarizationResultSortByStartTime(result) else { return [] }
        defer { SherpaOnnxOfflineSpeakerDiarizationDestroySegment(segs) }
        return (0..<n).map { SpeakerTurn(start: Double(segs[$0].start), end: Double(segs[$0].end), speaker: Int(segs[$0].speaker)) }
    }
}

/// CAM++ voice prints (speaker embeddings) for remembering voices. CPU; not thread-safe.
final class SherpaVoicePrinter {
    private let ex: OpaquePointer

    init?(model: URL) {
        let s = CStrings()
        var c = SherpaOnnxSpeakerEmbeddingExtractorConfig()
        c.model = s(model.path)
        c.num_threads = 2
        c.provider = s("cpu")
        guard let p = withExtendedLifetime(s, { SherpaOnnxCreateSpeakerEmbeddingExtractor(&c) }) else { return nil }
        ex = p
    }

    deinit { SherpaOnnxDestroySpeakerEmbeddingExtractor(ex) }

    /// 16 kHz mono, at least a second of it → a voice print; nil when too short.
    func print(_ samples: [Float]) -> [Float]? {
        guard samples.count >= sampleRate, let stream = SherpaOnnxSpeakerEmbeddingExtractorCreateStream(ex) else { return nil }
        defer { SherpaOnnxDestroyOnlineStream(stream) }
        samples.withUnsafeBufferPointer { SherpaOnnxOnlineStreamAcceptWaveform(stream, Int32(sampleRate), $0.baseAddress, Int32($0.count)) }
        SherpaOnnxOnlineStreamInputFinished(stream)
        guard SherpaOnnxSpeakerEmbeddingExtractorIsReady(ex, stream) != 0,
              let v = SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding(ex, stream) else { return nil }
        defer { SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding(v) }
        let dim = Int(SherpaOnnxSpeakerEmbeddingExtractorDim(ex))
        return dim > 0 ? Array(UnsafeBufferPointer(start: v, count: dim)) : nil
    }
}

/// Telling the other people on a call apart, after the transcript is written: reads system.wav
/// (only where the others spoke), finds the voices and rewrites the transcript with "Speaker 1",
/// "Speaker 2"… Synchronous; run it off the main thread.
enum MeetingSpeakers {
    /// The bundled models (app), or `vendor/diarization` next to the package (headless runs).
    static var models: (segmentation: URL, embedding: URL)? {
        let candidates = [Bundle.main.resourceURL?.appendingPathComponent("models/diarization"),
                          URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("vendor/diarization")]
        for case let dir? in candidates {
            let seg = dir.appendingPathComponent("segmentation.onnx"), emb = dir.appendingPathComponent("embedding.onnx")
            if FileManager.default.fileExists(atPath: seg.path), FileManager.default.fileExists(atPath: emb.path) { return (seg, emb) }
        }
        return nil
    }

    /// Longest stretch of the others' speech analysed (memory: about 230 MB of samples an hour).
    static let maxSeconds = 75.0 * 60

    /// What telling the others apart found in one meeting.
    struct Found {
        var segments: [TranscriptSegment]
        var speakers: Int
        /// Names found for voices on the call app's screen.
        var names: [Int: String] = [:]
        /// Names of remembered voices, for the others.
        var remembered: [Int: String] = [:]
        /// One voice print per voice (for remembering a name given later). Only with "Remember voices" on.
        var prints: [Int: [Float]] = [:]
    }

    /// The meeting's Others segments labelled by voice, and how many voices; nil when there was
    /// nothing to do (no system audio, too little or too much Others speech, no models). Reads only;
    /// the caller writes the files (on the main thread, so it can't race a rename).
    static func analyze(folder: URL) -> Found? {
        guard let models, let info = MeetingFiles.readInfo(folder), info.status.hasTranscript else { return nil }
        let segments = MeetingFiles.readSegments(folder)
        guard segments.filter({ $0.channel == .others }).count >= 2,
              let reader = WavReader(url: folder.appendingPathComponent(MeetingChannel.others.fileName)) else { return nil }
        let sr = Double(sampleRate)
        let timeline = SpeakerAssign.Timeline(segments, total: Double(reader.sampleCount) / sr)
        guard timeline.length >= 4 else { return nil }
        // The call app's count of people speaking (Teams / Slack): one person skips the voice models,
        // so also a call too long for them.
        let sightings = MeetingVoiceFiles.readSightings(folder)
        let screenNames = !sightings.isEmpty && AppSettings.d.bool(forKey: Key.meetingScreenNames)
        // Not when more people were on the call: the one shown may not be the only one who talked.
        let onlyOne = screenNames && info.people.count <= 1 && ScreenSpeakers.othersSeen(segments: segments, sightings: sightings) == 1
        guard onlyOne || timeline.length <= maxSeconds else {
            NSLog("VoiceType meeting: %.0f min of the others' speech is too long to tell apart", timeline.length / 60)
            return nil
        }
        let t0 = Date()
        var labelled: [TranscriptSegment], count: Int
        lazy var printer = SherpaVoicePrinter(model: models.embedding)
        if onlyOne {
            // One person on screen the whole call: the voice models can only split them (the huddle:
            // 6 voices for 1 person). Skip them: same result, without their time and memory.
            labelled = segments.map { var s = $0; s.voice = nil; return s }
            count = 1
        } else {
            // Two or more people on screen: the voices as found. Forcing the screen's count on the voice
            // models made it worse (5-person test call: 2 pairs merged, 4 of 13 lines named wrong,
            // against 1 without), as did the second pass's time; the screen names the voices after.
            var samples: [Float] = []
            samples.reserveCapacity(Int(timeline.length * sr) + sampleRate)
            for r in timeline.ranges { samples += reader.read(Int(r.lowerBound * sr)..<Int(r.upperBound * sr)) }
            guard let turns = turns(samples, timeline, models) else {
                NSLog("VoiceType meeting: speaker models failed to load")
                return nil
            }
            (labelled, count) = SpeakerAssign.assign(segments, turns: timeline.original(turns))
            // They split people too. Prints made for this stay in memory, whatever "Remember voices" says.
            if count > 1, let printer {
                let named = screenNames ? ScreenSpeakers.names(segments: labelled, sightings: sightings, shared: true) : [:]
                (labelled, count) = SpeakerAssign.joined(labelled, prints: voicePrints(labelled, reader: reader, printer: printer, short: true), names: named)
            }
        }
        // One other person: still a voice (1), so it can be named and remembered. (Joined voices keep
        // theirs: a line whose voice could not be told stays "Others".)
        if count == 1, !labelled.contains(where: { $0.voice != nil }) {
            for i in labelled.indices where labelled[i].channel == .others { labelled[i].voice = 1 }
        }
        // Names: the call app's screen first (it knows who is talking). Voices the screen gives the same
        // name are one person the voice models split (call audio): joined before prints are made.
        var screenNamed: [Int: String] = [:]
        if screenNames {
            let named = ScreenSpeakers.names(segments: labelled, sightings: sightings, shared: true).filter { $0.key > 0 }
            (labelled, screenNamed, count) = ScreenSpeakers.merged(labelled, names: named)
        }
        var found = Found(segments: labelled, speakers: count)
        found.names = screenNamed
        // Voice prints only with "Remember voices" on: they are personal data.
        let remember = AppSettings.d.bool(forKey: Key.meetingRememberVoices)
        if remember, count >= 1, let printer {
            found.prints = voicePrints(labelled, reader: reader, printer: printer)
        }
        // Then remembered voices.
        if remember {
            let left = found.prints.filter { found.names[$0.key] == nil }
            let taken = Set(found.names.values.map { $0.lowercased() })
            let matches = VoiceStore.shared.library.match(left) { v, _, best, second in
                // Scores only (no names): to set the match bar from real calls.
                Diagnostics.log(String(format: "voices: speaker %d best %.2f, next %.2f", v, best, second))
            }
            for (v, m) in matches where !taken.contains(m.name.lowercased()) {
                found.remembered[v] = VoiceLibrary.guess(m.name) // shown as "Priya?" until you confirm it
            }
        }
        // Last, who it can only be: everyone else on the call was muted.
        if screenNames {
            let named = found.names.merging(found.remembered.mapValues { String($0.dropLast()) }) { a, _ in a }
            for (v, n) in ScreenSpeakers.namesByMuting(segments: labelled, sightings: sightings, people: info.people, named: named) {
                found.names[v] = VoiceLibrary.guess(n)
            }
        }
        NSLog("VoiceType meeting: %d voices among the others, %d named (%.0fs of speech analysed in %.1fs)",
              count, found.names.count + found.remembered.count, timeline.length, Date().timeIntervalSince(t0))
        return found
    }

    /// Who speaks when, in parts side by side: the models hardly use more than two cores each. A person
    /// is another voice in each part; `SpeakerAssign.joined` puts them together, as it does the voices
    /// the models split. Three parts instead of one, six recorded meetings: 274 s → 150 s, the right
    /// person for 94.2% of the speech both ways.
    private static func turns(_ samples: [Float], _ timeline: SpeakerAssign.Timeline, _ models: (segmentation: URL, embedding: URL)) -> [SpeakerTurn]? {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let parts = timeline.parts(max(1, min(3, cores / 4, Int(timeline.length / 120))))
        let found = Mutex<[[SpeakerTurn]?]>(Array(repeating: nil, count: parts.count))
        DispatchQueue.concurrentPerform(iterations: parts.count) { k in
            let from = Int(parts[k].lowerBound * Double(sampleRate)), to = min(samples.count, Int(parts[k].upperBound * Double(sampleRate)))
            guard from < to, let diarizer = SherpaDiarizer(segmentation: models.segmentation, embedding: models.embedding) else { return }
            let turns = diarizer.process(Array(samples[from..<to])).map {
                SpeakerTurn(start: $0.start + parts[k].lowerBound, end: $0.end + parts[k].lowerBound, speaker: $0.speaker + 1000 * k)
            }
            found.withLock { $0[k] = turns }
        }
        let all = found.withLock { $0.compactMap { $0 } }
        return all.count == parts.count ? all.flatMap { $0 } : nil
    }

    /// One print per voice: its longest clear stretches (up to 45 s), averaged. `short`: a voice with
    /// only short lines gets a rough one, from all of them in a row.
    static func voicePrints(_ segments: [TranscriptSegment], reader: WavReader, printer: SherpaVoicePrinter, short: Bool = false) -> [Int: [Float]] {
        let sr = Double(sampleRate)
        var out: [Int: [Float]] = [:]
        let byVoice = Dictionary(grouping: segments.filter { $0.channel == .others && $0.voice != nil }, by: { $0.voice! })
        for (v, segs) in byVoice {
            var parts: [(vector: [Float], weight: Double)] = []
            var total = 0.0
            for s in segs.sorted(by: { ($0.end - $0.start) > ($1.end - $1.start) }) where s.end - s.start >= 1.2 {
                guard total < 45 else { break }
                let audio = reader.read(Int(s.start * sr)..<Int(s.end * sr))
                guard let p = printer.print(audio) else { continue }
                parts.append((p, s.end - s.start))
                total += s.end - s.start
            }
            if parts.isEmpty, short {
                var audio: [Float] = []
                for s in segs where s.end > s.start && audio.count < 45 * sampleRate {
                    let from = Int(s.start * sr)
                    audio += reader.read(from..<min(Int(s.end * sr), from + 45 * sampleRate - audio.count))
                }
                if let p = printer.print(audio) { parts = [(p, 1)] }
            }
            let mean = VoiceLibrary.mean(parts)
            if !mean.isEmpty { out[v] = mean }
        }
        return out
    }

    /// Writes what `analyze` found (and clears the pending mark). Main thread in the app.
    @discardableResult
    static func apply(_ result: Found?, folder: URL) -> MeetingInfo? {
        guard var info = MeetingFiles.readInfo(folder) else { return nil }
        info.speakersPending = false
        if let result, info.status.hasTranscript {
            info.speakers = result.speakers
            // "Remember voices" may have been turned off while the analysis ran: no prints, no names from them.
            let remember = AppSettings.d.bool(forKey: Key.meetingRememberVoices)
            let names = result.names.merging(remember ? result.remembered : [:]) { a, _ in a }
            for (v, name) in names where info.speakerNames[String(v)] == nil {
                info.speakerNames[String(v)] = name
            }
            MeetingVoiceFiles.writePrints(remember ? result.prints : [:], to: folder)
            try? MeetingFiles.writeTranscript(result.segments, info: info, to: folder)
        }
        try? MeetingFiles.writeInfo(info, to: folder)
        return info
    }

    /// Headless: analyse and write in one go.
    static func identify(folder: URL) -> MeetingInfo? {
        let found = analyze(folder: folder)
        return found == nil ? nil : apply(found, folder: folder)
    }
}
