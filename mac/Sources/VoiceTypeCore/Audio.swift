import Foundation

public let sampleRate = 16_000

public struct Segment: Sendable, Equatable {
    public let start: Int
    public let length: Int
    public init(start: Int, length: Int) { self.start = start; self.length = length }
    public var end: Int { start + length }
}

/// VAD segments -> decode chunks (merged when close, silence skipped, each <= 25 s). Same as Android.
public enum AudioChunker {
    public static let pad = sampleRate / 4
    public static let maxChunk = sampleRate * 25
    static let maxMergeGap = sampleRate * 3

    public static func plan(total: Int, segments: [Segment]?, maxChunk: Int = maxChunk) -> [Range<Int>] {
        guard total > 0 else { return [] }
        guard let segments else { return split(0..<total, maxChunk) }
        let padded = segments.sorted { $0.start < $1.start }
            .map { max(0, $0.start - pad)..<min(total, $0.end + pad) }
            .filter { !$0.isEmpty }
        var merged: [Range<Int>] = []
        for r in padded {
            if let last = merged.last, r.lowerBound - last.upperBound < maxMergeGap, r.upperBound - last.lowerBound <= maxChunk {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                merged.append(r)
            }
        }
        return merged.flatMap { split($0, maxChunk) }
    }

    static func split(_ r: Range<Int>, _ maxLen: Int) -> [Range<Int>] {
        stride(from: r.lowerBound, to: r.upperBound, by: maxLen).map { $0..<min($0 + maxLen, r.upperBound) }
    }
}

/// Works around sherpa-onnx's Whisper decoder budget of 6 output tokens per second of input
/// ("assume at most 6 tokens per second"). Devanagari needs ~3x that, so Hindi transcripts were
/// cut off mid-sentence. Fix: keep Hindi/auto chunks <= 8 s and append silence (zeros, exactly what
/// Whisper itself pads with) so the budget covers ~21 tokens per second of real speech.
public enum WhisperBudget {
    public static let tokensPerSecondNeeded = 21.0
    public static let sherpaTokensPerSecond = 6.0
    public static let maxPaddedSeconds = 29.0
    /// Longest real-speech chunk that still gets the full budget inside Whisper's 30 s window.
    public static let maxChunkSamples = sampleRate * 8

    public static func needsPadding(whisper: Bool, language: String) -> Bool { whisper && language != "en" }

    public static func paddedLength(_ count: Int) -> Int {
        let wanted = Double(count) * tokensPerSecondNeeded / sherpaTokensPerSecond
        let capped = min(wanted, maxPaddedSeconds * Double(sampleRate))
        return max(count, Int(capped))
    }

    public static func pad(_ chunk: [Float]) -> [Float] {
        let n = paddedLength(chunk.count)
        return n > chunk.count ? chunk + [Float](repeating: 0, count: n - chunk.count) : chunk
    }
}

/// Plans decode chunks for an utterance; shared by live dictation and the self-test.
public enum DecodePlan {
    /// `tokenBudget`: apply the sherpa-onnx Whisper workaround above. whisper.cpp has no such cap
    /// (it seeks through each 30 s window by timestamps), so it gets plain <= 25 s chunks.
    public static func chunks(samples: [Float], segments: [Segment]?, whisper: Bool, language: String, tokenBudget: Bool = true) -> [[Float]] {
        let padding = tokenBudget && WhisperBudget.needsPadding(whisper: whisper, language: language)
        let maxChunk = padding ? WhisperBudget.maxChunkSamples : AudioChunker.maxChunk
        return AudioChunker.plan(total: samples.count, segments: segments, maxChunk: maxChunk).map { r in
            let c = Array(samples[r])
            return padding ? WhisperBudget.pad(c) : c
        }
    }
}

/// Drops Whisper's classic near-silence hallucinations.
public enum HallucinationFilter {
    static let tags = Rx("\\[[^\\]]*]|\\((?:[^)]*(?:music|applause|laughter|silence|noise|blank)[^)]*)\\)|[♪♫]+", ignoreCase: true)
    static let implausible: Set<String> = ["thanks for watching", "thank you for watching", "please subscribe", "subscribe", "like and subscribe", "you"]
    static let needsRealSpeech: Set<String> = ["thank you", "thanks", "thank you very much", "धन्यवाद", "शुक्रिया"]

