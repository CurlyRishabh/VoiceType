import Foundation

/// A stretch of audio the speaker diarizer gave to one voice (seconds, on its own timeline).
public struct SpeakerTurn: Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var speaker: Int
    public init(start: Double, end: Double, speaker: Int) { self.start = start; self.end = end; self.speaker = speaker }
}

/// Telling the other people on a call apart. Only the system-audio channel is analysed, and only
/// where the transcript says someone spoke: those stretches are cut out and joined (`Timeline`), so
/// an hour-long call with long silences costs a fraction of an hour, and the diarizer's times are
/// mapped back. Each Others segment then gets the voice that overlaps it most.
public enum SpeakerAssign {
    /// Others' speech as stretches of the original audio: segment spans padded and merged.
    public struct Timeline: Equatable, Sendable {
        /// Original-time ranges, in order, not overlapping.
        public let ranges: [ClosedRange<Double>]

        public init(_ segments: [TranscriptSegment], pad: Double = 0.3, total: Double) {
            // Bounds first, ranges only when valid (a segment past the end of a cut-short file).
            let spans = segments.filter { $0.channel == .others && $0.end > $0.start }
                .map { (max(0, $0.start - pad), min(total, $0.end + pad)) }
                .filter { $0.1 > $0.0 }
                .map { $0.0...$0.1 }
                .sorted { $0.lowerBound < $1.lowerBound }
            var merged: [ClosedRange<Double>] = []
            for r in spans {
                if let last = merged.last, r.lowerBound <= last.upperBound {
                    merged[merged.count - 1] = last.lowerBound...max(last.upperBound, r.upperBound)
                } else {
                    merged.append(r)
                }
            }
            ranges = merged
        }

