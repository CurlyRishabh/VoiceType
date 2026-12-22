import AppKit
import ApplicationServices
import VoiceTypeCore

/// While a meeting records: reads who is on the call, who is muted and who the call app marks as
/// speaking (Microsoft Teams, Slack huddles) from its windows through Accessibility, about once a
/// second. Read-only, with a time and size budget, off the main thread. Only the names and times are
/// kept (screen.json and meeting.json in the meeting folder); no other screen text is stored.
final class CallScreenWatcher {
    /// Bundle id prefixes of the apps read: Teams (new and classic) and Slack.
    static let apps = ["com.microsoft.teams", "com.tinyspeck.slackmacgap"]
    static let every: TimeInterval = 1.0
    /// After `quietPolls` reads that found no call window, read only every `slowEvery` ticks (5 s).
    static let quietPolls = 30
    static let slowEvery = 5
    /// Seconds with no call app on the mic before call-titled windows are read anyway.
    static let mutedAfter = 15
    /// Per poll, all windows together. Teams: about 0.06 ms an element, 600 to 2,000 of them.
    static let budget: TimeInterval = 0.3
    static let maxElements = 4000

    /// Each read of a call window, also one that saw nobody speaking (needed to tell a real mark
    /// from a label that never goes away).
    var onSighting: ((ScreenSighting) -> Void)?
    /// Someone new on the call: everyone else seen so far, and your own name there.
    var onPeople: (([String], String?) -> Void)?