    /// Collapses decoder loops: the same word or 2-3 word phrase repeated 4+ times in a row.
    public static func collapseRepeats(_ text: String) -> String {
        var t = text
        for n in [3, 2, 1] {
            let unit = Array(repeating: "\\S+", count: n).joined(separator: "\\s+")
            t = Rx("(?<!\\S)(\(unit))(?:\\s+\\1){3,}(?!\\S)").replace(t, "$1")
        }
        return t
    }

    public static func clean(_ text: String, speechMillis: Int) -> String {
        let stripped = collapseRepeats(Rx("\\s+").replace(tags.replace(text, " "), " ").trimmingCharacters(in: .whitespaces))
        let key = stripped.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        if speechMillis < 1200 && implausible.contains(key) { return "" }
        if speechMillis < 300 && needsRealSpeech.contains(key) { return "" }
        return stripped
    }
}

/// Model files, identical layout to the Android app (and the `models/` folder next to it).
public enum ModelSlot: String, CaseIterable, Sendable {
    case vad, moonshine, whisper

    public var title: String {
        switch self {
        case .vad: return "Silero VAD (auto-stop)"
        case .moonshine: return "Fast English (Moonshine, optional)"
        case .whisper: return "Speech model (Whisper: English + Hindi)"
        }
    }
}

/// Model files VoiceType knows by name: the one-click download, and checksums so an incomplete or
/// tampered download is refused at import.
public enum KnownModels {
    public struct Download: Sendable {
        public let fileName: String
        public let bytes: Int64
        public let sha256: String
        public let url: URL
        public var sizeText: String { "\(bytes / 1_000_000) MB" }
    }

    /// The default speech model: Whisper large-v3-turbo for whisper.cpp (English + Hindi, GPU).
    /// Served from this project's `models-v1` GitHub release, which app releases never replace (the
    /// Homebrew `voicetype-model` cask uses the same file). Size and SHA-256 are checked at import.
    public static let recommended = Download(
        fileName: "ggml-large-v3-turbo-q5_0.bin", bytes: 574_041_195,
        sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2",
        url: URL(string: "https://github.com/CurlyRishabh/VoiceType/releases/download/models-v1/ggml-large-v3-turbo-q5_0.bin")!)

    /// The official whisper.cpp model files, by name.
    public static let whisperCpp: [String: (bytes: Int64, sha256: String)] = [
        "ggml-large-v3-turbo-q5_0.bin": (574_041_195, "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2"),
        "ggml-large-v3-turbo-q8_0.bin": (874_188_075, "317eb69c11673c9de1e1f0d459b253999804ec71ac4c23c17ecf5fbe24e259a1"),
        "ggml-large-v3-turbo.bin": (1_624_555_275, "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69"),
        "ggml-small.bin": (487_601_967, "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b"),
        "ggml-small-q5_1.bin": (190_085_487, "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb"),
    ]

    /// False for a known model file of the wrong size (a cut-off download); unknown files pass.
    public static func hasExpectedSize(fileName: String, bytes: Int64) -> Bool {
        whisperCpp[fileName].map { $0.bytes == bytes } ?? true
    }

    /// nil when the file is fine (or unknown); otherwise why it's rejected. `hash` is called only if the size matches.
    public static func problem(fileName: String, bytes: Int64, hash: () -> String?) -> String? {
        guard let known = whisperCpp[fileName] else { return nil }
        if bytes != known.bytes {
            return "\(fileName) is incomplete (\(bytes / 1_000_000) of \(known.bytes / 1_000_000) MB). Let the download finish, or download it again."
        }
        if hash() != known.sha256 { return "\(fileName) is damaged (checksum mismatch). Download it again." }
        return nil
    }
}

public struct SpeechFiles: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case moonshineV1(preprocessor: String, encoder: String, uncached: String, cached: String)
        case moonshineV2(encoder: String, merged: String)
        case whisper(encoder: String, decoder: String)
    }
    public let kind: Kind
    public let tokens: String
}

