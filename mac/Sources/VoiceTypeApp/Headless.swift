import AppKit
import AVFoundation
import Foundation
import VoiceTypeCore

/// Command-line modes of the (unsandboxed, dev) binary: --selftest, --bench and --meeting.
enum Headless {
    /// Any file Core Audio reads (wav, flac, mp3, m4a) -> 16 kHz mono Float32.
    static func loadSamples(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 1, interleaved: false)!
        guard file.length > 0 else { return [] }
        let src = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: src)
        let conv = AVAudioConverter(from: file.processingFormat, to: fmt)!
        let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(Double(file.length) * Double(sampleRate) / file.processingFormat.sampleRate) + 64)!
        var fed = false
        conv.convert(to: out, error: nil) { _, st in
            if fed { st.pointee = .endOfStream; return nil }
            fed = true; st.pointee = .haveData; return src
        }
        return Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
    }

    /// Silero VAD over a whole clip, exactly like live dictation (nil when no VAD model).
    static func segments(_ samples: [Float], roots: ModelRoots) -> [Segment]? {
        guard let url = roots.vad, let vad = SherpaVAD(model: url) else { return nil }
        vad.accept(samples); vad.flush()
        return vad.drain()
    }

    static func prompt() -> String? {
        ProcessInfo.processInfo.environment["VOICETYPE_PROMPT"].flatMap { WhisperPrompt.build($0.components(separatedBy: ",")) }
    }

    /// Speech -> text the way the app does it (VAD, chunking, decode, hallucination filter), minus clean-up.
    static func recognize(_ samples: [Float], with rec: SpeechRecognizing, roots: ModelRoots, prompt: String?) -> String {
        let spec = rec.spec
        let cpp = Recognizers.whisperCppModel(spec, roots: roots) != nil
        let chunks = DecodePlan.chunks(samples: samples, segments: segments(samples, roots: roots),
                                       whisper: spec.kind == .hindiEnglish, language: spec.language, tokenBudget: !cpp)
        return HallucinationFilter.clean(chunks.map { rec.transcribeDictation($0, prompt: prompt, language: spec.language, shortWindow: !spec.translating) }
            .joined(separator: " "), speechMillis: 5000)
    }

    /// `--translate` (type Hindi as English, like the app's Translate to English switch) can go
    /// anywhere on the command line; everything else is positional.
    static func split(_ args: [String]) -> (positional: [String], translate: Bool, script: OutputScript) {
        (args.filter { !$0.hasPrefix("--") || $0 == args[1] }, args.contains("--translate"),
         args.contains("--devanagari") ? .devanagari : .latin)
    }

    static func spec(engine: String, language: String, translate: Bool = false) -> EngineSpec {
        AppSettings.translatingSpec(language, translate: translate)
            ?? EngineSpec(kind: engine == "moonshine" ? .fastEnglish : .hindiEnglish, language: language == "auto" ? "" : language)
    }

    /// VoiceType --selftest <modelsDir> <audio> [en|hi|auto] [whisper|moonshine] [--translate] [--devanagari]
    /// One clip through the app's own steps: VAD, chunking, decode, hallucination filter, clean-up rules
    /// (no AI polish). Prints RAW (the speech model) and CLEANED (what the app would type).
    static func selftest(_ all: [String]) -> Never {
        let (args, translate, script) = split(all)
        let models = ModelRoots(user: URL(fileURLWithPath: args[2]))
        let lang = args.count > 4 ? args[4] : "en"
        let engine = args.count > 5 ? args[5] : (lang == "en" ? "moonshine" : "whisper")
        do {
            let samples = try loadSamples(URL(fileURLWithPath: args[3]))
            let spec = spec(engine: engine, language: lang, translate: translate)
            let prompt = prompt()
            let t0 = Date()
            let rec = try Recognizers.make(spec, roots: models)
            let load = Date().timeIntervalSince(t0)
            let t1 = Date()
            let raw = recognize(samples, with: rec, roots: models, prompt: prompt)
            let decode = Date().timeIntervalSince(t1)
            let audio = Double(samples.count) / Double(sampleRate)
            var settings = CleanupSettings()
            settings.script = script
            let typed = RuleCleaner().clean(script == .latin ? Transliterator.toLatin(raw) : raw, settings.options)
            print("threads=\(spec.threads)")
            print("model=\(rec.name) prompt=\(prompt ?? "-")")
            print("engine=\(engine) lang=\(lang) translate=\(translate) audio=\(String(format: "%.2f", audio))s")
            print("load=\(String(format: "%.2f", load))s decode=\(String(format: "%.2f", decode))s RTF=\(String(format: "%.3f", decode / max(audio, 0.001)))")
            print("RAW:     \(raw)")
            print("CLEANED: \(typed)")
        } catch {
            print("SELFTEST FAILED: \(error.localizedDescription)")
            exit(1)
        }
        exit(0) // after the model is freed: whisper.cpp's Metal backend aborts if one is still loaded at exit
    }

    /// VoiceType --bench <manifest.tsv> <modelsDir> <en|hi|auto> <moonshine|whisper> <out.tsv> [--translate]
    /// Manifest: one "audio path<TAB>reference transcript" per line (English references with
    /// --translate). Writes one result row per clip and prints a SUMMARY line with corpus WER / CER
    /// and real-time factor.
    static func bench(_ all: [String]) -> Never {
        let (args, translate, _) = split(all)
        guard args.count >= 7 else {
            print("usage: VoiceType --bench <manifest.tsv> <modelsDir> <en|hi|auto> <moonshine|whisper> <out.tsv> [--translate]")
            exit(2)
        }
        let manifest = URL(fileURLWithPath: args[2]), models = ModelRoots(user: URL(fileURLWithPath: args[3]))
        let language = args[4], engine = args[5], outURL = URL(fileURLWithPath: args[6])
        let metricLang = translate ? "en" : language == "auto" ? "hi" : language
        do {
            let lines = try String(contentsOf: manifest, encoding: .utf8).split(separator: "\n").map(String.init).filter { !$0.isEmpty }
            let spec = spec(engine: engine, language: language, translate: translate)
            let t0 = Date()
            let rec = try Recognizers.make(spec, roots: models)
            let load = Date().timeIntervalSince(t0)
            let prompt = prompt()
            var wer = ASRMetrics.Score(), cer = ASRMetrics.Score()
            var audioSec = 0.0, decodeSec = 0.0
            var rows = ["id\taudio_s\tdecode_s\tword_errors\tref_words\tchar_errors\tref_chars\treference\thypothesis"]
            for (i, line) in lines.enumerated() {
                let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                let url = URL(fileURLWithPath: parts[0]), reference = parts[1]
                let samples = try loadSamples(url)
                let start = Date()
                let hypothesis = recognize(samples, with: rec, roots: models, prompt: prompt)
                let took = Date().timeIntervalSince(start)
                let secs = Double(samples.count) / Double(sampleRate)
                let w = ASRMetrics.wer(reference: reference, hypothesis: hypothesis, language: metricLang)
                let c = ASRMetrics.cer(reference: reference, hypothesis: hypothesis, language: metricLang)
                wer = wer + w; cer = cer + c; audioSec += secs; decodeSec += took
                let clean: (String) -> String = { $0.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }
                rows.append([url.deletingPathExtension().lastPathComponent, String(format: "%.2f", secs), String(format: "%.3f", took),
                             "\(w.errors)", "\(w.refCount)", "\(c.errors)", "\(c.refCount)", clean(reference), clean(hypothesis)].joined(separator: "\t"))
                if (i + 1) % 10 == 0 || i + 1 == lines.count {
                    FileHandle.standardError.write(Data(String(format: "  %@: %d/%d clips, WER so far %.1f%%\n", rec.name, i + 1, lines.count, wer.rate * 100).utf8))
                }
            }
            try (rows.joined(separator: "\n") + "\n").write(to: outURL, atomically: true, encoding: .utf8)
            print(String(format: "SUMMARY\tengine=%@\tlang=%@%@\tclips=%d\taudio=%.0fs\tdecode=%.1fs\tRTF=%.3f\tload=%.1fs\tWER=%.2f\tCER=%.2f\tprompt=%@",
                         rec.name, language, translate ? "+translate" : "", rows.count - 1, audioSec, decodeSec, decodeSec / max(audioSec, 0.001), load,
                         wer.rate * 100, cer.rate * 100, prompt == nil ? "no" : "yes"))
        } catch {
            print("BENCH FAILED: \(error.localizedDescription)")
            exit(1)
        }
        exit(0) // after the model is freed (see selftest)
    }

    /// Silero VAD for headless runs: the models folder, VOICETYPE_VAD, the app bundle, or vendor/ (a source checkout).
    static func vadModel(_ models: URL) -> URL? {
        if let v = ModelLayout.vad(models.appendingPathComponent("vad")) { return v }
        if let env = ProcessInfo.processInfo.environment["VOICETYPE_VAD"], FileManager.default.fileExists(atPath: env) { return URL(fileURLWithPath: env) }
        if let b = Bundle.main.resourceURL.flatMap({ ModelLayout.vad($0.appendingPathComponent("models/vad")) }) { return b }
        let vendor = URL(fileURLWithPath: "vendor/silero_vad.onnx")
        return FileManager.default.fileExists(atPath: vendor.path) ? vendor : nil
    }

    /// VoiceType --meeting <mic.wav> <system.wav> [modelsDir] [en|hi|auto] [--out <dir>] [--speed <x>]
    ///                     [--no-echo-filter] [--devanagari] [--detect]
    /// The whole meeting pipeline on two recordings, exactly as the app runs it: WAVs written as they
    /// "record", VAD per channel, live chunks decoded one at a time through SpeechHost, per-chunk
    /// filters, meeting clean-up, echo de-dup, merge, transcript.md/json and meeting.json. The audio is
    /// fed as fast as possible, or at `--speed` x real time to see how much is left after "Stop".
    /// Prints transcript.md and a MEETING line with timings and the real-time factor.
    static func meeting(_ all: [String]) -> Never {
        var positional: [String] = []
        var out: URL?
        var speed: Double?
        var i = 2
        while i < all.count {
            switch all[i] {
            case "--out" where i + 1 < all.count: out = URL(fileURLWithPath: all[i + 1]); i += 1
            case "--speed" where i + 1 < all.count: speed = Double(all[i + 1]); i += 1
            case let a where a.hasPrefix("--"): break
            default: positional.append(all[i])
            }
            i += 1
        }
        guard positional.count >= 2 else {
            print("usage: VoiceType --meeting <mic.wav> <system.wav> [modelsDir] [en|hi|auto] [--out <dir>] [--speed <x>] [--no-echo-filter] [--no-voice-prints] [--devanagari] [--detect]")
            exit(2)
        }
        let hasDirectory = positional.count > 3 || (positional.count == 3 && !["en", "hi", "auto"].contains(positional[2]))
        let models = hasDirectory ? ModelRoots(user: URL(fileURLWithPath: positional[2]))
            : ModelRoots(user: SharedModels.folder(in: ModelStore.dataFolder), bundle: ModelStore.bundled)
        let language = positional.dropFirst(hasDirectory ? 3 : 2).first ?? "en"
        let echo = !all.contains("--no-echo-filter")
        let script: OutputScript = all.contains("--devanagari") ? .devanagari : .latin
        do {
            let mic = try loadSamples(URL(fileURLWithPath: positional[0]))
            let system = try loadSamples(URL(fileURLWithPath: positional[1]))
            guard let vad = vadModel(models.user) else { throw EngineError("No Silero VAD (models/vad, VOICETYPE_VAD or vendor/silero_vad.onnx).") }
            let whisper = models.isReady(.whisper)
            var spec = whisper ? EngineSpec(kind: .hindiEnglish, language: language == "auto" ? "" : language)
                               : EngineSpec(kind: .fastEnglish, language: "en")
            let cpp = Recognizers.whisperCppModel(spec, roots: models) != nil
            // "Both" in Latin script is Hinglish, as in the app (AppSettings.meetingSpec); --detect: per-chunk language.
            let hinglish = cpp && language == "auto" && script == .latin && !all.contains("--detect")
            if hinglish { spec.language = "en" }

            let start = Date()
            let folder = out ?? FileManager.default.temporaryDirectory.appendingPathComponent("VoiceType-meeting-\(Int(start.timeIntervalSince1970))")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var info = MeetingInfo(title: "Test meeting", startedAt: start)
            info.languageSetting = language
            try MeetingFiles.writeInfo(info, to: folder)

            let speech = SpeechHost(roots: models)
            let warm = DispatchSemaphore(value: 0)
            var loadMillis = 0
            speech.transcribeTimed(spec, samples: [Float](repeating: 0, count: sampleRate), prompt: nil) { r in
                if case .success(let t) = r { loadMillis = t.loadMillis }
                warm.signal()
            }
            warm.wait()

            let terms = ProcessInfo.processInfo.environment["VOICETYPE_PROMPT"]?.components(separatedBy: ",") ?? []
            let config = MeetingPipeline.Config(folder: folder, spec: spec, prompt: WhisperPrompt.meeting(terms, hinglish: hinglish), cleanup: MeetingCleanup(script: script),
                                                vadModel: vad, tokenBudget: !cpp && spec.kind == .hindiEnglish, cancelEcho: echo)
            let pipeline = try MeetingPipeline(config: config, speech: speech, startHostTime: nil)
            if speed != nil { // fed in real time: show the live drafts too
                let fedAt = Date()
                pipeline.onDraft = { ch, d in
                    print(String(format: "DRAFT\t%.1fs\t%@\t%@", Date().timeIntervalSince(fedAt), ch.rawValue, d?.text ?? "(cleared)"))
                }
                pipeline.startDrafts()
            }
            let block = sampleRate / 4
            let length = max(mic.count, system.count)
            let fed = Date()
            for at in stride(from: 0, to: length, by: block) {
                for (ch, s) in [(MeetingChannel.me, mic), (.others, system)] where at < s.count {
                    let part = Array(s[at..<min(s.count, at + block)])
                    pipeline.append(ch, part, peak: AudioLevel.peak(part), hostTime: nil)
                }
                if let speed, speed > 0 { Thread.sleep(forTimeInterval: Double(block) / Double(sampleRate) / speed) }
            }
            let stopped = Date()
            let done = DispatchSemaphore(value: 0)
            var outcome: MeetingPipeline.Outcome!
            pipeline.finish { outcome = $0; done.signal() }
            done.wait()
            let finished = MeetingPipeline.write(outcome, info: info, folder: folder, echoFilter: echo, keepAudio: true, stoppedAt: stopped)
            let total = Date().timeIntervalSince(fed)
            let t0 = Date()
            AppSettings.registerDefaults()
            if all.contains("--no-voice-prints") { // as with "Remember voices" off
                AppSettings.d.setVolatileDomain([Key.meetingRememberVoices: false], forName: UserDefaults.argumentDomain)
            }
            let voices = MeetingSpeakers.identify(folder: folder)?.speakers ?? 0
            let speakerSeconds = Date().timeIntervalSince(t0)
            print((try? String(contentsOf: folder.appendingPathComponent(MeetingFiles.transcriptMarkdown), encoding: .utf8)) ?? "(no transcript.md)")
            print(String(format: "SPEAKERS\tvoices=%d\ttime=%.2fs\tmodels=%@", voices, speakerSeconds, MeetingSpeakers.models == nil ? "missing" : "ok"))
            let speechSeconds = outcome.speechSeconds.values.reduce(0, +)
            print(String(format: "MEETING\tengine=%@\tlang=%@\taudio=%.1fs\tspeech=me %.1fs + others %.1fs\tchunks=%d\tdecode=%.2fs\tRTF=%.3f\tspeechRTF=%.3f\ttail=%.2fs\twall=%.2fs\tload=%.2fs\twords=%d\techoRemoved=%d\tdrafts=%d\tdraftDecode=%.2fs\tstatus=%@\tfolder=%@",
                         outcome.engine, language, outcome.durationSeconds, outcome.speechSeconds[.me] ?? 0, outcome.speechSeconds[.others] ?? 0,
                         outcome.chunks, finished.decodeSeconds, finished.rtf ?? 0, finished.decodeSeconds / max(speechSeconds, 0.001),
                         finished.tailSeconds ?? 0, total, Double(loadMillis) / 1000, finished.wordCount, finished.echoLinesRemoved,
                         outcome.draftDecodes, Double(outcome.draftMillis) / 1000, finished.status.rawValue, folder.path))
            speech.releaseAndWait()
        } catch {
            print("MEETING FAILED: \(error.localizedDescription)")
            exit(1)
        }
        exit(0) // after the model is freed (see selftest)
    }

    /// Learning from corrections on a real text field, through the app's own code: reads the focused
    /// field of the frontmost app, pastes `text` with ⌘V, then watches the field with CorrectionWatch
    /// while a script edits it (scripts/test-corrections.sh). Prints FIELD, PASTED, then LEARNED.
    static func corrections(_ all: [String]) -> Never {
        let text = all[2]
        let seconds = all.count > 3 ? Double(all[3]) ?? 30 : 30
        let front = Inserter.frontmostPID().flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName } ?? "?"
        guard let field = Inserter.focusedField() else {
            print("FIELD none in \(front)")
            exit(2)
        }
        print("FIELD \(front) before=\(field.before.count) after=\(field.after.count)")
        guard Inserter.insert(text) == .pasted else {
            print("PASTE copied only (no Accessibility)")
            exit(3)
        }
        print("PASTED")
        fflush(stdout)
        let watch = CorrectionWatch()
        watch.watch(field, typed: text) { result in
            if !result.auto.isEmpty { print("LEARNED " + result.auto.map { "\($0.from)→\($0.to)" }.joined(separator: ", ")) }
            if !result.ask.isEmpty { print("SUGGESTED " + result.ask.map { "\($0.from)→\($0.to)" }.joined(separator: ", ")) }
            if !result.remove.isEmpty { print("REMOVE " + result.remove.map { "\($0.from)→\($0.to)" }.joined(separator: ", ")) }
            exit(0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            print("LEARNED none")
            exit(0)
        }
        dispatchMain()
    }

    /// Mutes the call app's mic as a dictation would, waits, then unmutes (prints each step); `times`
    /// dictations, as far apart as they are long.
    static func muteCall(_ all: [String]) -> Never {
        let seconds = all.count > 2 ? Double(all[2]) ?? 2 : 2
        DictationMute.echo = true
        let mute = DictationMute()
        func dictate(_ times: Int) {
            mute.begin(speakers: false, callMic: true, speakersAfter: 0)
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                mute.end(wait: true)
                guard times > 1 else { exit(0) }
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { dictate(times - 1) }
            }
        }
        dictate(all.count > 3 ? Int(all[3]) ?? 1 : 1)
        dispatchMain()
    }

    /// Who is on the call, muted and talking, read off the call app's window as a recording would. Saves nothing.
    static func callScreen(_ all: [String]) -> Never {
        let seconds = all.count > 2 ? Double(all[2]) ?? 60 : 60
        setvbuf(stdout, nil, _IOLBF, 0)
        AppSettings.registerDefaults()
        let watcher = CallScreenWatcher(startUptime: ProcessInfo.processInfo.systemUptime)
        watcher.onPeople = { people, me in print("PEOPLE\tme=\(me ?? "?")\t\(people.joined(separator: ", "))") }
        watcher.onSighting = { s in
            print(String(format: "%.1fs", s.at), "talking=\(s.names.joined(separator: ", "))", s.muted.map { "muted=\($0.joined(separator: ", "))" } ?? "", separator: "\t")
        }
        watcher.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            watcher.stop()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(0) } // time to put the app's accessibility back
        }
        dispatchMain()
    }
}