    private let queue = DispatchQueue(label: "call-screen", qos: .utility)
    private var timer: DispatchSourceTimer?
    private let startUptime: TimeInterval
    // `queue` only.
    /// Apps whose accessibility tree this watcher switched on (switched off again at stop).
    private var enabled: [pid_t: Bool] = [:]
    /// The call window found last time: read first next time.
    private var hotWindows: [pid_t: String] = [:]
    /// The app's windows on other Spaces (the call in its own Space while you work full screen),
    /// looked for again every `offSpaceEvery` seconds.
    private var offSpace: [pid_t: (at: TimeInterval, search: CallWindows.Search, windows: [AXUIElement])] = [:]
    static let offSpaceEvery: TimeInterval = 10
    /// The call apps (CallApps names) seen using the mic since the meeting started: only these are read.
    private var inCall = Set<String>()
    /// The call apps playing sound at the check before.
    private var sounding = Set<String>()
    private var ticks = 0, polls = 0, hits = 0, quiet = 0
    /// Reads that found the call window, and reads the budget cut short (to tune it from real calls).
    private var calls = 0, cuts = 0
    private var people: [String] = [], me: String?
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
            Diagnostics.log("call screen: \(self.hits) of \(self.polls) reads saw someone speaking, \(self.calls) the call window, \(self.cuts) cut short; "
                + "\(self.people.count) others seen (apps in call: \(self.inCall.sorted().joined(separator: ", ")))")
        }
    }

    private func poll() {
        // Turned off in Settings meanwhile: nothing more is read.
        guard !stopped, UserDefaults.standard.bool(forKey: Key.meetingScreenNames), AXIsProcessTrusted() else { return }
        ticks += 1
        // Which call app is in the call: Core Audio says who uses the mic (cheap), or plays sound two
        // checks in a row (you joined muted; a ping is shorter). Kept for the meeting, so muting
        // yourself (Slack may close the mic) doesn't stop the reading.
        if ticks % 3 == 1 {
            let read = Set(Self.apps.compactMap { CallApps.app(bundleID: $0)?.name }), (mic, sound) = CallDetector.appsUsingAudio()
            let now = read.intersection(sound.map(\.name))
            inCall.formUnion(read.intersection(mic.map(\.name)).union(now.intersection(sounding)))
            sounding = now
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
        let seen = running.compactMap { look(pid: $0.processIdentifier, deadline: deadline, titledOnly: titledOnly) }
        if ProcessInfo.processInfo.systemUptime >= deadline { cuts += 1 }
        let talking = seen.flatMap(\.talking).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        if seen.isEmpty { quiet += 1 } else { quiet = 0; calls += 1 }
        if !talking.isEmpty { hits += 1 }
        let muted = seen.compactMap(\.muted)
        onSighting?(ScreenSighting(at: ProcessInfo.processInfo.systemUptime - startUptime, names: talking, muted: muted.isEmpty ? nil : muted.flatMap { $0 }))
        let name = seen.lazy.compactMap(\.me).first ?? me, all = CallScreenReading.others(people + seen.flatMap(\.people), me: name)
        if all != people || name != me {
            people = all
            me = name
            onPeople?(people, me)
        }
    }

    /// What the app's call window shows right now; nil when none was found.
    private func look(pid: pid_t, deadline: TimeInterval, titledOnly: Bool) -> CallScreenReading? {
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
        // seconds) only when no call was found here: the call in its own Space while you work full screen.
        let here = CallWindows.listed(app)
        var found = scanRanked(here, pid: pid, deadline: deadline, titledOnly: titledOnly)
        if found == nil, ProcessInfo.processInfo.systemUptime < deadline {
            let now = ProcessInfo.processInfo.systemUptime
            if let cached = offSpace[pid], now - cached.at < Self.offSpaceEvery {} else {
                var search = offSpace[pid]?.search ?? .init()
                let windows = search.windows(pid: pid, budget: min(0.1, deadline - now))
                offSpace[pid] = (now, search, windows)
            }
            let elsewhere = (offSpace[pid]?.windows ?? []).filter { w in !here.contains { CFEqual($0, w) } }
            found = scanRanked(elsewhere, pid: pid, deadline: deadline, titledOnly: titledOnly)
        }
        return found
    }

    /// Call windows first (Teams' compact view: while it is there the big window stands still; then the
    /// one found last time, then any titled like a call), one call window per app.
    private func scanRanked(_ windows: [AXUIElement], pid: pid_t, deadline: TimeInterval, titledOnly: Bool) -> CallScreenReading? {
        let hot = hotWindows[pid]?.lowercased()
        let ranked = windows.map { w -> (window: AXUIElement, title: String, rank: Int) in
            let title = CallWindows.title(w)
            return (w, title, Self.rank(title.lowercased(), hot: hot))
        }.sorted { $0.rank > $1.rank }
        for w in ranked where !titledOnly || w.rank > 0 {
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }
            let reading = scan(w.window, deadline: deadline)
            if reading.isCall {
                hotWindows[pid] = w.title
                return reading
            }
        }
        return nil
    }

    private static func rank(_ title: String, hot: String?) -> Int {
        if title.hasPrefix("meeting compact view") { return 4 }
        if let hot, title == hot { return 3 }
        if CallWindows.isCallTitle(title) { return 2 }
        return 0
    }

    private static let attrs = [kAXRoleAttribute, kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute, kAXHelpAttribute, kAXChildrenAttribute, "AXDOMClassList"] as CFArray

    /// Breadth-first over one window, reading the labels of each element in one call.
    private func scan(_ window: AXUIElement, deadline: TimeInterval) -> CallScreenReading {
        var reading = CallScreenReading()
        var queue: [(element: AXUIElement, tile: Int?)] = [(window, nil)], next = 0
        while next < queue.count, next < Self.maxElements, ProcessInfo.processInfo.systemUptime < deadline {
            let (e, tile) = queue[next]
            next += 1
            AXUIElementSetMessagingTimeout(e, 0.1) // children don't take the app's timeout
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(e, Self.attrs, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
                  let v = values as? [AnyObject], v.count == 7 else { continue }
            let inside = reading.visit(role: v[0] as? String ?? "", labels: v[1...4].compactMap { $0 as? String }.filter { !$0.isEmpty },
                                       classes: v[6] as? [String] ?? [], tile: tile)
            if let kids = v[5] as? [AXUIElement] { queue.append(contentsOf: kids.map { ($0, inside) }) }
        }
        reading.cut = next < queue.count
        return reading
    }

    private static func attribute(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
}
