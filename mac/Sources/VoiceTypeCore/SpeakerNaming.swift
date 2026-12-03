import Foundation

// Naming the other people on a call, two ways that need no access beyond this Mac:
// * remembered voices: a voice print (speaker embedding) saved when you name someone, matched in
//   later meetings;
// * the call app's screen: Teams / Slack mark who is speaking; those names are matched to the
//   voices by time.

/// One voice print: a speaker embedding (L2-normalised) from one speaker of one meeting.
public struct VoicePrint: Codable, Equatable, Sendable {
    public var vector: [Float]
    /// "<meeting folder>#<voice>": renaming that speaker again replaces this print.
    public var source: String
    public var added: Date

    public init(vector: [Float], source: String, added: Date) {
        self.vector = VoiceLibrary.normalized(vector); self.source = source; self.added = added
    }
}

/// A person whose voice VoiceType remembers.
public struct KnownVoice: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var prints: [VoicePrint]

    public init(id: UUID = UUID(), name: String, prints: [VoicePrint]) { self.id = id; self.name = name; self.prints = prints }

    public var updated: Date? { prints.map(\.added).max() }
}

/// The remembered voices (voices.json). Stays on this Mac.
public struct VoiceLibrary: Codable, Equatable, Sendable {
    public var version = 1
    public var voices: [KnownVoice] = []

    /// Prints kept per person (the newest): different calls, mics and moods.
    public static let maxPrints = 12
    /// Cosine similarity a speaker needs to get a remembered name, and how far ahead of the next
    /// best person it must be. CAM++ prints of one person on calls are mostly above 0.6, of
    /// different people mostly below 0.35.
    public static let threshold: Float = 0.55
    public static let margin: Float = 0.08

    public init(voices: [KnownVoice] = []) { self.voices = voices }

    enum CodingKeys: String, CodingKey { case version, voices }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? 1
        voices = (try? c.decodeIfPresent([KnownVoice].self, forKey: .voices)) ?? []
    }

    /// Saves `vector` as `name`'s voice (same name, any capitals = same person). A print from the
    /// same source (that speaker of that meeting, named before) moves to the new name.
    public mutating func remember(name: String, vector: [Float], source: String, at date: Date = Date()) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        forget(source: source)
        guard !n.isEmpty, !vector.isEmpty, vector.contains(where: { $0 != 0 }) else { return }
        let print = VoicePrint(vector: vector, source: source, added: date)
        if let i = voices.firstIndex(where: { $0.name.caseInsensitiveCompare(n) == .orderedSame }) {
            voices[i].prints.append(print)
            voices[i].prints = Array(voices[i].prints.sorted { $0.added > $1.added }.prefix(Self.maxPrints))
        } else {
            voices.append(KnownVoice(name: n, prints: [print]))
        }
    }

    /// Removes the print that came from `source`; a person left with no prints is forgotten.
    public mutating func forget(source: String) {
        for i in voices.indices { voices[i].prints.removeAll { $0.source == source } }
        voices.removeAll { $0.prints.isEmpty }
    }

    public mutating func forget(id: UUID) { voices.removeAll { $0.id == id } }

    /// How close `vector` is to `voice` (its closest print).
    public static func score(_ vector: [Float], _ voice: KnownVoice) -> Float {
        let v = normalized(vector)
        return voice.prints.map { dot(v, $0.vector) }.max() ?? -1
    }

    /// Each speaker's remembered name, when one person is clearly closest. One name per speaker
    /// and one speaker per name (the best pair wins). Speakers are keyed as the caller likes.
    public func match(_ speakers: [Int: [Float]], threshold: Float = threshold, margin: Float = margin) -> [Int: (name: String, score: Float)] {
        guard !voices.isEmpty else { return [:] }
        var pairs: [(speaker: Int, voice: Int, score: Float)] = []
        for (s, vec) in speakers where !vec.isEmpty {
            let scores = voices.indices.map { (voice: $0, score: Self.score(vec, voices[$0])) }.sorted { $0.score > $1.score }
            guard let best = scores.first, best.score >= threshold else { continue }
            let second = scores.count > 1 ? scores[1].score : -1
            guard best.score - second >= margin else { continue }
            pairs.append((s, best.voice, best.score))
        }
        var out: [Int: (name: String, score: Float)] = [:]
        var taken = Set<Int>()
        for p in pairs.sorted(by: { $0.score > $1.score }) where out[p.speaker] == nil && !taken.contains(p.voice) {
            out[p.speaker] = (voices[p.voice].name, p.score)
            taken.insert(p.voice)
        }
        return out
    }

    // MARK: vectors

    public static func normalized(_ v: [Float]) -> [Float] {
        let n = dot(v, v).squareRoot()
        return n > 0 ? v.map { $0 / n } : v
    }

    public static func dot(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return -1 }
        var s: Float = 0
        for i in a.indices { s += a[i] * b[i] }
        return s
    }

    /// The average of several prints of one speaker (each weighted by its seconds), normalised.
    public static func mean(_ vectors: [(vector: [Float], weight: Double)]) -> [Float] {
        guard let dim = vectors.first?.vector.count, dim > 0 else { return [] }
        var sum = [Float](repeating: 0, count: dim)
        for (v, w) in vectors where v.count == dim {
            let nv = normalized(v)
            for i in 0..<dim { sum[i] += nv[i] * Float(w) }
        }
        return normalized(sum)
    }
}

