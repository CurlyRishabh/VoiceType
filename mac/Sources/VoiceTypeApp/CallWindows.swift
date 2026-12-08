import ApplicationServices
import Foundation

/// A call app's windows through Accessibility. `AXWindows` lists only the windows on the current
/// Space, so a call in its own Space (you in a full-screen app) needs `otherSpaces`.
enum CallWindows {
    static func listed(_ app: AXUIElement) -> [AXUIElement] {
        var value: AnyObject?
        AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
        return (value as? [AXUIElement]) ?? []
    }

    /// Windows on any Space, through the system's private remote-token call, by element id, as window
    /// switchers (AltTab) do: about 30 ms for an app. Looked up at run time, so a macOS without it
    /// only loses this. Stops after `budget` seconds (an app that doesn't answer). Known limit: only
    /// element ids below 1000, so a window opened after weeks of an app running can be missed.
    static func otherSpaces(pid: pid_t, budget: TimeInterval = 0.3) -> [AXUIElement] {
        guard let create = createWithToken else { return [] }
        let deadline = ProcessInfo.processInfo.systemUptime + budget
        // pid, 0, "coco", element id: 20 bytes.
        var token = Data(count: 20)
        token.replaceSubrange(0..<4, with: withUnsafeBytes(of: pid) { Data($0) })
        token.replaceSubrange(8..<12, with: withUnsafeBytes(of: Int32(0x636f636f)) { Data($0) })
        var out: [AXUIElement] = []
        for id in UInt64(0)..<1000 {
            let left = deadline - ProcessInfo.processInfo.systemUptime
            guard left > 0 else { break }
            token.replaceSubrange(12..<20, with: withUnsafeBytes(of: id) { Data($0) })
            guard let e = create(token as CFData)?.takeRetainedValue() else { continue }
            AXUIElementSetMessagingTimeout(e, Float(min(0.05, left)))
            var role: AnyObject?
            var owner: pid_t = 0
            if AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &role) == .success, role as? String == kAXWindowRole as String,
               AXUIElementGetPid(e, &owner) == .success, owner == pid {
                out.append(e)
            }
        }
        return out
    }

    private typealias CreateWithToken = @convention(c) (CFData) -> Unmanaged<AXUIElement>?
    private static let createWithToken: CreateWithToken? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementCreateWithRemoteToken") else { return nil } // RTLD_DEFAULT
        return unsafeBitCast(symbol, to: CreateWithToken.self)
    }()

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
