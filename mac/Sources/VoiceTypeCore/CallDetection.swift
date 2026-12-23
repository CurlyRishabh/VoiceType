import Foundation

/// Apps whose use of the microphone means "you are on a call". Matched on the bundle id of the
/// process that has input running (browsers record from a helper process, so prefixes).
public enum CallApps {
    public struct App: Equatable, Sendable {
        public let name: String
        /// What a meeting started from this app is called.
        public let meetingTitle: String
        /// A browser: a call in a web page (Google Meet, Teams on the web…).
        public let isBrowser: Bool
        /// Muting yourself may close the microphone, so a closed one says less (Slack does; a web page may).
        public var closesMicOnMute: Bool { isBrowser || name == "Slack" }
        /// A window you can't see is not redrawn: its mute button keeps the old label, and a second press
        /// does the same again instead of undoing the first (measured, Slack 4.53).
        public var freezesOutOfView: Bool { name == "Slack" }
    }

    static let known: [(prefix: String, app: App)] = [
        ("us.zoom.", App(name: "Zoom", meetingTitle: "Zoom call", isBrowser: false)),
        ("com.microsoft.teams", App(name: "Microsoft Teams", meetingTitle: "Teams call", isBrowser: false)),
        ("com.tinyspeck.slackmacgap", App(name: "Slack", meetingTitle: "Slack huddle", isBrowser: false)),
        ("com.apple.FaceTime", App(name: "FaceTime", meetingTitle: "FaceTime call", isBrowser: false)),
        ("com.cisco.webex", App(name: "Webex", meetingTitle: "Webex meeting", isBrowser: false)),
        ("Cisco-Systems.Spark", App(name: "Webex", meetingTitle: "Webex meeting", isBrowser: false)),
        ("com.hnc.Discord", App(name: "Discord", meetingTitle: "Discord call", isBrowser: false)),
        ("net.whatsapp.WhatsApp", App(name: "WhatsApp", meetingTitle: "WhatsApp call", isBrowser: false)),
        ("desktop.WhatsApp", App(name: "WhatsApp", meetingTitle: "WhatsApp call", isBrowser: false)),
        ("com.skype.skype", App(name: "Skype", meetingTitle: "Skype call", isBrowser: false)),
        ("com.google.Chrome", App(name: "Chrome", meetingTitle: "Browser call", isBrowser: true)),
        ("com.apple.Safari", App(name: "Safari", meetingTitle: "Browser call", isBrowser: true)),
        // Safari's web pages use the mic through the shared WebKit process (so may other apps' web views).
        ("com.apple.WebKit", App(name: "a web page", meetingTitle: "Browser call", isBrowser: true)),
        ("company.thebrowser.", App(name: "Arc", meetingTitle: "Browser call", isBrowser: true)),
        ("com.microsoft.edgemac", App(name: "Edge", meetingTitle: "Browser call", isBrowser: true)),
        ("com.brave.Browser", App(name: "Brave", meetingTitle: "Browser call", isBrowser: true)),
        ("org.mozilla.firefox", App(name: "Firefox", meetingTitle: "Browser call", isBrowser: true)),
        ("com.vivaldi.Vivaldi", App(name: "Vivaldi", meetingTitle: "Browser call", isBrowser: true)),
        ("com.operasoftware.Opera", App(name: "Opera", meetingTitle: "Browser call", isBrowser: true)),
    ]

    public static func app(bundleID: String) -> App? {
        known.first { bundleID.hasPrefix($0.prefix) }?.app
    }

    /// Two windows of one call, by their titles: Teams' "Daily | Microsoft Teams" and, while you are in
    /// another window, its small "Meeting compact view | Daily | Microsoft Teams".
    public static func sameCall(_ a: String, _ b: String) -> Bool {
        // Only the name itself: an organisation or account after it is the same for every call.
        func name(_ title: String) -> String {
            let parts = title.lowercased().components(separatedBy: " | ").map { $0.trimmingCharacters(in: .whitespaces) }
            return parts.first { $0 != "meeting compact view" } ?? ""
        }
        return name(a) == name(b) && !["", "microsoft teams"].contains(name(a))
    }
}

/// When a call starts and ends, from snapshots of which call apps use the microphone and play sound.
/// A call "starts" once an app has held the mic for `startAfter` seconds (a voice message or a quick
/// dictation in Slack doesn't count). It "ends" when that app has neither the mic nor sound any more:
/// call apps keep both open for the whole call, so a few seconds are enough (a device switch drops both
/// for a moment). With only the mic closed you may just be muted: that takes `endAfter` seconds, and
/// the event says it isn't sure; when that app then lets go of the sound too, the end comes again,
/// sure. Another app's call never keeps this one going.
public struct CallWatch: Sendable {
    public enum Event: Equatable, Sendable {
        case started(CallApps.App)
        /// `sure`: the app has let go of the mic and of the sound, so nobody can be talking any more.
        case ended(CallApps.App, sure: Bool)
    }

    public var startAfter: Double
    public var endAfter: Double
    /// Without mic and sound; the longer one for apps that close the mic on mute (muted and alone, or
    /// everybody silent, can look like this for a while).
    public var goneAfter: Double
    public var goneAfterIfMuted: Double
    private var since: [String: Double] = [:]
    private var lastMic = 0.0, lastUse = 0.0
    public private(set) var active: CallApps.App?
    /// The call that ended without being sure, until it is or a call starts.
    private var fading: CallApps.App?

    public init(startAfter: Double = 6, endAfter: Double = 20, goneAfter: Double = 6, goneAfterIfMuted: Double = 12) {
        self.startAfter = startAfter
        self.endAfter = endAfter
        self.goneAfter = goneAfter
        self.goneAfterIfMuted = goneAfterIfMuted
    }

    /// `mic`, `sound`: call apps with input and with output running now; `now`: seconds on any monotonic
    /// clock; `switched`: the default microphone or output just changed (apps close and reopen theirs: the wait starts again).
    public mutating func feed(mic: [CallApps.App], sound: [CallApps.App], now: Double, switched: Bool = false) -> Event? {
        let names = Set(mic.map(\.name))
        since = since.filter { names.contains($0.key) }
        for n in names where since[n] == nil { since[n] = now }
        if let call = active ?? fading {
            if mic.contains(call) || switched { lastMic = now }
            if mic.contains(call) || sound.contains(call) || switched { lastUse = now }
            let gone = now - lastUse >= (call.closesMicOnMute ? goneAfterIfMuted : goneAfter)
            if gone || active != nil && now - lastMic >= endAfter {
                active = nil
                fading = gone ? nil : call
                return .ended(call, sure: gone)
            }
            if active != nil { return nil }
        }
        // A native call app wins over a browser that also has the mic; so does the call that may only
        // be muted (talking to a chatbot meanwhile is no new call).
        let ready = mic.filter { now - (since[$0.name] ?? now) >= startAfter }
        guard let app = ready.first(where: { !$0.isBrowser || $0 == fading }) ?? (fading == nil ? ready.first : nil) else { return nil }
        active = app
        fading = nil
        lastMic = now
        lastUse = now
        return .started(app)
    }
}