public enum ModelLayout {
    public static func files(_ dir: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { !$0.hasDirectoryPath && !$0.lastPathComponent.hasPrefix(".") }
    }

    static func preferInt8(_ c: [URL]) -> URL? { c.first { $0.lastPathComponent.contains("int8") } ?? c.first }

    public static func moonshine(_ dir: URL) -> SpeechFiles? {
        let f = files(dir)
        func named(_ p: String) -> [URL] { f.filter { $0.lastPathComponent.hasPrefix(p) } }
        guard let tokens = f.first(where: { $0.lastPathComponent == "tokens.txt" }) else { return nil }
        if let e = named("encoder_model").first, let d = named("decoder_model_merged").first {
            return SpeechFiles(kind: .moonshineV2(encoder: e.path, merged: d.path), tokens: tokens.path)
        }
        guard let p = named("preprocess").first, let e = preferInt8(named("encode")),
              let u = preferInt8(named("uncached_decode")), let c = preferInt8(named("cached_decode")) else { return nil }
        return SpeechFiles(kind: .moonshineV1(preprocessor: p.path, encoder: e.path, uncached: u.path, cached: c.path), tokens: tokens.path)
    }

    public static func whisper(_ dir: URL) -> SpeechFiles? {
        let f = files(dir)
        guard let e = preferInt8(f.filter { $0.lastPathComponent.contains("encoder") && $0.pathExtension == "onnx" }),
              let d = preferInt8(f.filter { $0.lastPathComponent.contains("decoder") && $0.pathExtension == "onnx" }),
              let t = f.first(where: { $0.lastPathComponent.hasSuffix("tokens.txt") }) else { return nil }
        return SpeechFiles(kind: .whisper(encoder: e.path, decoder: d.path), tokens: t.path)
    }

    /// A whisper.cpp model (`ggml-*.bin`, Mac only) in the whisper folder. When present it is used
    /// instead of the sherpa-onnx Whisper files. Several: prefer a turbo model, then by name.
    public static func whisperCpp(_ dir: URL, checkSize: Bool = false) -> URL? {
        let c = files(dir).filter { file in
            guard accepts(.whisper, file.lastPathComponent), file.pathExtension.lowercased() == "bin" else { return false }
            guard checkSize else { return true }
            let bytes = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            return bytes > 0 && KnownModels.hasExpectedSize(fileName: file.lastPathComponent.lowercased(), bytes: bytes)
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        return c.first { $0.lastPathComponent.contains("turbo") } ?? c.first
    }

    /// "ggml-large-v3-turbo-q5_0.bin" -> "large-v3-turbo-q5_0".
    public static func whisperCppName(_ url: URL) -> String {
        let n = url.deletingPathExtension().lastPathComponent
        return n.hasPrefix("ggml-") ? String(n.dropFirst(5)) : n
    }

    public static func vad(_ dir: URL) -> URL? { files(dir).first { $0.pathExtension == "onnx" } }

    public static func isComplete(_ root: URL, _ slot: ModelSlot) -> Bool {
        let d = root.appendingPathComponent(slot.rawValue)
        switch slot {
        case .vad: return vad(d) != nil
        case .moonshine: return moonshine(d) != nil
        case .whisper: return whisper(d) != nil || whisperCpp(d) != nil
        }
    }

    public static func accepts(_ slot: ModelSlot, _ name: String) -> Bool {
        guard !name.hasPrefix(".") else { return false }
        let n = name.lowercased()
        switch slot {
        case .vad: return n.hasSuffix(".onnx")
        case .moonshine: return n.hasSuffix(".onnx") || n.hasSuffix(".ort") || n == "tokens.txt"
        case .whisper: return n.hasSuffix(".onnx") || n.hasSuffix("tokens.txt") || (n.hasPrefix("ggml-") && n.hasSuffix(".bin"))
        }
    }
}

/// The user's vocabulary as a Whisper initial prompt, so names like "Cassie QC agent" are
/// recognised directly instead of being fixed up afterwards.
public enum WhisperPrompt {
    /// Whisper reads at most ~224 prompt tokens; ~600 characters of names stays well inside that.
    public static let maxCharacters = 600

