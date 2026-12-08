import Foundation
import VoiceTypeCore

/// VoiceType --dictate-bench <manifest.tsv> <modelsDir> <en|hi|auto> <out.tsv> <mode> [--speed x]
/// Replays each clip as if it were spoken into a held trigger key (in real time, `--speed` faster),
/// then measures the wait from key release to the final, polished text: the time you sit and wait.
/// Manifest: "audio path<TAB>reference text" per line. Modes:
///   now     decode + polish everything after release (hold-to-talk today)
///   stream  decode and polish finished sentences while you speak; only the rest after release
enum DictationBench {
    struct Row { var id = "", audio = 0.0, wait = 0.0, decodeAfter = 0.0, polishAfter = 0.0, parts = 0, errors = 0, words = 0, text = "", raw = "", ref = "", fallback = "", rawErrors = 0 }

    static func run(_ all: [String]) -> Never {
        let args = Array(all.dropFirst(2).filter { !$0.hasPrefix("--") && Double($0) == nil })
        guard args.count >= 5 else { print("usage: VoiceType --dictate-bench <manifest.tsv> <modelsDir> <en|hi|auto> <out.tsv> <now|stream> [--speed x]"); exit(2) }
        let speed = all.firstIndex(of: "--speed").flatMap { Double(all[$0 + 1]) } ?? 1
        let models = URL(fileURLWithPath: args[1]), language = args[2], out = URL(fileURLWithPath: args[3]), mode = args[4]
        do {
            let lines = try String(contentsOf: URL(fileURLWithPath: args[0]), encoding: .utf8).split(separator: "\n").map(String.init)
            let spec = EngineSpec(kind: .hindiEnglish, language: language == "auto" ? "" : language)
            let rec = try Recognizers.make(spec, modelsRoot: models)
            let polisher = AppleIntelligencePolisher()
            guard polisher.isReady else { print("Apple Intelligence not ready"); exit(1) }
            polisher.warmUp()
            let pipeline = CleanupPipeline(polisher: polisher, timeout: .seconds(3))
            let vadURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["VOICETYPE_VAD"] ?? "vendor/silero_vad.onnx")
            // Warm both: the app keeps the model and Apple's model loaded between dictations.
            _ = rec.transcribeDictation([Float](repeating: 0, count: 16_000), prompt: nil, language: spec.language, shortWindow: true)
            var rows: [Row] = []
            for line in lines where !line.isEmpty {
                let p = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                let samples = try Headless.loadSamples(URL(fileURLWithPath: p[0]))
                var r = mode == "stream"
                    ? stream(samples, rec: rec, spec: spec, pipeline: pipeline, vad: vadURL, speed: speed, polisher: polisher)
                    : { () -> Row in
                        // You speak first: the GPU sits idle for as long as the clip lasts, as in the app.
                        Thread.sleep(forTimeInterval: Double(samples.count) / Double(sampleRate) / speed)
                        return now(samples, rec: rec, spec: spec, pipeline: pipeline, vad: vadURL)
                    }()
                r.id = URL(fileURLWithPath: p[0]).deletingPathExtension().lastPathComponent
                r.audio = Double(samples.count) / Double(sampleRate)
                r.ref = p.count > 1 ? p[1] : ""
                let w = ASRMetrics.wer(reference: r.ref, hypothesis: r.text, language: "en")
                r.errors = w.errors; r.words = w.refCount
                r.rawErrors = ASRMetrics.wer(reference: r.ref, hypothesis: r.raw, language: "en").errors
                rows.append(r)
                FileHandle.standardError.write(Data(String(format: "  %@ %5.1fs audio  wait %4.0f ms (last decode %4.0f, polish %4.0f)  (%d parts)%@\n", r.id, r.audio, r.wait * 1000, r.decodeAfter * 1000, r.polishAfter * 1000, r.parts, r.fallback.isEmpty ? "" : "  [\(r.fallback)]").utf8))
            }
            let clean: (String) -> String = { $0.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }
            let tsv = ["id\taudio_s\twait_ms\tdecode_after_ms\tpolish_after_ms\tparts\tword_errors\tref_words\tfallback\traw_errors\ttext\traw"] + rows.map {
                [$0.id, String(format: "%.2f", $0.audio), String(format: "%.0f", $0.wait * 1000), String(format: "%.0f", $0.decodeAfter * 1000),
                 String(format: "%.0f", $0.polishAfter * 1000), "\($0.parts)", "\($0.errors)", "\($0.words)", $0.fallback, "\($0.rawErrors)", clean($0.text), clean($0.raw)].joined(separator: "\t")
            }
            try (tsv.joined(separator: "\n") + "\n").write(to: out, atomically: true, encoding: .utf8)
            let waits = rows.map(\.wait).sorted()
            let errs = rows.reduce(0) { $0 + $1.errors }, words = rows.reduce(0) { $0 + $1.words }, rawErrs = rows.reduce(0) { $0 + $1.rawErrors }
            print(String(format: "SUMMARY\tmode=%@\tlang=%@\tclips=%d\twait mean=%.0fms median=%.0fms p90=%.0fms total=%.1fs\tWER vs reference=%.2f%% (before polish %.2f%%)\tfallbacks=%d",
                         mode, language, rows.count, waits.reduce(0, +) / Double(max(rows.count, 1)) * 1000, waits[waits.count / 2] * 1000,
                         waits[min(waits.count - 1, Int(Double(waits.count) * 0.9))] * 1000, waits.reduce(0, +),
                         Double(errs) / Double(max(words, 1)) * 100, Double(rawErrs) / Double(max(words, 1)) * 100, rows.filter { !$0.fallback.isEmpty }.count))
        } catch {
            print("DICTATE BENCH FAILED: \(error.localizedDescription)")
            exit(1)
        }
        exit(0)
    }

    static func settings() -> CleanupSettings {
        var s = CleanupSettings()
        s.polishEnabled = true
        s.polishStyle = .casual
        return s
    }

    static func polish(_ raw: String, _ pipeline: CleanupPipeline, _ settings: CleanupSettings) -> CleanupResult {
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: CleanupResult?
        Task.detached { result = await pipeline.process(raw, settings); sem.signal() }
        sem.wait()
        return result!
    }

    static func segments(_ samples: [Float], vad: URL) -> [Segment] {
        guard let v = SherpaVAD(model: vad) else { return [] }
        v.accept(samples); v.flush()
        return v.drain()
    }

    /// Today: nothing happens until release.
    static func now(_ samples: [Float], rec: SpeechRecognizing, spec: EngineSpec, pipeline: CleanupPipeline, vad: URL) -> Row {
        let segs = segments(samples, vad: vad)
        let t0 = Date()
        let chunks = DecodePlan.chunks(samples: samples, segments: segs, whisper: true, language: spec.language, tokenBudget: false)
        let raw = HallucinationFilter.clean(chunks.map { rec.transcribeDictation($0, prompt: nil, language: spec.language, shortWindow: true) }.joined(separator: " "),
                                            speechMillis: segs.reduce(0) { $0 + $1.length } * 1000 / sampleRate)
        let t1 = Date()
        let r = polish(raw, pipeline, settings())
        var row = Row()
        row.wait = Date().timeIntervalSince(t0); row.decodeAfter = t1.timeIntervalSince(t0); row.polishAfter = Date().timeIntervalSince(t1)
        row.text = r.text; row.raw = raw; row.fallback = r.fallbackReason ?? ""; row.parts = 1
        return row
    }

    /// Finished sentences are decoded and polished while the clip is still "being spoken" (the app's
    /// DictationParts rules); after release only the rest.
    static func stream(_ samples: [Float], rec: SpeechRecognizing, spec: EngineSpec, pipeline: CleanupPipeline, vad: URL, speed: Double,
                       polisher: AppleIntelligencePolisher) -> Row {
        guard let v = SherpaVAD(model: vad) else { return Row() }
        let env = ProcessInfo.processInfo.environment
        let instructions = PolishPrompt.instructions(style: .casual, script: .latin)
        if env["VOICETYPE_KEEP_WARM"] != "0" { polisher.keepWarm(instructions: instructions) } // as the app does while you speak
        var lastWarm = Date()
        let decodeQ = DispatchQueue(label: "decode")
        let lock = NSLock()
        nonisolated(unsafe) var split = DictationParts()
        if let s = env["VOICETYPE_PART_SECONDS"].flatMap(Int.init) { split.minSamples = s * sampleRate }
        nonisolated(unsafe) var tasks: [Task<CleanupResult, Never>] = []
        nonisolated(unsafe) var lastDecode = 0.0
        var decodes = 0
        let settings = settings()
        let decode: ([Float], [Segment], Int, String?) -> String = { piece, segs, speechMs, prompt in
            let d0 = Date()
            let chunks = DecodePlan.chunks(samples: piece, segments: segs, whisper: true, language: spec.language, tokenBudget: false)
            let raw = HallucinationFilter.clean(chunks.map { rec.transcribeDictation($0, prompt: prompt, language: spec.language, shortWindow: ProcessInfo.processInfo.environment["VOICETYPE_SHORT"] != "0") }.joined(separator: " "), speechMillis: speechMs)
            lastDecode = Date().timeIntervalSince(d0)
            return raw
        }
        let start = Date()
        let step = 2048
        var fed = 0
        var segsSeen: [Segment] = []
        while fed < samples.count {
            let end = min(fed + step, samples.count)
            let wait = Double(end) / Double(sampleRate) / speed - Date().timeIntervalSince(start)
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            if env["VOICETYPE_KEEP_WARM"] != "0", Date().timeIntervalSince(lastWarm) >= 1 { polisher.keepWarm(instructions: instructions); lastWarm = Date() }
            v.accept(Array(samples[fed..<end]))
            fed = end
            for seg in v.drain() {
                segsSeen.append(seg)
                lock.lock(); let part = split.segmentFinished(seg, recorded: fed); lock.unlock()
                guard let part else { continue }
                let piece = Array(samples[part.range.clamped(to: 0..<fed)])
                let speechMs = part.segments.reduce(0) { $0 + $1.length } * 1000 / sampleRate
                decodes += 1
                decodeQ.async {
                    let raw = decode(piece, part.segments, speechMs, nil)
                    lock.lock()
                    if let text = split.decoded(raw) {
                        let lineBreak = tasks.isEmpty ? nil : DictationParts.leadingBreak(text)
                        tasks.append(Task.detached { await pipeline.process(text, settings).after(lineBreak) })
                    }
                    lock.unlock()
                }
            }
        }
        // Release.
        let t0 = Date()
        v.flush()
        segsSeen += v.drain()
        let speechMs = segsSeen.reduce(0) { $0 + $1.length } * 1000 / sampleRate
        nonisolated(unsafe) var tailDecode = 0.0
        decodeQ.sync {
            let from = min(split.decodedUpTo, samples.count)
            let restSegs = DictationParts.relative(segsSeen, to: from..<samples.count)
            let raw = restSegs.isEmpty ? "" : decode(Array(samples[from...]), restSegs, speechMs, nil)
            tailDecode = restSegs.isEmpty ? 0 : lastDecode
            let rest = split.finish(raw)
            if !rest.isEmpty {
                let lineBreak = tasks.isEmpty ? nil : DictationParts.leadingBreak(rest)
                tasks.append(Task.detached { await pipeline.process(rest, settings).after(lineBreak) })
            }
        }
        let p0 = Date()
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var results: [CleanupResult] = []
        let all = tasks
        Task.detached { for t in all { results.append(await t.value) }; sem.signal() }
        sem.wait()
        let joined = CleanupResult.joined(results, separator: " ")
        var row = Row()
        row.wait = Date().timeIntervalSince(t0)
        row.decodeAfter = tailDecode; row.polishAfter = Date().timeIntervalSince(p0)
        row.text = joined.text
        row.raw = joined.raw
        row.parts = decodes + 1
        row.fallback = joined.fallbackReason ?? ""
        return row
    }
}
