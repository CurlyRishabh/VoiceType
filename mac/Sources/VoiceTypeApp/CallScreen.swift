import AppKit
import ApplicationServices
import VoiceTypeCore

/// While a meeting records: reads who the call app marks as speaking (Microsoft Teams, Slack
/// huddles) from its windows through Accessibility, about once a second. Read-only, with a time and
/// size budget, off the main thread. Only the names and times are kept (screen.json in the meeting
/// folder); no other screen text is stored.
final class CallScreenWatcher {
    /// Bundle id prefixes of the apps read: Teams (new and classic) and Slack.
    static let apps = ["com.microsoft.teams", "com.tinyspeck.slackmacgap"]
    static let every: TimeInterval = 1.0
    /// After `quietPolls` reads with nobody marked, read only every `slowEvery` ticks (5 s).
    static let quietPolls = 30
    static let slowEvery = 5
    /// Seconds with no call app on the mic before call-titled windows are read anyway.
    static let mutedAfter = 15
    /// Per poll, all windows together.
    static let budget: TimeInterval = 0.15
    static let maxElements = 4000

    /// Each read of a call window, also one that saw nobody speaking (needed to tell a real mark
    /// from a label that never goes away).
    var onSighting: ((ScreenSighting) -> Void)?

    private let queue = DispatchQueue(label: "call-screen", qos: .utility)
    private var timer: DispatchSourceTimer?
    private let startUptime: TimeInterval
    // `queue` only.
    /// Apps whose accessibility tree this watcher switched on (switched off again at stop).
    private var enabled: [pid_t: Bool] = [:]
    /// Windows where speaking labels were found: read first next time.
    private var hotWindows: [pid_t: String] = [:]
    /// The app's windows on other Spaces (the call in its own Space while you work full screen),
    /// looked for again every `offSpaceEvery` seconds.
    private var offSpace: [pid_t: (at: TimeInterval, search: CallWindows.Search, windows: [AXUIElement])] = [:]
    static let offSpaceEvery: TimeInterval = 10
    /// The call apps (CallApps names) seen using the mic since the meeting started: only these are read.
    private var inCall = Set<String>()
    private var ticks = 0, polls = 0, hits = 0, quiet = 0
    private var stopped = false

