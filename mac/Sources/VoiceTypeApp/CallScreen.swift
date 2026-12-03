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
    /// Per poll, all windows together.
    static let budget: TimeInterval = 0.15
    static let maxElements = 4000

    var onSighting: ((ScreenSighting) -> Void)?

    private let queue = DispatchQueue(label: "call-screen", qos: .utility)
    private var timer: DispatchSourceTimer?
    private let startUptime: TimeInterval
    // `queue` only.
    private var sightings: [ScreenSighting] = []
    private var enabled = Set<pid_t>()
    /// Windows where speaking labels were found: read first next time.
    private var hotWindows: [pid_t: String] = [:]
    private var polls = 0, hits = 0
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
            Diagnostics.log("call screen: \(self.hits) of \(self.polls) reads saw someone speaking")
        }
    }

    private func poll() {
        guard !stopped, AXIsProcessTrusted() else { return }
        let running = NSWorkspace.shared.runningApplications.filter { app in
            guard let id = app.bundleIdentifier, !app.isTerminated else { return false }
            return Self.apps.contains { id.hasPrefix($0) }
        }
        guard !running.isEmpty else { return }
        polls += 1
        let deadline = ProcessInfo.processInfo.systemUptime + Self.budget
        var names: [String] = []
        for app in running {
            names += speaking(pid: app.processIdentifier, deadline: deadline)
        }
        let unique = names.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        guard !unique.isEmpty else { return }
        hits += 1
        let s = ScreenSighting(at: ProcessInfo.processInfo.systemUptime - startUptime, names: unique)
        sightings.append(s)
        onSighting?(s)
    }

    /// Names the app's windows mark as speaking right now.
    private func speaking(pid: pid_t, deadline: TimeInterval) -> [String] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        if !enabled.contains(pid) {
            // Electron (Slack) and web views build their tree only once asked.
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            enabled.insert(pid)
        }
        var windows = (Self.attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        // Call windows first: the one that had names last time, then any titled like a call.
        let hot = hotWindows[pid]
        windows.sort { a, b in Self.rank(a, hot: hot) > Self.rank(b, hot: hot) }
        var found: [String] = []
        for w in windows {
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }
            let names = scan(w, deadline: deadline)
            if !names.isEmpty {
                found += names
                hotWindows[pid] = Self.attribute(w, kAXTitleAttribute) as? String ?? ""
                break // one call window per app
            }
        }
        return found
    }

    private static func rank(_ w: AXUIElement, hot: String?) -> Int {
        let title = (attribute(w, kAXTitleAttribute) as? String ?? "").lowercased()
        if let hot, title == hot.lowercased() { return 3 }
        if title.contains("huddle") || title.contains("meeting") || title.contains("call") { return 2 }
        return 0
    }

    private static let attrs = [kAXRoleAttribute, kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute, kAXHelpAttribute, kAXChildrenAttribute] as CFArray

    /// Breadth-first over one window, reading the labels of each element in one call.
    private func scan(_ window: AXUIElement, deadline: TimeInterval) -> [String] {
        var queue = [window], next = 0, names: [String] = []
        while next < queue.count, next < Self.maxElements, ProcessInfo.processInfo.systemUptime < deadline {
            let e = queue[next]
            next += 1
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
