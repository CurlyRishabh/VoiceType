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
    public static func state(_ labels: [String]) -> State? {
        for label in labels { if let s = state(of: label) { return s } }
        return nil
    }

    private static let verbs: [(String, State)] = [("unmute", .muted), ("mute", .live), ("turn on", .muted), ("turn off", .live)]
    private static let objects: Set<String> = ["", "mic", "microphone", "audio", "my audio", "my mic", "my microphone", "yourself"]

    static func state(of label: String) -> State? {
        var l = label.lowercased()
        // Shortcut hints: "Mute mic (⌘+Shift+M)", "Mute, ⌘⇧Space", "Unmute – Ctrl+Shift+Space".
        if let cut = l.firstIndex(where: { "(,–—".contains($0) }) { l = String(l[..<cut]) }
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