        /// Seconds of audio the diarizer gets.
        public var length: Double { ranges.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) } }

        /// The joined timeline in `count` parts of about the same length (seconds), cut between two
        /// stretches of speech when there is a gap within `slack` of the even cut.
        public func parts(_ count: Int, slack: Double = 30) -> [Range<Double>] {
            var ends: [Double] = []
            for r in ranges { ends.append((ends.last ?? 0) + r.upperBound - r.lowerBound) }
            guard let total = ends.last, total > 0 else { return [] }
            var cuts = [0.0]
            for k in 1..<max(count, 1) {
                let even = total * Double(k) / Double(count), near = ends.min { abs($0 - even) < abs($1 - even) }!
                cuts.append(max(cuts.last!, abs(near - even) <= slack ? near : even))
            }
            return zip(cuts, cuts.dropFirst() + [total]).filter { $0 < $1 }.map { $0..<$1 }
        }

        /// Turns on the joined timeline → original time (a turn that spans a join is split there).
        public func original(_ turns: [SpeakerTurn]) -> [SpeakerTurn] {
            var out: [SpeakerTurn] = []
            var offset = 0.0
            for r in ranges {
                let len = r.upperBound - r.lowerBound
                for t in turns where t.end > offset && t.start < offset + len {
                    let s = max(t.start, offset) - offset, e = min(t.end, offset + len) - offset
                    out.append(SpeakerTurn(start: r.lowerBound + s, end: r.lowerBound + e, speaker: t.speaker))
                }
                offset += len
            }
            return out
        }
    }

    /// Gives each Others segment the voice it overlaps most (or the nearest one within 2 s).
    /// Voices are numbered 1, 2… in order of first appearance. With fewer than two voices nothing is
    /// labelled (it stays "Others"). Returns the segments and how many voices were found.
    public static func assign(_ segments: [TranscriptSegment], turns: [SpeakerTurn]) -> (segments: [TranscriptSegment], speakers: Int) {
        let (out, count) = numbered(segments, segments.map { s in
            guard s.channel == .others else { return nil }
            var best: (Int, Double)?
            for t in turns {
                let overlap = min(s.end, t.end) - max(s.start, t.start)
                if overlap > 0, overlap > (best?.1 ?? 0) { best = (t.speaker, overlap) }
            }
            if let best { return best.0 }
            let mid = (s.start + s.end) / 2
            let near = turns.min { abs(($0.start + $0.end) / 2 - mid) < abs(($1.start + $1.end) / 2 - mid) }
            guard let near, min(abs(near.start - s.end), abs(s.start - near.end)) <= 2 else { return nil }
            return near.speaker
        })
        return (count < 2 ? out.map { var s = $0; s.voice = nil; return s } : out, count)
    }

    /// The voices numbered 1, 2… by first appearance.
    private static func numbered(_ segments: [TranscriptSegment], _ raw: [Int?]) -> (segments: [TranscriptSegment], speakers: Int) {
        var order: [Int: Int] = [:]
        for i in segments.indices.sorted(by: { segments[$0].start < segments[$1].start }) {
            if let r = raw[i], order[r] == nil { order[r] = order.count + 1 }
        }
        var out = segments
        for i in out.indices { out[i].voice = raw[i].flatMap { order[$0] } }
        return (out, order.count)
    }

    /// Two voices this alike (cosine of their prints) are one person: the bar for a remembered voice.
    static let sameVoice = VoiceLibrary.threshold
    /// Two voices both heard for this long have good prints: one person's are closer than `sameVoice`
    /// asks (a call where two people at 0.57 became one). Six recorded meetings: 92.3% of the speech
    /// under the right person with one bar, 93.8% with two; that call 77% and 99%.
    static let longSeconds = 20.0
    static let sameLongVoice: Float = 0.70
    /// A voice heard for less than this (or 2% of the others' speech) goes to the voice it is most
    /// like, if at all like one: a second or two gives a rough print.
    static let briefSeconds = 8.0, briefShare = 0.02
    static let somewhatAlike: Float = 0.3
    /// A brief voice like nobody else's is a person of its own from this long; shorter stays "Others".
    static let ownVoiceSeconds = 3.0

    /// Joins the voices that are one person. On a real call the voice models split people: six
    /// recorded meetings of 4 people gave 28 to 70 voices, with 34 to 65% of the speech under the
    /// right one; joined, 3 to 5 voices and 81 to 98%. `prints`: a voice print per voice; the closest
    /// two are joined first, their print the average by seconds. A voice without a print stays "Others".
    /// `names`: the voices the call app's screen named; two with different names are never joined.
    public static func joined(_ segments: [TranscriptSegment], prints: [Int: [Float]], names: [Int: String] = [:]) -> (segments: [TranscriptSegment], speakers: Int) {
        var seconds: [Int: Double] = [:]
        for s in segments { if let v = s.voice { seconds[v, default: 0] += s.end - s.start } }
        // `sum`: the prints added up, each by its seconds; `print`: that, at length 1, to compare.
        typealias Group = (sum: [Float], print: [Float], seconds: Double, voices: [Int], name: String?)
        var groups: [Group] = prints.keys.sorted().compactMap { v in
            let print = VoiceLibrary.mean([(prints[v]!, 1)])
            guard let s = seconds[v], !print.isEmpty else { return nil }
            return (print.map { $0 * Float(s) }, print, s, [v], names[v]?.lowercased())
        }
        guard !groups.isEmpty else { return numbered(segments, segments.map(\.voice)) }
        func apart(_ a: Group, _ b: Group) -> Bool { a.name != nil && b.name != nil && a.name != b.name }
        var alike = groups.map { g in groups.map { VoiceLibrary.dot(g.print, $0.print) } }
        while true {
            var best = (score: sameVoice, i: -1, j: -1)
            for i in groups.indices { for j in groups.indices where j > i && alike[i][j] > best.score {
                let bothLong = min(groups[i].seconds, groups[j].seconds) >= longSeconds
                if !(bothLong && alike[i][j] <= sameLongVoice), !apart(groups[i], groups[j]) { best = (alike[i][j], i, j) }
            } }
            guard best.i >= 0 else { break }
            let a = groups[best.i], b = groups.remove(at: best.j)
            let sum = zip(a.sum, b.sum).map { $0 + $1 }
            groups[best.i] = (sum, VoiceLibrary.normalized(sum), a.seconds + b.seconds, a.voices + b.voices, a.name ?? b.name)
            alike.remove(at: best.j)
            for i in alike.indices { alike[i].remove(at: best.j) }
            for i in groups.indices {
                alike[i][best.i] = VoiceLibrary.dot(groups[i].print, groups[best.i].print)
                alike[best.i][i] = alike[i][best.i]
            }
        }
        let brief = min(briefSeconds, briefShare * seconds.values.reduce(0, +))
        let main = groups.filter { $0.seconds >= brief }
        var person: [Int: Int] = [:]
        for g in groups {
            var id: Int? = g.voices[0]
            // One the screen named is somebody: its name must not end up on the long voice it is a little like.
            if g.seconds < brief, g.name == nil, let near = main.max(by: { VoiceLibrary.dot(g.print, $0.print) < VoiceLibrary.dot(g.print, $1.print) }) {
                id = VoiceLibrary.dot(g.print, near.print) >= somewhatAlike ? near.voices[0] : g.seconds >= ownVoiceSeconds ? id : nil
            }
            for v in g.voices { person[v] = id }
        }
        return numbered(segments, segments.map { $0.voice.flatMap { person[$0] } })
    }
}
