import Foundation

// Naming the other people on a call, two ways that need no access beyond this Mac:
// * remembered voices: a voice print (speaker embedding) saved when you name someone, matched in
//   later meetings;
// * the call app's screen: Teams / Slack mark who is speaking; those names are matched to the
//   voices by time.

/// One voice print: a speaker embedding (L2-normalised) from one speaker of one meeting.
public struct VoicePrint: Codable, Equatable, Sendable {
    public var vector: [Float]
    /// "<meeting start, Unix seconds>#<voice>": renaming that speaker again replaces this print.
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
}

/// The remembered voices (voices.json). Stays on this Mac.
public struct VoiceLibrary: Codable, Equatable, Sendable {
    public var version = 1
    public var voices: [KnownVoice] = []

    /// Prints kept per person (the newest): different calls, mics and moods.
    public static let maxPrints = 12
    /// Cosine similarity a speaker needs to get a remembered name, and how far ahead of the next
    /// best person it must be. Synthetic test voices: different people 0.13 to 0.33. Real calls
    /// still to be measured (the scores are logged), so a match is shown as a guess ("Priya?").
    public static let threshold: Float = 0.55
    public static let margin: Float = 0.08
    /// With one remembered person there is no second best to be ahead of: a higher bar.
    public static let soloThreshold: Float = 0.65
    /// Clips shorter than `shortSeconds` (live naming) give noisier prints: the bar goes up by this.
    public static let shortExtra: Float = 0.05
    public static let shortSeconds = 3.0

    /// A name that came from a voice match, not from you or the screen: "Priya?". Renaming the
    /// speaker (to "Priya") confirms it.
    public static func guess(_ name: String) -> String { name + "?" }
    public static func isGuess(_ name: String) -> Bool { name.hasSuffix("?") }

    public init(voices: [KnownVoice] = []) { self.voices = voices }

    enum CodingKeys: String, CodingKey { case version, voices }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // `try`, not `try?`: one bad entry must fail the load (the file is moved aside), not read as no voices.
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        voices = try c.decodeIfPresent([KnownVoice].self, forKey: .voices) ?? []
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

    /// A meeting's speakers were numbered again (re-transcribed): its prints stay with their people,
    /// but no longer answer to its new numbers (renaming the new speaker 2 must not drop the old one's print).
    public mutating func detach(sourcePrefix prefix: String, tag: String) {
        for i in voices.indices {
            for j in voices[i].prints.indices where voices[i].prints[j].source.hasPrefix(prefix) { voices[i].prints[j].source += tag }
        }
    }

    /// How close `vector` is to `voice` (its closest print).
    public static func score(_ vector: [Float], _ voice: KnownVoice) -> Float {
        let v = normalized(vector)
        return voice.prints.map { dot(v, $0.vector) }.max() ?? -1
    }

