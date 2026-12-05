import Foundation
import VoiceTypeCore
import whisper

/// whisper.cpp on the Apple-silicon GPU (Metal) for the Hindi + English engine. Compared with
/// sherpa-onnx Whisper it runs larger models (large-v3-turbo) fast enough for dictation, has no
/// 6-tokens-per-second output cap, and accepts a vocabulary prompt.
/// Not thread-safe: SpeechHost serialises use.
final class WhisperCppRecognizer: SpeechRecognizing {
    let spec: EngineSpec
    let name: String
    private let ctx: OpaquePointer

    init(spec: EngineSpec, model: URL) throws {
        Self.routeLogs()
        self.spec = spec
        name = "whisper.cpp " + ModelLayout.whisperCppName(model)
        var params = whisper_context_default_params()
        params.use_gpu = true
        params.flash_attn = true
        guard let c = whisper_init_from_file_with_params(model.path, params) else {
            throw EngineError("Could not load \(model.lastPathComponent) (damaged, or not a whisper.cpp model?).")
        }
        ctx = c
    }

    /// The language comes with each call (not from `spec`), so one loaded model serves dictation and
    /// a meeting in different languages.
    var languagePerCall: Bool { true }

    /// Dictation: a failed decode types nothing, as before.
    func transcribe(_ samples: [Float], prompt: String?, language: String) -> String {
        ((try? transcribeTimed(samples, prompt: prompt, language: language))?.segments ?? []).map(\.text).joined(separator: " ")
    }

    /// Whisper's own segments with their times (`whisper_full_get_segment_t0/t1`, in 10 ms units),
    /// relative to the start of `samples`.
    func transcribeTimed(_ samples: [Float], prompt: String?, language: String) throws -> (segments: [TimedText], language: String) {
        try timed(samples, prompt: prompt, language: language, audioCtx: 0, state: nil)
    }

    /// A live draft: the encoder looks at the first 20 s (1024 frames, Whisper's window is 30 s at
    /// 50 frames a second), not at 30 s. Drafts are at most about 9 s long.
    func transcribeDraft(_ samples: [Float], prompt: String?, language: String) throws -> (segments: [TimedText], language: String) {
        let ctxFrames = Self.audioCtx(samples: samples.count)
        guard ctxFrames > 0 else { return try transcribeTimed(samples, prompt: prompt, language: language) }
        return try timed(samples, prompt: prompt, language: language, audioCtx: ctxFrames, state: draftState())
    }

    /// Drafts run on their own whisper.cpp state: a state keeps the last encoder size, and its
    /// language pick uses it, so with one shared state a final chunk's language would depend on
    /// whether a draft ran before it. Made on the first draft (none when drafts never run).
    private var draftStatePointer: OpaquePointer?
    private func draftState() -> OpaquePointer? {
        if draftStatePointer == nil { draftStatePointer = whisper_init_state(ctx) }
        return draftStatePointer
    }

    /// One size for every draft: each new size makes whisper.cpp set up its GPU buffers again, which
    /// cost more than it saved (measured: sized per draft 338 ms, fixed 1024 138 ms, full 194 ms a
    /// draft; 768 was faster still but added 17% made-up words). 0 = the full 30 s.
    static let draftFrames: Int32 = 1024
    static func audioCtx(samples: Int) -> Int32 {
        samples * 50 / 16_000 + 50 <= Int(draftFrames) ? draftFrames : 0
    }

    /// `state`: nil = the context's own state (final text).
    private func timed(_ samples: [Float], prompt: String?, language: String, audioCtx: Int32,
                       state: OpaquePointer?) throws -> (segments: [TimedText], language: String) {
        guard !samples.isEmpty else { return ([], language) }
        let prompt = (prompt?.isEmpty ?? true) ? nil : prompt
        let language = language.isEmpty ? detectLanguage(samples, state: state) : language
        let segments = try decode(samples, prompt: prompt, language: language, audioCtx: audioCtx, state: state)
        // Short clips (Hindi forced to English most of all) can come back as the prompt itself
        // instead of the speech: decode once more without it.
        let text = segments.map(\.text).joined(separator: " ")
        if let prompt, WhisperPrompt.isEcho(text, prompt: prompt) {
            let plain = try decode(samples, prompt: nil, language: language, audioCtx: audioCtx, state: state)
            // Names really said (two from the screen, say) sound the same without the prompt: keep its spelling.
            if WhisperPrompt.sameSpeech(text, plain.map(\.text).joined(separator: " ")) { return (segments, language) }
            return (plain, language)
        }
        return (segments, language)
    }