    /// Comma-separated glossary of the spellings the user wants ("Cassie QC agent, ChargeBee.").
    public static func build(_ terms: [String]) -> String? { build(terms, extra: []) }

    /// Names from the screen at most this many characters of the prompt.
    public static let extraCharacters = 250

    /// The Dictionary's spellings (`terms`) and names from the screen (`extra`, at most
    /// `extraCharacters`). The names go first: Whisper keeps the end of a long prompt, so the
    /// Dictionary is what survives if it's cut.
    public static func build(_ terms: [String], extra: [String]) -> String? { build(terms, extra: extra, budget: maxCharacters) }

    /// Hinglish style for meetings in "English + Hindi": Whisper told the speech is English, with
    /// Hindi in Latin script as the text before it. It then writes Hindi as Hinglish ("Haan bol
    /// bhai, screen share dikh raha hai") and English as English, instead of translating Hindi to
    /// English (English alone) or writing English words in Hindi spelling ("skreen shet", Hindi
    /// detected per chunk, then Devanagari → Latin). Measured on a real Hindi-English huddle.
    public static let hinglish = "Haan bhai, main bol raha tha ki ye issue kal tak fix ho jayega. Tu screen share kar de, main check karta hoon. Theek hai, phir call karte hain."

    /// The meeting prompt: the Dictionary's spellings, then the Hinglish style when `hinglish`
    /// (last: Whisper follows the text just before the speech most). `people`: the names on the call.
    public static func meeting(_ terms: [String], people: [String] = [], hinglish: Bool) -> String? {
        guard hinglish else { return build(terms, extra: people) }
        return (build(terms, extra: people, budget: maxCharacters - Self.hinglish.count - 1).map { $0 + " " } ?? "") + Self.hinglish
    }

    static func build(_ terms: [String], extra: [String], budget maxCharacters: Int) -> String? {
        var seen = Set<String>()
        func take(_ list: [String], budget: Int) -> [String] {
            var out: [String] = [], length = 0
            for t in list {
                let s = t.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !s.isEmpty, seen.insert(s.lowercased()).inserted else { continue }
                if length + s.count + 2 > budget { break }
                out.append(s)
                length += s.count + 2
            }
            return out
        }
        let dictionary = take(terms, budget: maxCharacters)
        let used = dictionary.reduce(0) { $0 + $1.count + 2 }
        let names = take(extra, budget: min(extraCharacters, maxCharacters - used))
        let all = names + dictionary
        return all.isEmpty ? nil : all.joined(separator: ", ") + "."
    }

    /// Decoded again without the prompt (a suspected echo), it says the same thing, spelling aside:
    /// the first decode was real speech, e.g. two names from the screen ("Dessi Tsvetkova" /
    /// "Desi Svetkova"), and keeps the prompt's spellings. An echo decodes to something else, or nothing.
    public static func sameSpeech(_ prompted: String, _ plain: String) -> Bool {
        let x = Array(normalize(prompted).filter { $0 != " " }), y = Array(normalize(plain).filter { $0 != " " })
        guard !x.isEmpty, !y.isEmpty else { return false }
        return Double(ASRMetrics.editDistance(x, y)) <= 0.4 * Double(max(x.count, y.count))
    }