    /// Each speaker's remembered name, when one person is clearly closest. One name per speaker
    /// and one speaker per name (the best pair wins). Speakers are keyed as the caller likes.
    /// `short`: the prints come from short clips (live). `log`: best and second score per speaker.
    public func match(_ speakers: [Int: [Float]], short: Bool = false,
                      log: ((Int, String, Float, Float) -> Void)? = nil) -> [Int: (name: String, score: Float)] {
        guard !voices.isEmpty else { return [:] }
        let bar = (voices.count == 1 ? Self.soloThreshold : Self.threshold) + (short ? Self.shortExtra : 0)
        var pairs: [(speaker: Int, voice: Int, score: Float)] = []
        for (s, vec) in speakers where !vec.isEmpty {
            let scores = voices.indices.map { (voice: $0, score: Self.score(vec, voices[$0])) }.sorted { $0.score > $1.score }
            guard let best = scores.first else { continue }
            let second = scores.count > 1 ? scores[1].score : -1
            log?(s, voices[best.voice].name, best.score, second)
            guard best.score >= bar, best.score - second >= Self.margin else { continue }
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
    /// A broken print (all zeros, or numbers that aren't) is left out; empty when none is left.
    public static func mean(_ vectors: [(vector: [Float], weight: Double)]) -> [Float] {
        guard let dim = vectors.first?.vector.count, dim > 0 else { return [] }
        var sum = [Float](repeating: 0, count: dim)
        for (v, w) in vectors where v.count == dim {
            let own = dot(v, v)
            guard own > 0, own.isFinite else { continue }
            let nv = normalized(v)
            for i in 0..<dim { sum[i] += nv[i] * Float(w) }
        }
        let size = dot(sum, sum)
        return size > 0 && size.isFinite ? normalized(sum) : []
    }
}

/// The call app showed these people as speaking at `at` seconds into the meeting.
public struct ScreenSighting: Codable, Equatable, Sendable {
    public var at: Double
    public var names: [String]
    /// The people shown as muted; nil when the window didn't say (or wasn't seen).
    public var muted: [String]?
    public init(at: Double, names: [String], muted: [String]? = nil) { self.at = at; self.names = names; self.muted = muted }
}

/// Reading "who is speaking" from a call app's accessibility labels, and matching it to voices.
public enum ScreenSpeakers {
    /// The call app's mark lags the sound a little, and the screen is read about once a second.
    public static let tolerance = 1.0
    /// Sightings a voice needs before it gets a name from the screen.
    public static let minVotes = 3.0
    /// The share of a lone voice's votes its name needs (see `names`).
    public static let oneVoiceShare = 0.8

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
        // A sentence word in lowercase ("Thanks for"): not a name. Capitalised ("He Wei"): may be one.
        let parts = s.replacingOccurrences(of: "’", with: "'").split(separator: " ").map(String.init)
        guard !parts.contains(where: { $0 == $0.lowercased() && notNameWords.contains($0) }) else { return nil }
        return s
    }

    /// After "speaking": nothing, or only short states ("Priya Shah, speaking, video on").
    /// "Rahul is speaking at the conference" is a sentence, not a mark.
    private static let tail = #"(?:\s+now)?\s*\)?\s*(?:[,;]\s*[^,;]{1,30})*[.!]?$"#
    private static let speakingPatterns: [NSRegularExpression] = [
        #"^(?:currently\s+)?(?:speaking|talking)(?:\s+now)?\s*[:\-–]\s*(.+)$"#,
        #"^(.+?)\s+is\s+(?:now\s+)?(?:speaking|talking)"# + tail,
        #"^(.+?)\s*[,(\-–]\s*(?:is\s+)?(?:speaking|talking)"# + tail,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    /// What a call app says next to a name, between commas: states, roles, badges. Not the surnames Hand and Guest.
    static let stateWords = #"\b(?:muted|unmuted|mic|microphone|video|camera|shar(?:ed|ing)|screen|content|presenting|presentation|whiteboard|raised|pinned|spotlight(?:ed)?|host|organi[sz]er|presenter|attendee|meeting\s+guest|external|network|connection|indicator|control|speaking|talking|hold|joining|calling)\b|^\s*(?:hand|guest)\s*$"#

    /// The part of a label is a name, not a state ("(External)" and the like aside).
    static func isName(_ part: some StringProtocol) -> Bool {
        part.replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression)
            .range(of: stateWords, options: [.regularExpression, .caseInsensitive]) == nil
    }

    /// "Shah, Priya" as it is said: "Priya Shah".
    public static func spoken(_ name: String) -> String {
        let parts = name.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        return parts.count == 2 ? parts[1] + " " + parts[0] : name
    }

    /// Words that are in sentences and buttons, not in people's names ("Thanks for", "Start").
    private static let notNameWords: Set<String> = [
        "the", "a", "to", "at", "for", "with", "about", "of", "in", "on", "is", "are", "was", "were", "be", "and", "or",
        "my", "our", "your", "his", "her", "their", "this", "that", "who", "who's", "whos", "what", "when", "where", "how", "why",
        "start", "stop", "started", "stopped", "thanks", "thank", "public", "tips", "now", "currently", "here", "there", "not",
        "i", "we", "they", "he", "she", "it", "should", "would", "please", "while", "if",
    ] // not "an", "no", "will", "can": first names and surnames too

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
            // "Priya Shah, muted, speaking": the name ends at the first comma. Only a lone surname
            // keeps the part after it ("Shah, Priya (External)"), unless that part is a state ("Rahul, muted").
            let parts = l[r].split(separator: ",")
            guard let first = parts.first else { continue } // ", is speaking": commas only
            var name = String(first)
            if parts.count > 1, first.split(separator: " ").count == 1, isName(parts[1]) { name += "," + parts[1] }
            if let n = cleanName(name) { return n }
        }
        return nil
    }

    /// The one person the screen showed speaking during `range` (nil when nobody, several, fewer
    /// than `minVotes` sightings, or a name in `exclude`, lowercased).
    public static func name(during range: ClosedRange<Double>, sightings: [ScreenSighting], exclude: Set<String> = []) -> String? {
        var counts: [String: Int] = [:]
        for s in sightings where s.at >= range.lowerBound - tolerance && s.at <= range.upperBound + tolerance && s.names.count == 1 {
            guard !exclude.contains(s.names[0].lowercased()) else { continue }
            counts[s.names[0], default: 0] += 1
        }
        guard let best = counts.max(by: { $0.value < $1.value }), Double(best.value) >= minVotes else { return nil }
        let total = counts.values.reduce(0, +)
        return Double(best.value) / Double(total) >= 0.6 ? best.key : nil
    }

    /// Times covered by `segments` (within `margin`), for quick lookups. Sorted, merged.
    public struct Coverage {
        private var ranges: [ClosedRange<Double>] = []
        public init(_ segments: [TranscriptSegment], margin: Double = tolerance) {
            for s in segments.sorted(by: { $0.start < $1.start }) {
                let r = (s.start - margin)...(s.end + margin)
                if let last = ranges.last, r.lowerBound <= last.upperBound {
                    ranges[ranges.count - 1] = last.lowerBound...max(last.upperBound, r.upperBound)
                } else {
                    ranges.append(r)
                }
            }
        }
        public func contains(_ t: Double) -> Bool {
            var lo = 0, hi = ranges.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if ranges[mid].upperBound < t { lo = mid + 1 } else { hi = mid }
            }
            return lo < ranges.count && ranges[lo].contains(t)
        }
    }

    /// Polls (with no Others speech) a name needs before it can count as stuck on screen.
    public static let minSilentPolls = 10
    /// A poll this close to the others' speech is neither speech nor silence (the mark lags, and
    /// Whisper's times are rough).
    public static let quietMargin = 3.0

    /// Names that stay on screen while the others are silent: a chat line or a button that says
    /// "speaking", not a mark that goes on and off with a voice. Lowercased. `sightings` must hold
    /// every poll, also the ones that saw nobody. A name counts as stuck when it is in at least
    /// half of the silent polls and nearly as often there as while the others talk: a presenter
    /// marked in transcript gaps still shows up far more while talking.
    public static func stuckNames(sightings: [ScreenSighting], others: [TranscriptSegment]) -> Set<String> {
        let speech = Coverage(others), near = Coverage(others, margin: quietMargin)
        var silent = 0, talking = 0
        var inSilence: [String: Int] = [:], inSpeech: [String: Int] = [:]
        for s in sightings {
            let names = Set(s.names.map { $0.lowercased() })
            if speech.contains(s.at) {
                talking += 1
                for n in names { inSpeech[n, default: 0] += 1 }
            } else if !near.contains(s.at) {
                silent += 1
                for n in names { inSilence[n, default: 0] += 1 }
            }
        }
        guard silent >= minSilentPolls else { return [] }
        return Set(inSilence.filter { name, count in
            let quietRate = Double(count) / Double(silent)
            let talkRate = talking == 0 ? 0 : Double(inSpeech[name] ?? 0) / Double(talking)
            return quietRate >= 0.5 && quietRate >= 0.8 * talkRate
        }.keys)
    }

    /// Names lit up mostly while only Me talked: you (your own tile), never one of the others. Lowercased.
    public static func myNames(sightings: [ScreenSighting], segments: [TranscriptSegment]) -> Set<String> {
        let meCover = Coverage(segments.filter { $0.channel == .me }), othersCover = Coverage(segments.filter { $0.channel == .others })
        var side: [String: (me: Int, others: Int)] = [:]
        for s in sightings where s.names.count == 1 {
            let inMe = meCover.contains(s.at)
            let inOthers = othersCover.contains(s.at)
            let key = s.names[0].lowercased()
            if inMe && !inOthers { side[key, default: (0, 0)].me += 1 }
            if inOthers && !inMe { side[key, default: (0, 0)].others += 1 }
        }
        return Set(side.filter { $0.value.me >= 3 && $0.value.me > $0.value.others }.keys)
    }

    /// How many other people the call app showed speaking: names lit up at least twice while the
    /// others talked (stuck names and yours left out). nil when the screen can't tell: fewer than
    /// `minSilentPolls` polls during their speech, or someone shown in under half of them (an app
    /// whose marks VoiceType can't read, a window it can't see). The voice models split one person
    /// on a call line into several (a Slack huddle with one other person: 6 voices): with one person
    /// shown, the voice models are skipped.
    public static func othersSeen(segments: [TranscriptSegment], sightings: [ScreenSighting]) -> Int? {
        let others = segments.filter { $0.channel == .others }
        let excluded = stuckNames(sightings: sightings, others: others).union(myNames(sightings: sightings, segments: segments))
        let speech = Coverage(others, margin: 0)
        var polls = 0, shown = 0
        var counts: [String: Int] = [:]
        for s in sightings where speech.contains(s.at) {
            polls += 1
            let names = Set(s.names.map { $0.lowercased() }).subtracting(excluded)
            if !names.isEmpty { shown += 1 }
            for n in names { counts[n, default: 0] += 1 }
        }
        guard polls >= minSilentPolls, shown * 2 >= polls else { return nil }
        let people = counts.values.filter { $0 >= 2 }.count
        return people > 0 ? people : nil
    }

    /// A name per voice among the others (segments' `voice`, 0 for Others not told apart). A voice
    /// gets the name the screen showed most while it spoke, when that is at least `minVotes`
    /// sightings and over half of its votes; each name goes to one voice. Stuck names and yours never count.
    /// With one voice found, the name needs `oneVoiceShare` of the votes: two people the speaker
    /// models could not tell apart (6 and 4 sightings) stay unnamed, not all under one name.
    /// `shared`: a name may go to several voices, each with its own clear votes (one person the voice
    /// models split in two); `merged` then joins them.
    public static func names(segments: [TranscriptSegment], sightings: [ScreenSighting], shared: Bool = false) -> [Int: String] {
        let others = segments.filter { $0.channel == .others }
        let share = Set(others.map { $0.voice ?? 0 }).count == 1 ? oneVoiceShare : 0.5
        let excluded = stuckNames(sightings: sightings, others: others).union(myNames(sightings: sightings, segments: segments))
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
            guard let best = byName.max(by: { $0.value < $1.value }), best.value >= minVotes, best.value / total > share else { continue }
            pairs.append((v, best.key, best.value))
        }
        var out: [Int: String] = [:]
        var taken = Set<String>()
        // Ties go to the lower voice number: the same names every run.
        for p in pairs.sorted(by: { ($0.votes, -$0.voice) > ($1.votes, -$1.voice) }) where out[p.voice] == nil && (shared || !taken.contains(p.name.lowercased())) {
            out[p.voice] = p.name
            taken.insert(p.name.lowercased())
        }
        // Short pieces of a voice the models split off (fewer than `minVotes` sightings), all for a name
        // another voice already has: the same person, joined with it.
        if shared {
            let named = Set(out.values.map { $0.lowercased() })
            for (v, byName) in votes where out[v] == nil && byName.count == 1 {
                if let (name, _) = byName.first, named.contains(name.lowercased()) { out[v] = name }
            }
        }
        return out
    }

    /// Reads of the call window a voice needs before muting says anything about it.
    public static let minMutedVotes = 5
    /// Who a voice still without a name can only be: the one person on the call who wasn't muted while
    /// it spoke (`people`: everyone else on the call). When someone who has a voice already (`named`)
    /// wasn't muted either (a host who never mutes), the other one gets the name only if they were
    /// muted most of the time outside this voice: the voice models may have split the first person.
    /// Someone whose state wasn't seen may be the one, so then there is no name.
    public static func namesByMuting(segments: [TranscriptSegment], sightings: [ScreenSighting], people: [String], named: [Int: String]) -> [Int: String] {
        var reads: [Int: Int] = [:], mutedDuring: [Int: [String: Int]] = [:], allReads = 0, mutedEver: [String: Int] = [:]
        let others = segments.filter { $0.channel == .others && $0.voice != nil }
        for s in sightings {
            guard let muted = s.muted.map({ Set($0.map { $0.lowercased() }) }) else { continue }
            allReads += 1
            for n in muted { mutedEver[n, default: 0] += 1 }
            let voices = Set(others.filter { s.at >= $0.start && s.at <= $0.end }.map { $0.voice! })
            guard voices.count == 1, let v = voices.first else { continue }
            reads[v, default: 0] += 1
            for n in muted { mutedDuring[v, default: [:]][n, default: 0] += 1 }
        }
        // One other person on the call says nothing about several voices.
        guard people.count > 1 || Set(others.map(\.voice)).count == 1 else { return [:] }
        var taken = Set(named.values.map { $0.lowercased() })
        var open = reads.filter { $0.value >= minMutedVotes && named[$0.key] == nil }.keys.sorted()
        var out: [Int: String] = [:]
        while let (v, name) = open.lazy.compactMap({ v -> (Int, String)? in
            func muted(_ p: String) -> Int { mutedDuring[v]?[p.lowercased()] ?? 0 }
            // Unmuting takes a moment to show: muted in up to a fifth of the reads still counts as talking.
            let can = people.filter { muted($0) * 5 <= reads[v]! }
            let left = can.filter { !taken.contains($0.lowercased()) }
            guard left.count == 1 else { return nil }
            let outside = allReads - reads[v]!
            let evidence = can.count == 1 || outside >= minMutedVotes && ((mutedEver[left[0].lowercased()] ?? 0) - muted(left[0])) * 2 > outside
            return evidence ? (v, left[0]) : nil
        }).first {
            out[v] = name
            taken.insert(name.lowercased())
            open.removeAll { $0 == v }
        }
        return out
    }

    /// Voices that got the same name are one person: joined under the first of them, then numbered
    /// 1, 2, 3… again in order. Returns the segments, the names by new voice, and the voice count.
    public static func merged(_ segments: [TranscriptSegment], names: [Int: String]) -> (segments: [TranscriptSegment], names: [Int: String], speakers: Int) {
        var first: [String: Int] = [:]
        for (v, n) in names.sorted(by: { $0.key < $1.key }) where first[n.lowercased()] == nil { first[n.lowercased()] = v }
        let target: (Int) -> Int = { v in names[v].flatMap { first[$0.lowercased()] } ?? v }
        let voices = Set(segments.compactMap { $0.voice }.map(target)).sorted()
        let renumber = Dictionary(uniqueKeysWithValues: voices.enumerated().map { ($1, $0 + 1) })
        let out = segments.map { s -> TranscriptSegment in
            var s = s
            if let v = s.voice { s.voice = renumber[target(v)] }
            return s
        }
        var outNames: [Int: String] = [:]
        for (v, n) in names { if let nv = renumber[target(v)] { outNames[nv] = n } }
        return (out, outNames, voices.count)
    }
}
