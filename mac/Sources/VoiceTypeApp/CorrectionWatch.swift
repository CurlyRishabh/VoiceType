import AppKit
import ApplicationServices
import Foundation
import VoiceTypeCore

/// After a dictation is pasted, keeps an eye on that one text field (through Accessibility, on a
/// background queue, nothing stored) and judges your edits ONCE: when you move to another field or
/// app, send the text (a chat box empties), start the next dictation, or after two minutes.
/// Respelled words become Dictionary entries (CorrectionLearner); grammar, sentence capitals, word
/// swaps and half-typed words don't.
final class CorrectionWatch {
    private let queue = DispatchQueue(label: "correction-watch", qos: .utility)
    private var timer: DispatchSourceTimer?
    // `queue` only.
    private var field: Inserter.Field?
    /// The field's whole text before the paste; `field.before`/`after` are set from where the paste is
    /// found in it (`located`), not from the cursor.
    private var original = ""
    private var located = false
    /// The previous watch, for a second dictation into the same field.
    private var previous: (element: AXUIElement, before: String)?
    private var typed = ""
    private var known = PersonalDictionary.empty
    private var started: TimeInterval = 0
    /// The field as the last read saw it, when that text was first read, and when last. An edit is
    /// judged only if that text had stayed the same for `settle` seconds, so a word still being typed
    /// when Return was pressed ("Shashi" → "Sash…") isn't taken for the fix.
    private var lastValue: String?
    private var valueSince: TimeInterval = 0
    private var valueSeen: TimeInterval = 0
    static let settle = 0.4
    private var misses = 0
    private var onLearn: ((CorrectionLearner.Result) -> Void)?

    /// Often enough to see a fix made just before pressing Return in a chat box.
    static let interval = 0.15
    static let window = 120.0
    /// Reads in a row that don't answer (a busy app), or don't show the dictation yet (the paste
    /// hasn't landed), before giving up: about 2.4 s.
    static let maxMisses = 16

