import Foundation

/// Learns Dictionary entries from the fixes you make to dictated text (like Wispr Flow): VoiceType
/// pasted `typed` between `before` and `after` in a text field; a little later the field reads
/// `now`. Words of the dictation that were replaced by a similar spelling ("get hub" → "GitHub",
/// "Rishab" → "Rishabh", "kubernetes" → "Kubernetes") become entries. Rewrites, additions and
/// deletions are not corrections and teach nothing.
public enum CorrectionLearner {
    /// At most this many words on either side of one fix.
    public static let maxRun = 3
    /// The edited dictation may grow or shrink by this many words and still be compared.
    public static let maxDrift = 4

    /// What your edits taught: `auto` is added immediately (with Undo); `ask` replaces an ordinary
    /// word with a similar or sound-alike word ("lean" → "liens", "clod" → "Claude") and is offered
    /// with a one-click prompt so nothing rewrites a common word without your yes.
    public struct Result: Equatable, Sendable {
        public var auto: [PersonalDictionary.Entry]
        public var ask: [PersonalDictionary.Entry]
        public static let empty = Result(auto: [], ask: [])
        public var isEmpty: Bool { auto.isEmpty && ask.isEmpty }
        public init(auto: [PersonalDictionary.Entry] = [], ask: [PersonalDictionary.Entry] = []) {
            self.auto = auto; self.ask = ask
        }
    }

    /// `isWord`: whether a word is ordinary vocabulary (the app asks the system spell checker; a
    /// name it happens to know, like "sara", doesn't count, see `CorrectionWatch.isWord`).
    /// Changing a real word is never auto-learned; use `analyze` to also get one-click prompts.
    public static func corrections(typed: String, before: String, after: String, now: String,
                                   known: PersonalDictionary = .empty,
                                   isWord: (String) -> Bool = { _ in false }) -> [PersonalDictionary.Entry] {
        analyze(typed: typed, before: before, after: after, now: now, known: known, isWord: isWord).auto
    }

    /// Splits fixes into automatic Dictionary entries (`auto`) and one-click suggestions (`ask`).
    public static func analyze(typed: String, before: String, after: String, now: String,
                               known: PersonalDictionary = .empty,
                               isWord: (String) -> Bool = { _ in false }) -> Result {
        // What is left of the dictation: the field minus the untouched text around it.
        guard now.count >= before.count, now.hasPrefix(before) else { return .empty }
        var middle = String(now.dropFirst(before.count))
        if !after.isEmpty {
            guard middle.hasSuffix(after) else { return .empty }
            middle = String(middle.dropLast(after.count))
        }
        guard middle != typed else { return .empty }
        let a = words(typed), b = words(middle)
        guard !a.isEmpty, !b.isEmpty, abs(a.count - b.count) <= maxDrift else { return .empty }

        var auto: [PersonalDictionary.Entry] = []
        var ask: [PersonalDictionary.Entry] = []
        for (old, new) in substitutions(a, b) {
            guard old.count <= maxRun, new.count <= maxRun else { continue }
            let from = old.joined(separator: " "), to = new.joined(separator: " ")
            guard from != to, to.contains(where: \.isLetter) else { continue }
            if known.entries.contains(where: { $0.from.lowercased() == from.lowercased() && $0.to == to }) { continue }
            if similar(from, to), isRespelling(old, new, isWord: isWord) {
                auto.append(.init(from, to))
            } else if let entry = suggestedEntry(old, new, known: known, isWord: isWord) {
                ask.append(entry)
            }
        }
        return Result(auto: Array(auto.prefix(3)), ask: Array(ask.prefix(2)))
    }

    /// Where a paste of `typed` landed, from the field's text before the paste (`was`) and after it
    /// (`now`): the text both share at the start and at the end was there already, what's between is the
    /// paste. The cursor isn't trusted for this: Chromium apps (Slack, T3 Code, VS Code) report it one
    /// character short for each line break above it, and an empty rich-text box reads as a lone line
    /// break that is gone once there is text. Nil until that middle is `typed` (spacing aside), e.g.
    /// while the paste hasn't landed.
    public static func locate(_ typed: String, was: String, now: String) -> (before: String, middle: String, after: String)? {
        let old = Array(was), new = Array(now)
        var p = 0
        while p < old.count, p < new.count, old[p] == new[p] { p += 1 }
        var s = 0
        while s < min(old.count, new.count) - p, old[old.count - 1 - s] == new[new.count - 1 - s] { s += 1 }
        let middle = String(new[p..<(new.count - s)])
        guard spaced(middle) == spaced(typed), middle.contains(where: { !$0.isWhitespace }) else { return nil }
        return (String(new[..<p]), middle, String(new[(new.count - s)...]))
    }

