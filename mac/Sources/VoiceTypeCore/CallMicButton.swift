import Foundation

/// Tells a call app's own microphone button from its accessibility labels, and whether it shows the
/// mic on or off: "Mute mic (⌘+Shift+M)" (Teams), "Mute" / "Unmute" (Slack, FaceTime), "Mute my audio"
/// (Zoom), "Turn off microphone" (Meet). Strict on purpose: "Mute all", "Mute notifications" or
/// "Mute Priya" are never the mic button, so VoiceType never presses the wrong one.
public enum CallMicButton {
    public enum State: Equatable, Sendable {
        /// The mic is on: pressing the button mutes you.
        case live
        /// You are muted: pressing the button unmutes you.
        case muted
    }

    /// The button's state, from its labels (description, title, help); nil when it isn't the mic button.
    /// `toggledOn`: a toggle button's value. One labelled "Mute" that is on shows you muted.
    public static func state(_ labels: [String], toggledOn: Bool? = nil) -> State? {
        for label in labels {
            guard let s = state(of: label) else { continue }
            return s == .live && toggledOn == true ? .muted : s
        }
        return nil
    }

    private static let modifierGlyphs: Set<Character> = ["⌘", "⌥", "⌃", "⇧"]
    private static let modifierWords: Set<String> = ["cmd", "command", "ctrl", "control", "shift", "alt", "option", "opt", "fn"]

    /// "⌘+Shift+M)", "Ctrl+Shift+Space", "F5": only keys, with a modifier or function key. "Walter)",
    /// "#space-team", "shift lead" or "(1)" are not (a key word inside a name doesn't count).
    static func isShortcutHint(_ s: Substring) -> Bool {
        let words = s.split { !$0.isLetter && !$0.isNumber }.map { $0.lowercased() }
        let isFKey: (String) -> Bool = { $0.first == "f" && (1...20).contains(Int($0.dropFirst()) ?? 0) }
        let allKeys = words.allSatisfy { modifierWords.contains($0) || $0 == "space" || $0.count == 1 || isFKey($0) }
        let hasTrigger = s.contains(where: modifierGlyphs.contains) || words.contains { modifierWords.contains($0) || isFKey($0) }
        return allKeys && hasTrigger
    }

    private static let verbs: [(String, State)] = [("unmute", .muted), ("mute", .live), ("turn on", .muted), ("turn off", .live)]
    private static let objects: Set<String> = ["", "mic", "microphone", "audio", "my audio", "my mic", "my microphone", "yourself"]

    static func state(of label: String) -> State? {
        var l = label.lowercased()
        // Shortcut hints: "Mute mic (⌘+Shift+M)", "Mute, ⌘⇧Space", "Unmute – Ctrl+Shift+Space", "Mute - Cmd+D".
        // Only those are cut: "Mute (all)" or "Mute, Priya" stay whole, so they never match.
        for delimiter in [" (", ",", " –", " —", " - "] {
            guard let r = l.range(of: delimiter) else { continue }
            if isShortcutHint(l[r.upperBound...]) { l = String(l[..<r.lowerBound]) }
            break
        }
        l = l.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        for (verb, state) in verbs where l.hasPrefix(verb) {
            let rest = l.dropFirst(verb.count)
            // "muted" or "mutes" is a status line, not the button.
            guard rest.isEmpty || rest.first == " " else { return nil }
            let object = rest.trimmingCharacters(in: .whitespaces)
            // "Turn off" alone could be anything (camera, captions): it must name the mic.
            if verb.hasPrefix("turn") && object.isEmpty { return nil }
            return objects.contains(object) ? state : nil
        }
        return nil
    }
}
