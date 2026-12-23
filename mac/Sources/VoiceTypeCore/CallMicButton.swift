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
    /// A button with a name for something else ("Mute Priya" with a title "Mute") is not the mic button.
    /// `help` (a tooltip, often a whole sentence) can match, but never rules a button out.
    public static func state(_ labels: [String], help: String? = nil, toggledOn: Bool? = nil) -> State? {
        if let toggledOn, isSwitch(labels) { return toggledOn ? .live : .muted }
        var found: State?
        for label in labels + [help].compactMap({ $0 }) where label != help || found == nil {
            guard let s = state(of: label) else {
                // "Mute Priya", or a status ("Microphone muted"): not a button to press.
                if label != help, namesOtherMute(label) || isStatus(label) { return nil }
                continue
            }
            if found == nil { found = s }
        }
        guard let found else { return nil }
        return found == .live && toggledOn == true ? .muted : found
    }

    /// A switch named only after the mic, on while the mic is on: Slack's small floating huddle panel.
    /// Another app's may be a setting, so only those known to have such a panel are asked for it.
    public static func isSwitch(_ labels: [String]) -> Bool {
        !labels.isEmpty && labels.allSatisfy { plain($0) == "microphone" }
    }

    /// A status line, not an action: "Microphone muted", "You are unmuted".
    static func isStatus(_ label: String) -> Bool {
        label.lowercased().split { !$0.isLetter }.contains { $0 == "muted" || $0 == "unmuted" }
    }

    /// Starts with a mute verb but is not the mic: "Mute Priya", "Mute notifications".
    static func namesOtherMute(_ label: String) -> Bool {
        let l = label.lowercased().trimmingCharacters(in: .whitespaces)
        return verbs.contains { l.hasPrefix($0.0 + " ") || l == $0.0 } && state(of: label) == nil
    }

    private static let modifierGlyphs: Set<Character> = ["⌘", "⌥", "⌃", "⇧"]
    private static let modifierWords: Set<String> = ["cmd", "command", "ctrl", "control", "shift", "alt", "option", "opt", "fn"]

    /// "⌘+Shift+M)", "Ctrl+Shift+Space", "F5": only keys, with a modifier or function key. "Walter)",
    /// "#space-team", "shift lead" or "(1)" are not (a key word inside a name doesn't count).
    static func isShortcutHint(_ s: Substring) -> Bool {
        // Only key characters: "#general", "@priya", "(Shift)" alone are not shortcuts.
        let allowed = CharacterSet.alphanumerics.union(.whitespaces).union(CharacterSet(charactersIn: "+-)]⌘⌥⌃⇧"))
        guard s.unicodeScalars.allSatisfy(allowed.contains) else { return false }
        let words = s.split { !$0.isLetter && !$0.isNumber }.map { $0.lowercased() }
        let isFKey: (String) -> Bool = { $0.first == "f" && (1...20).contains(Int($0.dropFirst()) ?? 0) }
        let isModifier: (String) -> Bool = { modifierWords.contains($0) }
        let glyph = s.contains(where: modifierGlyphs.contains)
        let allKeys = words.allSatisfy { isModifier($0) || $0 == "space" || $0.count == 1 || isFKey($0) }
        // A key besides the modifiers ("⌘⇧M", "Ctrl+Shift+Space", "F5"), joined by + or - when spelled out.
        let hasKey = words.contains { !isModifier($0) }
        let joined = glyph || words.count == 1 || s.contains("+") || s.contains("-")
        return allKeys && hasKey && (glyph || words.contains(where: isModifier) || words.contains(where: isFKey)) && joined
    }

    private static let verbs: [(String, State)] = [("unmute", .muted), ("mute", .live), ("turn on", .muted), ("turn off", .live)]
    // Not bare "audio": "Mute audio" is also a video player's button.
    private static let objects: Set<String> = ["", "mic", "microphone", "my audio", "my mic", "my microphone", "yourself"]

    /// The label names the microphone ("Mute mic", "Unmute my audio", "Turn off microphone"), so it
    /// can't be a video's: those say only "Mute".
    public static func namesMic(_ label: String) -> Bool {
        state(of: label) != nil && !["mute", "unmute"].contains(plain(label))
    }

    private static let leaveLabels: Set<String> = [
        "leave", "leave huddle", "leave call", "leave meeting", "leave the call", "leave the huddle", "leave the meeting",
        "end", "end call", "end meeting", "hang up", "disconnect",
    ]

    /// The button that leaves the call ("Leave huddle", "Leave (⌘+Shift+H)", "End call"): the window
    /// it is in is the call's. Not "Leave channel" or "End date".
    public static func leavesCall(_ label: String) -> Bool { leaveLabels.contains(plain(label)) }

    /// The label in lower case, without a shortcut hint at the end.
    private static func plain(_ label: String) -> String {
        var l = label.lowercased()
        // Shortcut hints: "Mute mic (⌘+Shift+M)", "Mute, ⌘⇧Space", "Unmute – Ctrl+Shift+Space", "Mute - Cmd+D".
        // Only those are cut: "Mute (all)" or "Mute, Priya" stay whole, so they never match.
        for delimiter in [" (", ",", " –", " —", " - "] {
            guard let r = l.range(of: delimiter) else { continue }
            if isShortcutHint(l[r.upperBound...]) { l = String(l[..<r.lowerBound]) }
            break
        }
        return l.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
    }

    static func state(of label: String) -> State? {
        let l = plain(label)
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