    /// Whisper can "read back" its prompt when there is little real speech. Treat output made only of
    /// glossary terms (at least two of them) as that echo. A single term on its own is kept: saying
    /// just "Cassie QC agent" is a real dictation.
    public static func isEcho(_ text: String, prompt: String) -> Bool {
        var prompt = prompt
        if let r = prompt.range(of: hinglish) {
            // Read back from the Hinglish style (a few of its words in a row), or from the glossary.
            // 7+ words: shorter lines of the style ("theek hai, phir call karte hain") are also said for real.
            // Also when it trails off into something else ("Haan bhai, main bol raha tha ki ye issue kal tak ba ba"):
            // 9+ words of it in a row, as "haan bhai, main bol raha tha ki ye" can start a real sentence.
            let said = HallucinationFilter.collapseRepeats(normalize(text)).split(separator: " ")
            let run = max(7, min(9, said.count), Int((0.7 * Double(said.count)).rounded(.up))), style = " \(normalize(hinglish)) "
            if said.count >= run, (0...(said.count - run)).contains(where: { style.contains(" \(said[$0..<($0 + run)].joined(separator: " ")) ") }) { return true }
            prompt.removeSubrange(r)
        }
        let terms = prompt.split(separator: ",").map { normalize(String($0)) }.filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }
        var rest = " " + normalize(text) + " "
        var hits = 0
        for term in terms {
            while let r = rest.range(of: " \(term) ") {
                rest.replaceSubrange(r, with: " ")
                hits += 1
            }
        }
        if hits >= 2 && rest.trimmingCharacters(in: .whitespaces).isEmpty { return true }
        // Whisper also drops parts of terms ("QC" from "Cassy QC"): output made only of glossary
        // words, from at least two different terms, is the same echo.
        let words = normalize(text).split(separator: " ").map(String.init)
        let termWords = terms.map { Set($0.split(separator: " ").map(String.init)) }
        let fromGlossary = words.allSatisfy { w in termWords.contains { $0.contains(w) } }
        return !words.isEmpty && fromGlossary && termWords.filter { !$0.isDisjoint(with: words) }.count >= 2
    }

    static func normalize(_ s: String) -> String {
        let kept = s.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }
}

/// The one place speech models live: `~/Library/Application Support/VoiceType/Models`, outside the
/// app's sandbox container. Homebrew's `voicetype-model` cask installs there, Import copies there,
/// and replacing or updating the app never touches it. (Readable through a sandbox exception for
/// that folder only; the app still has no network access.)
public enum SharedModels {
    /// `data`: `AppIdentity.dataFolder`.
    public static func folder(in data: URL) -> URL {
        data.appendingPathComponent("Models", isDirectory: true)
    }

    /// Same folder? (APFS is usually case-insensitive: ".../models" and ".../Models" are one place.)
    public static func isSameFolder(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            == b.standardizedFileURL.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}

/// Splits a long dictation into parts that are transcribed and cleaned up while you keep talking, so
/// little is left to do when you stop. A part is at least `minSamples` of audio and ends at a pause.
/// Its text is cleaned up (polished) up to its last full stop; the unfinished sentence waits for the
/// next part, so polish never sees half a sentence.
public struct DictationParts: Sendable {
    public var minSamples = sampleRate * 6
    public private(set) var decodedUpTo = 0
    private var segments: [Segment] = []
    private var held = ""

    public init() {}

    /// A finished VAD segment. Returns the audio to decode now, with its speech segments (relative to
    /// the range), if enough is waiting. After a pause the padding after the segment is already
    /// recorded. When the VAD cut long speech (8 s), up to `pad` of it is in neither part: measured on
    /// 40 real dictations, keeping it (in this part or the next) gave more word errors (677 → 701 and
    /// 693, one invented sentence), as the piece is part of a word.
    public mutating func segmentFinished(_ seg: Segment) -> (range: Range<Int>, segments: [Segment])? {
        segments.append(seg)
        guard seg.end - decodedUpTo >= minSamples else { return nil }
        let r = decodedUpTo..<(seg.end + AudioChunker.pad)
        decodedUpTo = r.upperBound
        return (r, Self.relative(segments, to: r))
    }

    /// Segments clipped to `r`, relative to its start.
    public static func relative(_ segs: [Segment], to r: Range<Int>) -> [Segment] {
        segs.compactMap { s in
            let a = max(s.start, r.lowerBound), b = min(s.end, r.upperBound)
            return b > a ? Segment(start: a - r.lowerBound, length: b - a) : nil
        }
    }

    /// A decoded part. Returns the text to clean up now: what is held, up to the last full stop.
    public mutating func decoded(_ text: String) -> String? {
        guard !text.isEmpty else { return nil }
        held = [held, text].filter { !$0.isEmpty }.joined(separator: " ")
        guard var cut = Self.lastSentenceEnd(held) else { return nil }
        // A last sentence that is only "new paragraph" goes with the next part, where `leadingBreak`
        // keeps it (at the end of this part the clean-up would drop it).
        while Self.lineBreak(held[Self.sentenceStart(held, before: cut)..<cut]) != nil {
            let start = Self.sentenceStart(held, before: cut)
            if start == held.startIndex { return nil }
            cut = start
        }
        let done = String(held[..<cut]).trimmingCharacters(in: .whitespaces)
        held = String(held[cut...]).trimmingCharacters(in: .whitespaces)
        return done.isEmpty ? nil : done
    }

