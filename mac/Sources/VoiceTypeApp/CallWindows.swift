import ApplicationServices
import Foundation
import VoiceTypeCore

/// A call app's windows through Accessibility. `AXWindows` lists only the windows on the current
/// Space, so a call in its own Space (you in a full-screen app) needs the rest of this.
enum CallWindows {
    /// The windows on this Space, then the app's main and focused windows: it names those on any Space.
    static func listed(_ app: AXUIElement) -> [AXUIElement] {
        func read(_ name: String) -> AnyObject? {
            var value: AnyObject?
            return AXUIElementCopyAttributeValue(app, name as CFString, &value) == .success ? value : nil
        }
        var out = (read(kAXWindowsAttribute) as? [AXUIElement]) ?? []
        for case let w? in [read(kAXMainWindowAttribute), read(kAXFocusedWindowAttribute)] where CFGetTypeID(w) == AXUIElementGetTypeID() {
            if !out.contains(where: { CFEqual($0, w) }) { out.append(w as! AXUIElement) }
        }
        return out
    }

    /// Those of an app's windows you can see at least a part of. Only ordinary windows (layer 0) count as
    /// covers: above them are see-through overlays (Notification Centre's fills the screen).
    static func inView(_ windows: [AXUIElement], pid: pid_t) -> [AXUIElement] {
        guard let windowID, !windows.isEmpty else { return [] }
        var displays = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        CGGetActiveDisplayList(16, &displays, &count)
        let screens = displays.prefix(Int(count)).map(CGDisplayBounds)
        let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var covers: [CGRect] = [], seen = Set<CGWindowID>()
        for w in listed { // front to back
            guard let b = w[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: b) else { continue }
            if w[kCGWindowOwnerPID as String] as? pid_t == pid, let id = w[kCGWindowNumber as String] as? CGWindowID,
               WindowCover.shows(frame, on: screens, under: covers) { seen.insert(id) }
            if w[kCGWindowLayer as String] as? Int == 0, w[kCGWindowAlpha as String] as? Double == 1 { covers.append(frame) }
        }
        return windows.filter { w in
            var id: CGWindowID = 0
            AXUIElementSetMessagingTimeout(w, 0.2)
            return windowID(w, &id) == .success && seen.contains(id)
        }
    }

    /// An app's windows on any Space (a huddle or call in its own window), through the system's
    /// private remote-token call, by element id, as window switchers (AltTab) do. Looked up at run
    /// time, so a macOS without it only loses this.
    /// Ids count up while an app runs: the windows of a Slack open for days are in the thousands
    /// (7,533 and up, measured). About 90 ids take a millisecond, so each call goes on for its
    /// `budget` from where the last one stopped, and keeps the windows found before.
    struct Search {
        private var next: UInt64 = 0
        private var found: [AXUIElement] = []
        static let maxID: UInt64 = 100_000

        mutating func windows(pid: pid_t, budget: TimeInterval = 0.3) -> [AXUIElement] {
            guard let create = createWithToken else { return [] }
            let deadline = ProcessInfo.processInfo.systemUptime + budget
            // Closed since. A window that answers late stays, and so do the rest when the time is up.
            found.removeAll { w in
                var role: AnyObject?
                return ProcessInfo.processInfo.systemUptime < deadline
                    && AXUIElementCopyAttributeValue(w, kAXRoleAttribute as CFString, &role) == .invalidUIElement
            }
            // pid, 0, "coco", element id: 20 bytes.
            var token = Data(count: 20)
            token.replaceSubrange(0..<4, with: withUnsafeBytes(of: pid) { Data($0) })
            token.replaceSubrange(8..<12, with: withUnsafeBytes(of: Int32(0x636f636f)) { Data($0) })
            for _ in 0..<Self.maxID {
                let left = deadline - ProcessInfo.processInfo.systemUptime
                guard left > 0 else { break }
                token.replaceSubrange(12..<20, with: withUnsafeBytes(of: next) { Data($0) })
                next = (next + 1) % Self.maxID
                guard let e = create(token as CFData)?.takeRetainedValue() else { continue }
                AXUIElementSetMessagingTimeout(e, Float(min(0.05, left)))
                if CallWindows.isWindow(e, pid: pid), !found.contains(where: { CFEqual($0, e) }) { found.append(e) }
            }
            return found
        }
    }

    private static func isWindow(_ e: AXUIElement, pid: pid_t) -> Bool {
        var role: AnyObject?
        var owner: pid_t = 0
        return AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &role) == .success && role as? String == kAXWindowRole as String
            && AXUIElementGetPid(e, &owner) == .success && owner == pid
    }

    /// The system's number for an accessibility window, also private: without it no window counts as in view.
    private typealias WindowID = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let windowID = symbol("_AXUIElementGetWindow").map { unsafeBitCast($0, to: WindowID.self) }

    private typealias CreateWithToken = @convention(c) (CFData) -> Unmanaged<AXUIElement>?
    private static let createWithToken = symbol("_AXUIElementCreateWithRemoteToken").map { unsafeBitCast($0, to: CreateWithToken.self) }

    private static func symbol(_ name: String) -> UnsafeMutableRawPointer? {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) // RTLD_DEFAULT
    }

    /// Titled like a call ("Huddle", "Meeting", "Call").
    static func isCallTitle(_ title: String) -> Bool {
        let t = title.lowercased()
        return t.contains("huddle") || t.contains("meeting") || t.contains("call")
    }

    static func title(_ window: AXUIElement) -> String {
        AXUIElementSetMessagingTimeout(window, 0.2)
        var title: AnyObject?
        AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &title)
        return title as? String ?? ""
    }

    static func callFirst(_ windows: [AXUIElement]) -> [AXUIElement] {
        windows.map { ($0, isCallTitle(title($0))) }.sorted { $0.1 && !$1.1 }.map(\.0)
    }
}