    private func decode(_ samples: [Float], prompt: String?, language: String, audioCtx: Int32, state: OpaquePointer?) throws -> [TimedText] {
        var p = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        p.audio_ctx = audioCtx
        p.n_threads = Int32(spec.threads)
        p.translate = false          // large-v3-turbo ignores Whisper's translate task; see AppSettings.engineSpec
        p.no_context = true          // each chunk stands alone, like the sherpa path
        p.print_progress = false
        p.print_realtime = false
        p.print_timestamps = false
        p.print_special = false
        p.suppress_blank = true
        p.suppress_nst = true        // drop "[Music]"-style non-speech tokens
        let status = language.withCString { lang in
            Self.withOptionalCString(prompt) { promptPtr in
                p.language = lang
                p.initial_prompt = promptPtr
                return samples.withUnsafeBufferPointer { buf in
                    state.map { whisper_full_with_state(ctx, $0, p, buf.baseAddress, Int32(buf.count)) }
                        ?? whisper_full(ctx, p, buf.baseAddress, Int32(buf.count))
                }
            }
        }
        guard status == 0 else {
            NSLog("VoiceType: whisper.cpp decode failed (%d)", status)
            throw EngineError("whisper.cpp could not decode this audio (error \(status)).")
        }
        let count = state.map { whisper_full_n_segments_from_state($0) } ?? whisper_full_n_segments(ctx)
        return (0..<count).compactMap { i in
            let c = state.map { whisper_full_get_segment_text_from_state($0, i) } ?? whisper_full_get_segment_text(ctx, i)
            guard let c else { return nil }
            let text = String(cString: c).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let t0 = state.map { whisper_full_get_segment_t0_from_state($0, i) } ?? whisper_full_get_segment_t0(ctx, i)
            let t1 = state.map { whisper_full_get_segment_t1_from_state($0, i) } ?? whisper_full_get_segment_t1(ctx, i)
            return TimedText(text: text, start: Double(t0) / 100, end: Double(t1) / 100)
        }
    }

    /// "Both": score the languages ourselves and let LanguageSelection choose between Hindi and
    /// English, instead of Whisper's own pick among ~100. Same cost as its auto-detect: one encoder pass.
    private func detectLanguage(_ samples: [Float], state: OpaquePointer?) -> String {
        var probs = [Float](repeating: 0, count: Int(whisper_lang_max_id()) + 1)
        let threads = Int32(spec.threads)
        let ok: Bool
        if let state {
            ok = samples.withUnsafeBufferPointer { whisper_pcm_to_mel_with_state(ctx, state, $0.baseAddress, Int32($0.count), threads) } == 0
                && whisper_lang_auto_detect_with_state(ctx, state, 0, threads, &probs) >= 0
        } else {
            ok = samples.withUnsafeBufferPointer { whisper_pcm_to_mel(ctx, $0.baseAddress, Int32($0.count), threads) } == 0
                && whisper_lang_auto_detect(ctx, 0, threads, &probs) >= 0
        }
        guard ok else { return "auto" } // could not score: leave it to Whisper, as before
        return LanguageSelection.decodeLanguage { probs[Int(whisper_lang_id($0))] }
    }

    deinit {
        if let draftStatePointer { whisper_free_state(draftStatePointer) }
        whisper_free(ctx)
    }

    private static func withOptionalCString<R>(_ s: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
        guard let s else { return body(nil) }
        return s.withCString { body($0) }
    }

    /// whisper.cpp and ggml log every load step to stderr; keep only errors, in the system log.
    private static let routeLogsOnce: Void = {
        let callback: ggml_log_callback = { level, text, _ in
            guard level == GGML_LOG_LEVEL_ERROR, let text else { return }
            NSLog("whisper.cpp: %@", String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        whisper_log_set(callback, nil)
        ggml_log_set(callback, nil)
    }()

    private static func routeLogs() { _ = routeLogsOnce }
}