    init(startUptime: TimeInterval) { self.startUptime = startUptime }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: Self.every, leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
        timer = t
    }

    /// Stops reading. Does not wait: a read in flight finishes on its own and is dropped.
    func stop() {
        queue.async {
            self.stopped = true
            self.timer?.cancel()
            self.timer = nil
            for (pid, turnedOn) in self.enabled where turnedOn {
                AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), "AXManualAccessibility" as CFString, kCFBooleanFalse)
            }
            Diagnostics.log("call screen: \(self.hits) of \(self.polls) reads saw someone speaking (apps in call: \(self.inCall.sorted().joined(separator: ", ")))")
        }
    }

    private func poll() {
        guard !stopped, AXIsProcessTrusted() else { return }
        ticks += 1
        // Which call app is in the call: Core Audio says who uses the mic (cheap). Kept for the
        // meeting, so muting yourself (Slack may close the mic) doesn't stop the reading.
        if ticks % 3 == 1 {
            for app in CallDetector.appsUsingMic() where Self.apps.contains(where: { CallApps.app(bundleID: $0)?.name == app.name }) {
                inCall.insert(app.name)
            }
        }
        // No call app has opened the mic (you joined muted, say): after a while, read the call
        // apps anyway, but only their windows titled like a call.
        let titledOnly = inCall.isEmpty
        guard !titledOnly || ticks >= Self.mutedAfter else { return }
        if quiet >= Self.quietPolls, ticks % Self.slowEvery != 0 { return }
        // Only the main app process (helpers have no windows and may not answer in time).
        let running = NSWorkspace.shared.runningApplications.filter { app in
            guard let id = app.bundleIdentifier, !app.isTerminated, app.activationPolicy == .regular,
                  Self.apps.contains(where: { id.hasPrefix($0) }), let call = CallApps.app(bundleID: id) else { return false }
            return titledOnly || inCall.contains(call.name)
        }
        guard !running.isEmpty else { return }
        polls += 1
        let deadline = ProcessInfo.processInfo.systemUptime + Self.budget
        var names: [String] = []
        for app in running {
            names += speaking(pid: app.processIdentifier, deadline: deadline, titledOnly: titledOnly)
        }
        let unique = names.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        if unique.isEmpty { quiet += 1 } else { quiet = 0; hits += 1 }
        onSighting?(ScreenSighting(at: ProcessInfo.processInfo.systemUptime - startUptime, names: unique))
    }

    /// Names the app's windows mark as speaking right now.
    private func speaking(pid: pid_t, deadline: TimeInterval, titledOnly: Bool) -> [String] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        if enabled[pid] == nil {
            // Electron (Slack) and web views build their tree only once asked.
            // Put back at stop only when it was readable and off (another tool may have switched it on).
            let was = Self.attribute(app, "AXManualAccessibility") as? Bool
            if was != true { AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) }
            enabled[pid] = was == false
        }
        // This Space's windows first; windows on other Spaces (looked for again every `offSpaceEvery`
        // seconds) only when nobody was found here: the call in its own Space while you work full screen.
        let here = CallWindows.listed(app)
        var found = scanRanked(here, pid: pid, deadline: deadline, titledOnly: titledOnly)
        if found.isEmpty, ProcessInfo.processInfo.systemUptime < deadline {
            let now = ProcessInfo.processInfo.systemUptime
            if let cached = offSpace[pid], now - cached.at < Self.offSpaceEvery {} else {
                var search = offSpace[pid]?.search ?? .init()
                let windows = CallWindows.hasMore(pid: pid, than: here.count) ? search.windows(pid: pid, budget: min(0.1, deadline - now)) : []
                offSpace[pid] = (now, search, windows)
            }
            let elsewhere = (offSpace[pid]?.windows ?? []).filter { w in !here.contains { CFEqual($0, w) } }
            found = scanRanked(elsewhere, pid: pid, deadline: deadline, titledOnly: titledOnly)
        }
        return found
    }

    /// Call windows first (the one that had names last time, then any titled like a call), one call
    /// window per app.
    private func scanRanked(_ windows: [AXUIElement], pid: pid_t, deadline: TimeInterval, titledOnly: Bool) -> [String] {
        let hot = hotWindows[pid]?.lowercased()
        let ranked = windows.map { w -> (window: AXUIElement, title: String, rank: Int) in
            let title = Self.attribute(w, kAXTitleAttribute) as? String ?? ""
            return (w, title, Self.rank(title.lowercased(), hot: hot))
        }.sorted { $0.rank > $1.rank }
        for w in ranked where !titledOnly || w.rank > 0 {
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }
            let names = scan(w.window, deadline: deadline)
            if !names.isEmpty {
                hotWindows[pid] = w.title
                return names
            }
        }
        return []
    }

    private static func rank(_ title: String, hot: String?) -> Int {
        if let hot, title == hot { return 3 }
        if CallWindows.isCallTitle(title) { return 2 }
        return 0
    }

    private static let attrs = [kAXRoleAttribute, kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute, kAXHelpAttribute, kAXChildrenAttribute] as CFArray

    /// Breadth-first over one window, reading the labels of each element in one call.
    private func scan(_ window: AXUIElement, deadline: TimeInterval) -> [String] {
        var queue = [window], next = 0, names: [String] = []
        while next < queue.count, next < Self.maxElements, ProcessInfo.processInfo.systemUptime < deadline {
            let e = queue[next]
            next += 1
            AXUIElementSetMessagingTimeout(e, 0.1) // children don't take the app's timeout
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(e, Self.attrs, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
                  let v = values as? [AnyObject], v.count == 6 else { continue }
            let role = v[0] as? String ?? ""
            // Text fields (what you type) are never read.
            if role != kAXTextFieldRole as String, role != kAXTextAreaRole as String, role != "AXSecureTextField" {
                for i in 1...4 {
                    if let label = v[i] as? String, !label.isEmpty, let n = ScreenSpeakers.speakingName(in: label), !names.contains(n) { names.append(n) }
                }
            }
            if let kids = v[5] as? [AXUIElement] { queue.append(contentsOf: kids) }
        }
        return names
    }

    private static func attribute(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
}