    /// Runs of spaces and line breaks as one space, none at the ends.
    private static func spaced(_ s: String) -> String {
        s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Whether the field still holds the dictation between the text that was around it. Not when a
    /// chat box was sent or cleared (an empty rich-text box reads as a line break), or the text around
    /// it changed.
    public static func dictationStillThere(_ value: String, before: String, after: String) -> Bool {
        value.count > before.count + after.count && value.hasPrefix(before) && value.hasSuffix(after)
            && value.dropFirst(before.count).dropLast(after.count).contains { !$0.isWhitespace }
    }

    /// Another dictation into the same field: what VoiceType typed since the first one's `before`,
    /// i.e. the earlier dictations (with any fixes already made) plus `typed`. Nil if the text
    /// before the first dictation changed.
    public static func joinDictations(before: String, newBefore: String, typed: String) -> String? {
        guard newBefore.hasPrefix(before) else { return nil }
        return String(newBefore.dropFirst(before.count)) + typed
    }

    /// A misheard word fixed, not an edit: joined/split spelling ("get hub" → "GitHub"), a
    /// capitalised name or product ("kubernetes" → "Kubernetes", "iphone" → "iPhone"), or a new
    /// spelling of something that isn't ordinary vocabulary ("Rishab" → "Rishabh"). Not: sentence
    /// capitals ("the" → "The"), grammar ("fix" → "fixes"), swapping real words ("affect" → "effect"),
    /// or a real word turned into a name ("her" → "Hersh"): an entry applies to every later
    /// dictation, so it would rewrite that word everywhere.
    static func isRespelling(_ old: [String], _ new: [String], isWord: (String) -> Bool) -> Bool {
        let from = old.joined(separator: " "), to = new.joined(separator: " ")
        let f = from.lowercased(), t = to.lowercased()
        // In lower case: the macOS spell checker accepts almost any capitalised name ("Shashi",
        // "Sasi", "Rishab"), so asking as written would stop every name from being learned.
        let oldReal = old.allSatisfy { isWord($0.lowercased()) }
        // A capital after the first letter, with lower case too: GitHub, iPhone, McDonald (not "AM").
        let innerCapital = new.contains { $0.dropFirst().contains(where: \.isUppercase) && $0.contains(where: \.isLowercase) }
        let sameLetters = f.filter { !$0.isWhitespace } == t.filter { !$0.isWhitespace }
        if sameLetters && old.count != new.count { // joined or split
            // Real words ("may be" → "maybe", "every one" → "everyone") is grammar, unless the result
            // is a product name ("you tube" → "YouTube").
            return innerCapital || !oldReal
        }
        if f == t { return innerCapital || !oldReal } // capitals only ("am" → "AM" is not learned)
        // A word with a chunk stuck on or cut off ("Shashi" → "ShashiSasi" when the new word was typed
        // next to the old one): an unfinished edit, not a spelling.
        let (short, long) = f.count <= t.count ? (f, t) : (t, f)
        if long.count - short.count >= 3, long.hasPrefix(short) || long.hasSuffix(short) { return false }
        // Cut short ("Rishab" → "Rish"): a word being retyped, caught halfway.
        if f.count > t.count, f.hasPrefix(t) { return false }
        // A word plus or minus a grammatical ending ("fix" → "fixes", "walked" → "walk").
        if isGrammaticalInflection(f, t) { return false }
        // Real words are never respelled into a name: every later "her" would become "Hersh", every
        // "see my" "Seema". Except into a product name heard as words ("get hub" → "GitHub").
        return !oldReal || (innerCapital && old.count != new.count)
    }

    private static let endings = ["s", "es", "ed", "d", "ing", "er", "ly", "'s", "’s"]

    private static func isGrammaticalInflection(_ f: String, _ t: String) -> Bool {
        endings.contains { t == f + $0 || f == t + $0 }
    }

    /// Common function words: swapping two of these ("then" → "there", "this" → "that") is editing,
    /// never a Dictionary suggestion.
    private static let functionWords: Set<String> = [
        "the", "this", "that", "these", "those", "then", "than", "there", "their", "they", "them", "they're", "theirs",
        "where", "were", "what", "when", "which", "while", "whose", "whom", "with", "will", "would", "could", "should",
        "from", "have", "has", "had", "been", "being", "into", "onto", "over", "under", "about", "after", "before",
        "here", "some", "same", "such", "very", "just", "only", "also", "more", "most", "much", "many",
        "your", "you're", "yours", "our", "ours", "are", "was", "not", "but", "for", "and", "can", "cannot",
        "don't", "didn't", "won't", "isn't", "aren't", "wasn't", "weren't", "her", "him", "his", "she", "its", "it's",
        "all", "any", "each", "both", "few", "other", "another", "every",
    ]

    /// Irregular verb tense pairs with small edit distance ("send" → "sent", "build" → "built"):
    /// fixing tense is grammar, not a Dictionary rule.
    private static let irregularPairs: Set<String> = [
        "send\tsent", "spend\tspent", "build\tbuilt", "lend\tlent", "bend\tbent", "make\tmade",
        "take\ttook", "come\tcame", "give\tgave", "know\tknew", "find\tfound", "keep\tkept",
        "leave\tleft", "meet\tmet", "run\tran", "say\tsaid", "see\tsaw", "tell\ttold",
        "feel\tfelt", "hold\theld", "lead\tled", "lose\tlost", "mean\tmeant", "pay\tpaid",
        "sell\tsold", "sleep\tslept", "speak\tspoke", "stand\tstood", "win\twon", "begin\tbegan",
        "break\tbroke", "choose\tchose", "drive\tdrove", "fall\tfell", "get\tgot", "grow\tgrew",
        "hear\theard", "hide\thid", "ring\trang", "rise\trose", "sing\tsang", "sit\tsat", "wake\twoke",
    ]

    private static func isIrregularTense(_ a: String, _ b: String) -> Bool {
        irregularPairs.contains("\(a)\t\(b)") || irregularPairs.contains("\(b)\t\(a)")
    }

    /// A fix that wasn't auto-learned (typically an ordinary word replaced by a similar or sound-alike
    /// word like "lean" → "liens" or "clod" → "Claude"), worth offering in a one-click prompt.
    static func suggestedEntry(_ old: [String], _ new: [String], known: PersonalDictionary,
                               isWord: (String) -> Bool) -> PersonalDictionary.Entry? {
        let from = old.joined(separator: " "), to = new.joined(separator: " ")
        let f = from.lowercased(), t = to.lowercased()
        guard f != t else { return nil } // pure case change ("the" → "The", "am" → "AM")
        // Do not prompt to reverse or chain an existing Dictionary entry ("lean → liens", then "liens" fixed back).
        if known.entries.contains(where: { $0.to.lowercased() == f }) { return nil }
        let x = Array(f.filter { !$0.isWhitespace }), y = Array(t.filter { !$0.isWhitespace })
        guard min(x.count, y.count) >= 3 else { return nil }
        let sameLetters = x == y
        let oldReal = old.allSatisfy { isWord($0.lowercased()) }
        if sameLetters && old.count != new.count { return nil } // "may be" → "maybe" (product names already auto-learned)
        let (short, long) = f.count <= t.count ? (f, t) : (t, f)
        if long.count - short.count >= 3, long.hasPrefix(short) || long.hasSuffix(short) { return nil }
        if f.count > t.count, f.hasPrefix(t) { return nil }
        if isGrammaticalInflection(f, t) || isIrregularTense(f, t) { return nil }
        if functionWords.contains(f) && functionWords.contains(t) { return nil }
        guard similar(from, to) || soundsAlike(from, to) else { return nil }

        // If a real word was fixed at the start of a sentence ("Lean" → "Liens"), store normal words
        // lower-case so mid-sentence uses aren't capitalised; proper nouns ("Claude", "Hersh") keep case.
        let cleanFrom = (oldReal && isTitleCase(from)) ? f : from
        let cleanTo = (isTitleCase(to) && new.allSatisfy { isWord($0.lowercased()) }) ? t : to
        if known.entries.contains(where: { $0.from.lowercased() == cleanFrom.lowercased() && $0.to == cleanTo }) { return nil }
        return .init(cleanFrom, cleanTo)
    }

    private static func isTitleCase(_ s: String) -> Bool {
        guard let first = s.first, first.isUppercase else { return false }
        return s.dropFirst().allSatisfy { !$0.isUppercase }
    }

    /// Catches homophones and phonetic mishearings that edit distance alone rejects ("lean" → "liens",
    /// "clod" → "Claude", "croc" → "Grok"), without matching unrelated rewrites ("report" → "invoice").
    static func soundsAlike(_ from: String, _ to: String) -> Bool {
        let x = Array(from.lowercased().filter { !$0.isWhitespace })
        let y = Array(to.lowercased().filter { !$0.isWhitespace })
        guard min(x.count, y.count) >= 3 else { return false }
        let maxLen = max(x.count, y.count)
        guard ASRMetrics.editDistance(x, y) <= max(2, Int(ceil(Double(maxLen) * 0.6))) else { return false }
        let sx = phoneticSkeleton(from), sy = phoneticSkeleton(to)
        guard min(sx.count, sy.count) >= 2 else { return false }
        if sx == sy || sx + "s" == sy || sy + "s" == sx { return true }
        // Voiced/unvoiced initial consonant pair with identical rest ("croc" → "Grok": krk vs grk).
        if sx.count >= 3, sy.count >= 3, sx.dropFirst() == sy.dropFirst(),
           let a = sx.first, let b = sy.first {
            let pair = "\(a)\(b)"
            if ["kg", "gk", "pb", "bp", "td", "dt", "fv", "vf", "sz", "zs"].contains(pair) { return true }
        }
        return false
    }

    private static func phoneticSkeleton(_ s: String) -> String {
        var w = String(s.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) })
        guard !w.isEmpty else { return "" }
        for (a, b) in [("ph", "f"), ("gh", ""), ("ck", "k"), ("qu", "k"), ("sh", "s"), ("ch", "c"),
                       ("th", "t"), ("wh", "w"), ("kn", "n"), ("wr", "r"),
                       ("ce", "se"), ("ci", "si"), ("cy", "sy")] {
            w = w.replacingOccurrences(of: a, with: b)
        }
        w = String(w.map { ch -> Character in
            switch ch {
            case "c", "q": return "k"
            case "z": return "s"
            default: return ch
            }
        })
        guard let first = w.first else { return "" }
        var out = String(first)
        for ch in w.dropFirst() {
            if "aeiouyhw".contains(ch) { continue }
            if out.last != ch { out.append(ch) }
        }
        return out
    }

    /// Words with their edge punctuation removed ("GitHub," → "GitHub").
    static func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace)
            .map { String($0).trimmingCharacters(in: .punctuationCharacters.union(.symbols)) }
            .filter { !$0.isEmpty }
    }

    /// Replaced runs between two word lists (from a word-level LCS); pure insertions and deletions are dropped.
    static func substitutions(_ a: [String], _ b: [String]) -> [([String], [String])] {
        let n = a.count, m = b.count
        var lcs = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                lcs[i][j] = a[i] == b[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
            }
        }
        var out: [([String], [String])] = []
        var i = 0, j = 0
        var oldRun: [String] = [], newRun: [String] = []
        func close() {
            if !oldRun.isEmpty && !newRun.isEmpty { out.append((oldRun, newRun)) }
            oldRun = []; newRun = []
        }
        while i < n || j < m {
            if i < n, j < m, a[i] == b[j] {
                close(); i += 1; j += 1
            } else if j < m, i == n || lcs[i][j + 1] >= lcs[i + 1][j] {
                newRun.append(b[j]); j += 1
            } else {
                oldRun.append(a[i]); i += 1
            }
        }
        close()
        return out
    }

    /// A respelling, not a different word: same letters ignoring case and spaces, or a small edit.
    static func similar(_ from: String, _ to: String) -> Bool {
        let x = Array(from.lowercased().filter { !$0.isWhitespace }), y = Array(to.lowercased().filter { !$0.isWhitespace })
        guard !x.isEmpty, !y.isEmpty else { return false }
        if x == y { return true } // capitals or spacing only
        guard min(x.count, y.count) >= 3 else { return false } // "a" → "the" is an edit, not a name
        let d = ASRMetrics.editDistance(x, y)
        return Double(d) <= max(1, Double(max(x.count, y.count)) * 0.4) && x.first == y.first || d <= 1
    }
}