/// The call app showed these people as speaking at `at` seconds into the meeting.
public struct ScreenSighting: Codable, Equatable, Sendable {
    public var at: Double
    public var names: [String]
    public init(at: Double, names: [String]) { self.at = at; self.names = names }
}

/// Reading "who is speaking" from a call app's accessibility labels, and matching it to voices.
public enum ScreenSpeakers {
    /// The call app's mark lags the sound a little, and the screen is read about once a second.
    public static let tolerance = 1.0
    /// Sightings a voice needs before it gets a name from the screen.
    public static let minVotes = 3.0

    /// A name with the call app's extras removed: "Priya Shah (Guest)" → "Priya Shah".
    public static func cleanName(_ raw: String) -> String? {
        var s = raw
        for pattern in [#"\((?:you|guest|external|presenting|host|organi[sz]er|unverified|me)\)"#, #",?\s*(?:host|organi[sz]er|presenter)$"#] {
            s = s.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        s = s.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        let words = s.split(separator: " ")
        guard !words.isEmpty, words.count <= 5, s.count <= 60, s.rangeOfCharacter(from: .letters) != nil else { return nil }
        let lower = s.lowercased()
        // UI words that come with "speaking" but aren't people.
        let notNames: Set<String> = ["you", "me", "someone", "everyone", "nobody", "no one", "speaker", "unknown", "participant", "participants",
                                     "people", "mic", "microphone", "audio", "video", "huddle", "call", "meeting"]
        guard !notNames.contains(lower), !lower.hasPrefix("you ") else { return nil }
        return s
    }

    private static let speakingPatterns: [NSRegularExpression] = [
        #"^(?:currently\s+)?(?:speaking|talking)\s*(?:now)?\s*[:\-–]\s*(.+)$"#,
        #"^(.+?)\s+is\s+(?:now\s+)?(?:speaking|talking)\b"#,
        #"^(.+?)\s*[,(\-–]\s*(?:is\s+)?(?:speaking|talking)\b"#,
        #"^(.+?)\s+(?:speaking|talking)$"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    /// The person an accessibility label says is speaking: "Priya Shah is speaking",
    /// "Priya Shah, speaking", "Priya Shah (speaking)", "Speaking: Priya Shah", "Priya Shah is talking".
    /// Labels that say someone is NOT speaking, or is muted, give nil.
    public static func speakingName(in label: String) -> String? {
        let l = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard l.count <= 200, l.range(of: #"\b(?:speaking|talking)\b"#, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        if l.range(of: #"\b(?:not|stopped|isn't|isn’t)\s+(?:speaking|talking)\b"#, options: [.regularExpression, .caseInsensitive]) != nil { return nil }
        if l.range(of: #"\((?:you|me)\)"#, options: [.regularExpression, .caseInsensitive]) != nil { return nil } // your own tile
        for re in speakingPatterns {
            guard let m = re.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)),
                  let r = Range(m.range(at: 1), in: l) else { continue }
            // "Priya Shah, muted, speaking" can't be right; keep only the part before other states.
            let name = l[r].split(separator: ",").first.map(String.init) ?? String(l[r])
            if let n = cleanName(name) { return n }
        }
        return nil
    }

    /// The one person the screen showed speaking during `range` (nil when nobody or several).
    public static func name(during range: ClosedRange<Double>, sightings: [ScreenSighting]) -> String? {
        var counts: [String: Int] = [:]
        for s in sightings where s.at >= range.lowerBound - tolerance && s.at <= range.upperBound + tolerance && s.names.count == 1 {
            counts[s.names[0], default: 0] += 1
        }
        guard let best = counts.max(by: { $0.value < $1.value }) else { return nil }
        let total = counts.values.reduce(0, +)
        return Double(best.value) / Double(total) >= 0.6 ? best.key : nil
    }

    /// A name per voice among the others (segments' `voice`, 0 for Others not told apart). A voice
    /// gets the name the screen showed most while it spoke, when that is at least `minVotes`
    /// sightings and over half of its votes; each name goes to one voice. `exclude`: you (your own
    /// tile lights up when you talk).
    public static func names(segments: [TranscriptSegment], sightings: [ScreenSighting], exclude: Set<String> = []) -> [Int: String] {
        var excluded = Set(exclude.map { $0.lowercased() })
        let others = segments.filter { $0.channel == .others }
        let mine = segments.filter { $0.channel == .me }
        // A name lit up mostly while only Me talked is you (your own tile): never a voice among the others.
        var side: [String: (me: Int, others: Int)] = [:]
        for s in sightings where s.names.count == 1 {
            let inMe = mine.contains { s.at >= $0.start - tolerance && s.at <= $0.end + tolerance }
            let inOthers = others.contains { s.at >= $0.start - tolerance && s.at <= $0.end + tolerance }
            let key = s.names[0].lowercased()
            if inMe && !inOthers { side[key, default: (0, 0)].me += 1 }
            if inOthers && !inMe { side[key, default: (0, 0)].others += 1 }
        }
        for (name, c) in side where c.me >= 3 && c.me > c.others { excluded.insert(name) }
        var votes: [Int: [String: Double]] = [:]
        for s in sightings where !s.names.isEmpty {
            let names = s.names.filter { !excluded.contains($0.lowercased()) }
            guard !names.isEmpty else { continue }
            let hits = others.filter { s.at >= $0.start - tolerance && s.at <= $0.end + tolerance }
            let voicesHit = Set(hits.map { $0.voice ?? 0 })
            guard voicesHit.count == 1, let v = voicesHit.first else { continue } // two voices at once: can't tell
            for n in names { votes[v, default: [:]][n, default: 0] += 1 / Double(names.count) }
        }
        var pairs: [(voice: Int, name: String, votes: Double)] = []
        for (v, byName) in votes {
            let total = byName.values.reduce(0, +)
            guard let best = byName.max(by: { $0.value < $1.value }), best.value >= minVotes, best.value / total > 0.5 else { continue }
            pairs.append((v, best.key, best.value))
        }
        var out: [Int: String] = [:]
        var taken = Set<String>()
        for p in pairs.sorted(by: { $0.votes > $1.votes }) where out[p.voice] == nil && !taken.contains(p.name.lowercased()) {
            out[p.voice] = p.name
            taken.insert(p.name.lowercased())
        }
        return out
    }
}