    /// Starts watching `field` after a dictation was pasted into it. An earlier watch is judged
    /// first. Another dictation into the same field keeps one window from the first dictation to
    /// the end of this one, so a fix in any of them is still seen.
    func watch(_ field: Inserter.Field, typed: String, onLearn: @escaping (CorrectionLearner.Result) -> Void) {
        let known = AppSettings.dictionary
        queue.async {
            let previous = self.located ? self.field.map { ($0.element, $0.before) } : nil
            self.judgeAndStop("next dictation")
            self.previous = previous
            self.field = field
            self.original = field.before + field.after
            self.located = false
            self.typed = typed
            self.known = known
            self.onLearn = onLearn
            self.started = ProcessInfo.processInfo.systemUptime
            self.lastValue = nil
            self.misses = 0
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + Self.interval, repeating: Self.interval, leeway: .milliseconds(100))
            t.setEventHandler { [weak self] in self?.poll() }
            t.resume()
            self.timer = t
        }
    }

    /// A dictation that isn't watched (no readable field): the last one is judged now.
    func finish() { queue.async { self.judgeAndStop("next dictation") } }

    private func poll() {
        guard var field else { return }
        guard ProcessInfo.processInfo.systemUptime - started < Self.window else { return judgeAndStop("time limit") }
        let seen = lastValue != nil
        switch Inserter.focus(of: field.element) {
        case .elsewhere: return seen ? judgeAndStop("focus left the field") : missed("focus elsewhere")
        case .unknown: return missed("no answer")
        case .moved(let other):
            // Same app, another element: a web chat box the page rebuilt is the same box while it still
            // holds the dictation (and before the paste is found, the paste went where the focus is).
            if located {
                guard let v = Inserter.value(of: other), CorrectionLearner.dictationStillThere(v, before: field.before, after: field.after) else {
                    return seen ? judgeAndStop("focus left the field") : missed("focus moved")
                }
            }
            field = Inserter.Field(element: other, before: field.before, after: field.after)
            self.field = field
        case .here: break
        }
        guard let v = Inserter.value(of: field.element) else { return missed("no text value") }
        guard v.utf16.count <= Inserter.maxWatchedCharacters else { return judgeAndStop("field too long") }
        if !located {
            guard let spot = CorrectionLearner.locate(typed, was: original, now: v) else { return missed("paste not found") }
            located = true
            field = Inserter.Field(element: field.element, before: spot.before, after: spot.after)
            typed = spot.middle
            // Another dictation into the same field: judged together from the first one's start.
            if let p = previous, CFEqual(p.element, field.element),
               let joined = CorrectionLearner.joinDictations(before: p.before, newBefore: spot.before, typed: spot.middle) {
                field = Inserter.Field(element: field.element, before: p.before, after: spot.after)
                typed = joined
            }
            previous = nil
            self.field = field
        }
        // Sent or cleared (a chat box after Return): judge the last edit seen while the dictation was there.
        guard CorrectionLearner.dictationStillThere(v, before: field.before, after: field.after) else {
            return seen ? judgeAndStop("text sent or cleared") : missed("dictation gone")
        }
        misses = 0
        let now = ProcessInfo.processInfo.systemUptime
        if v != lastValue { lastValue = v; valueSince = now }
        valueSeen = now
    }

    private func missed(_ why: String) {
        misses += 1
        if misses >= Self.maxMisses { judgeAndStop("field stopped answering (\(why))") }
    }

    private func judgeAndStop(_ why: String) {
        timer?.cancel()
        timer = nil
        defer { field = nil; onLearn = nil; lastValue = nil; located = false }
        guard let field else { return }
        guard let value = lastValue, value != field.before + typed + field.after else {
            return Diagnostics.log("corrections: \(why), \(lastValue == nil ? "nothing read" : "no edits")")
        }
        guard valueSeen - valueSince >= Self.settle else {
            return Diagnostics.log("corrections: \(why), still being edited: not judged")
        }
        guard let report = onLearn else { return }
        let (typed, known) = (self.typed, self.known)
        // On the main thread: NSSpellChecker isn't safe to use from other threads (the text is small).
        DispatchQueue.main.async {
            let result = CorrectionLearner.analyze(typed: typed, before: field.before, after: field.after, now: value,
                                                   known: known, isWord: Self.isWord)
            Diagnostics.log("corrections: \(why), edited, \(result.auto.count) learned, \(result.ask.count) suggested, \(result.remove.count) remove")
            if !result.isEmpty { report(result) }
        }
    }

    /// Ordinary vocabulary: a word the system spell checker accepts and also completes in lower case
    /// (the word itself, or its plural or possessive: "yes" only shows as "yeses", "yes's"). The
    /// checker accepts names it knows ("sara", "steven", "sasi") and some acronyms ("api") too, but
    /// completes those capitalised or not at all, so fixing one ("Sara" → "Sarah") is still
    /// learned. Completions are asked in English by name: with no language they follow whatever the
    /// shared checker last worked in (after Hindi text they return nothing, and every word would
    /// look like a name). About 1.3 ms a word. Main thread only.
    static func isWord(_ w: String) -> Bool {
        guard isSpelledRight(w) else { return false }
        guard w.count > 1 else { return true }
        let checker = NSSpellChecker.shared
        let range = NSRange(location: 0, length: (w as NSString).length)
        let forms = [w, w + "'s", w + "’s", w + "s", w + "es"]
        var languages = ["en"]
        let own = checker.language()
        if own.hasPrefix("en"), own != "en" { languages.append(own) }
        return languages.contains { language in
            (checker.completions(forPartialWordRange: range, in: w, language: language, inSpellDocumentWithTag: 0) ?? [])
                .contains { forms.contains($0) }
        }
    }

    /// The system spell checker accepts it, in any language it knows (names it knows included).
    /// About 0.07 ms a word. Main thread only.
    static func isSpelledRight(_ w: String) -> Bool {
        guard w.count > 1 else { return true }
        let miss = NSSpellChecker.shared.checkSpelling(of: w, startingAt: 0, language: nil, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil)
        return miss.location == NSNotFound
    }
}