    /// When you stop: the held text and the rest.
    public mutating func finish(_ tail: String) -> String {
        defer { held = "" }
        return [held, tail].filter { !$0.isEmpty }.joined(separator: " ")
    }

    static let enders: Set<Character> = [".", "?", "!", "।", "…"]
    static let closers: Set<Character> = ["\"", "'", "”", "’", ")"]
    /// A full stop after these is not a sentence end ("Dr. Smith", "e.g. a cache", "J. Doe").
    static let abbreviations: Set<String> = ["dr", "mr", "mrs", "ms", "prof", "st", "jr", "sr", "vs", "etc", "e.g", "i.e", "no", "approx"]

    /// A part that starts with "new paragraph" or "new line": the break the clean-up would drop at the
    /// start of a text, to put back between this part and the one before.
    public static func leadingBreak(_ text: String) -> String? {
        var t = text.lowercased().trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ",")))
        // Fillers before it: "Um, new paragraph".
        while let filler = ["um", "uh", "umm", "hmm", "so", "okay", "ok"].first(where: { t.hasPrefix($0 + ",") || t.hasPrefix($0 + " ") }) {
            t = String(t.dropFirst(filler.count)).trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ",")))
        }
        // The whole command only (a word end after it), as RuleCleaner reads it: "new lines were added" is prose.
        func starts(_ command: String) -> Bool {
            guard t.hasPrefix(command) else { return false }
            let next = t.dropFirst(command.count).first
            return next.map { !$0.isLetter && !$0.isNumber } ?? true
        }
        if ["new paragraph", "next paragraph", "naya paragraph", "nayaa paragraph", "नया पैराग्राफ"].contains(where: starts) { return "\n\n" }
        if ["new line", "newline", "next line", "nayi line", "nai line", "nyi line", "नई लाइन"].contains(where: starts) { return "\n" }
        return nil
    }

    /// Where the sentence ending at `end` starts: just after the sentence end before it, or the start.
    static func sentenceStart(_ s: String, before end: String.Index) -> String.Index {
        let head = String(s[..<end].dropLast())
        guard let i = lastSentenceEnd(head) else { return s.startIndex }
        return s.index(s.startIndex, offsetBy: head.distance(from: head.startIndex, to: i))
    }

    /// The break a sentence that is only a layout command asks for ("New paragraph."), else nil.
    static func lineBreak(_ sentence: Substring) -> String? {
        let t = sentence.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
        guard let b = leadingBreak(t) else { return nil }
        let words = t.split(whereSeparator: \.isWhitespace).filter { !["um", "uh", "so", "okay", "ok"].contains($0.lowercased().trimmingCharacters(in: .punctuationCharacters)) }
        return words.count <= 2 ? b : nil
    }

    /// Just after the last sentence end (with any closing quote) that a space or the end follows.
    static func lastSentenceEnd(_ s: String) -> String.Index? {
        var i = s.endIndex
        while i > s.startIndex {
            let j = s.index(before: i)
            if s[j] == ".", isAbbreviation(before: j, in: s) {
                i = j
                continue
            }
            if enders.contains(s[j]) {
                var end = i
                while end < s.endIndex, closers.contains(s[end]) { end = s.index(after: end) }
                if end == s.endIndex || s[end] == " " { return end }
            }
            i = j
        }
        return nil
    }

    /// The word before the full stop at `dot` is an abbreviation or a single letter (an initial).
    static func isAbbreviation(before dot: String.Index, in s: String) -> Bool {
        let start = s[..<dot].lastIndex(where: { $0 == " " || $0 == "\n" }).map(s.index(after:)) ?? s.startIndex
        let word = s[start..<dot].lowercased()
        return (word.count == 1 && word.first?.isLetter == true) || abbreviations.contains(word)
    }
}
