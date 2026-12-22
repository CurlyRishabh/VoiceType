import Foundation

/// What one look at a call window says: who is on the call, who is muted and who is talking. Fed the
/// window's accessibility elements, parents before children; keeps names only.
///
/// Microsoft Teams (Mac): each person is a menu item labelled "Priya Shah (Guest), muted, Context menu
/// is available" (yours starts with "Myself video"), and the one talking has an element with a known
/// class inside. The People panel has rows, "Priya Shah, Organizer, Unmuted". The small window Teams
/// shows while you work elsewhere says "Priya Shah is speaking" or "Nobody is speaking", as Slack's
/// huddle labels do.
public struct CallScreenReading: Sendable {
    struct Person: Equatable, Sendable {
        var name: String
        var me = false
        /// nil: the label didn't say.
        var muted: Bool?
        var talking = false
        var tile = false
    }

    /// On the element Teams draws around the person talking.
    static let talkingClass = "vdi-frame-occlusion"

    private var persons: [Person] = []
    private var labelled: [String] = []
    /// The window says who is talking in words, also when that is nobody.
    public private(set) var saysWhoTalks = false
    private var canLeave = false
    /// The look ended before the whole window was read.
    public var cut = false

    public init() {}

    /// Reads one element. `tile`: what this returned for its parent. The result is for its children.
    public mutating func visit(role: String, labels: [String], classes: [String], tile: Int?) -> Int? {
        // Text fields (what you type) are never read.
        guard !["AXTextField", "AXTextArea", "AXSecureTextField"].contains(role) else { return tile }
        var tile = tile
        if role == "AXMenuItem" { // a person's tile, or a button inside one: its content isn't the person's
            tile = labels.lazy.compactMap(Self.tile).first.map { persons.append($0); return persons.count - 1 }
        } else if role == "AXRow", let row = labels.lazy.compactMap(Self.row).first {
            persons.append(row)
        } else if role == "AXButton", labels.contains(where: CallMicButton.leavesCall) {
            canLeave = true
        }
        if let tile, classes.contains(Self.talkingClass) { persons[tile].talking = true }
        for l in labels {
            if let n = ScreenSpeakers.speakingName(in: l) {
                saysWhoTalks = true
                if !labelled.contains(n) { labelled.append(n) }
            } else if l.caseInsensitiveCompare("Nobody is speaking") == .orderedSame {
                saysWhoTalks = true
            }
        }
        return tile
    }

    /// Your own name, from your own tile.
    public var me: String? { persons.first(where: \.me)?.name }

    /// The call's own tiles are here: other windows have menu items and rows with names too (Teams' list
    /// of chats). Yours, one marked as talking, or (yours hidden) one with its mic beside the Leave button.
    private var hasTiles: Bool { me != nil || persons.contains { $0.talking || canLeave && $0.tile && $0.muted != nil } }
    public var isCall: Bool { hasTiles || saysWhoTalks }

    /// The others seen on the call.
    public var people: [String] { hasTiles ? others { _ in true } : [] }
    /// nil: this window doesn't say, or not all of it was read.
    public var muted: [String]? { hasTiles && !cut ? others { $0.muted == true } : nil }
    /// The others marked as talking right now.
    public var talking: [String] {
        let marked = others(\.talking)
        return marked + labelled.filter { n in !Self.same(n, me) && !marked.contains { Self.same($0, n) } }
    }

    private func others(_ which: (Person) -> Bool) -> [String] {
        Self.others(persons.filter { !$0.me && which($0) }.map(\.name), me: me)
    }

    /// Each name once, without yours.
    public static func others(_ names: [String], me: String?) -> [String] {
        names.reduce(into: []) { all, n in if !same(n, me), !all.contains(where: { same($0, n) }) { all.append(n) } }
    }

    public static func same(_ a: String, _ b: String?) -> Bool { b.map { a.caseInsensitiveCompare($0) == .orderedSame } ?? false }

    // MARK: labels

    /// "Priya Shah (Guest), muted, Context menu is available", "Myself video, Asha Iyer, Unmuted, Has context menu".
    static func tile(_ label: String) -> Person? {
        var parts = split(label)
        guard label.count <= 300, parts.count >= 2, let menu = parts.firstIndex(where: { $0.lowercased().contains("context menu") }) else { return nil }
        parts.remove(at: menu)
        let mine = parts.firstIndex { $0.lowercased().hasPrefix("myself") }
        if let mine { parts.remove(at: mine) }
        var p = person(parts, me: mine != nil || label.lowercased().contains("(you)"))
        p?.tile = true
        return p
    }

    /// "Priya Shah, Organizer, Unmuted": a row of the People panel. It must say muted or not.
    static func row(_ label: String) -> Person? {
        guard label.count <= 300, let p = person(split(label), me: label.lowercased().contains("(you)")), p.muted != nil else { return nil }
        return p
    }

    private static func split(_ label: String) -> [String] {
        label.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The name among a tile's or row's parts, and the mic's state.
    private static func person(_ parts: [String], me: Bool) -> Person? {
        func says(_ word: String) -> Bool { parts.contains { $0.range(of: "\\b\(word)\\b", options: [.regularExpression, .caseInsensitive]) != nil } }
        let isName = parts.map(ScreenSpeakers.isName)
        guard let i = isName.firstIndex(of: true) else { return nil }
        // "Shah, Priya (External), muted": a lone surname keeps the part after it.
        let whole = i + 1 < parts.count && isName[i + 1] && !parts[i].contains(" ") ? parts[i] + ", " + parts[i + 1] : parts[i]
        guard let name = ScreenSpeakers.cleanName(whole) else { return nil }
        return Person(name: name, me: me, muted: says("unmuted") ? false : says("muted") ? true : nil)
    }
}
