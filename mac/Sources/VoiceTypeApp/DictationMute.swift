import AppKit
import ApplicationServices
import CoreAudio
import Synchronization
import VoiceTypeCore

/// Optional quiet while you dictate (Settings › Dictation, both off by default):
/// * speakers: every output device in use is muted, and unmuted again when you stop;
/// * call mic: in a Teams, Slack, Zoom… call, the app's own mute button is pressed, and pressed
///   again when you stop, so the call doesn't hear what you dictate.
/// Only what VoiceType changed is put back: a device you had muted, or a call you were already muted
/// in, is left as it was. Main-thread API. Speakers are switched on their own queue (quick, so the
/// stop sound can wait for it); the call app is read and pressed on another (it can take a moment).
final class DictationMute {
    private let speakerQueue = DispatchQueue(label: "dictation-mute-speakers", qos: .userInitiated)
    private let callQueue = DispatchQueue(label: "dictation-mute-call", qos: .userInitiated)
    /// Raised by every begin and end: work for an older dictation stops.
    private let current = Atomic<Int>(0)
    private var speakers: [AudioObjectID] = [] // speakerQueue only
    private var call: (button: AXUIElement, app: String)? // callQueue only
    /// The call VoiceType muted, while it is muted. Slack closes the mic when you mute: without this,
    /// a long dictation would look like the end of the call (and stop a meeting recording of it).
    static let heldCall = Mutex<CallApps.App?>(nil)
    /// The mic button found last time, per app: the next dictation in the same call skips the search.
    private var known: [pid_t: AXUIElement] = [:] // callQueue only

    /// Called once the recording is kept (a hold or hands-free, not a quick tap). The speakers wait
    /// `speakersAfter` seconds, so the start sound is heard.
    func begin(speakers muteSpeakers: Bool, callMic: Bool, speakersAfter delay: TimeInterval) {
        guard muteSpeakers || callMic else { return }
        let gen = current.add(1, ordering: .relaxed).newValue
        if muteSpeakers {
            speakerQueue.asyncAfter(deadline: .now() + delay) { if self.current.load(ordering: .relaxed) == gen { self.muteSpeakers() } }
        }
        if callMic { callQueue.async { self.muteCall(gen) } }
    }

    /// Puts back what `begin` changed. The speakers are back on when this returns; `wait` also waits
    /// for the call app (at quit).
    func end(wait: Bool = false) {
        current.add(1, ordering: .relaxed)
        speakerQueue.sync { restoreSpeakers() }
        if wait { callQueue.sync { restoreCall() } } else { callQueue.async { self.restoreCall() } }
    }

    /// Headless test: also print each step.
    static var echo = false
    private static func note(_ line: String) {
        Diagnostics.log("mute: " + line)
        if echo { print(line); fflush(stdout) }
    }

    // MARK: - Speakers

    /// Output devices muted by VoiceType, by UID, until they are unmuted: a crash or a forced quit
    /// mid-dictation is put right at the next launch.
    private static let leftoverKey = "dictation_muted_outputs"

    private func muteSpeakers() {
        var uids: [String] = []
        for device in Self.outputsInUse() where Self.mute(device) == false {
            guard Self.setMute(device, true) else { continue }
            speakers.append(device)
            if let uid = AudioDevices.uid(device) { uids.append(uid) }
        }
        if !uids.isEmpty { UserDefaults.standard.set(uids, forKey: Self.leftoverKey) }
        if speakers.isEmpty { Self.note("speakers: nothing to mute (already muted, or no mute control)") }
    }

    private func restoreSpeakers() {
        for device in speakers where Self.mute(device) == true { _ = Self.setMute(device, false) }
        speakers = []
        UserDefaults.standard.removeObject(forKey: Self.leftoverKey)
    }

    /// At launch: unmutes devices a dictation muted when VoiceType didn't get to put them back.
    static func restoreLeftovers() {
        guard let uids = UserDefaults.standard.stringArray(forKey: leftoverKey) else { return }
        for uid in uids {
            guard let device = device(uid: uid), mute(device) == true else { continue }
            _ = setMute(device, false)
        }
        UserDefaults.standard.removeObject(forKey: leftoverKey)
        Self.note("speakers left muted by the last run unmuted (\(uids.count))")
    }

    /// The default output, plus every real output device something is playing through (a call app
    /// may use a headset that isn't the default). Virtual devices (a call app's own) are left alone.
    private static func outputsInUse() -> [AudioObjectID] {
        var out: [AudioObjectID] = []
        if let d = AudioDevices.defaultOutput { out.append(d) }
        for d in allDevices() where !out.contains(d) {
            guard hasOutput(d), (AudioDevices.get(d, kAudioDevicePropertyDeviceIsRunningSomewhere, UInt32(0)) ?? 0) != 0,
                  AudioDevices.get(d, kAudioDevicePropertyTransportType, UInt32(0)) != kAudioDeviceTransportTypeVirtual else { continue }
            out.append(d)
        }
        return out
    }

    private static func allDevices() -> [AudioObjectID] {
        var addr = AudioDevices.address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func hasOutput(_ device: AudioObjectID) -> Bool {
        var addr = AudioDevices.address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr && size > 0
    }

    private static func device(uid: String) -> AudioObjectID? {
        allDevices().first { AudioDevices.uid($0) == uid }
    }

    /// The device's output mute; nil when it has none (some HDMI and USB devices).
    private static func mute(_ device: AudioObjectID) -> Bool? {
        AudioDevices.get(device, kAudioDevicePropertyMute, UInt32(0), scope: kAudioObjectPropertyScopeOutput).map { $0 != 0 }
    }

    private static func setMute(_ device: AudioObjectID, _ on: Bool) -> Bool {
        var addr = AudioDevices.address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(device, &addr, &settable) == noErr, settable.boolValue else { return false }
        var value: UInt32 = on ? 1 : 0
        return AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    // MARK: - Call mic

    /// Per try, all windows of all call apps together.
    private static let budget: TimeInterval = 0.5
    private static let maxElements = 6000
    /// For the log when no button is found (callQueue only).
    private static var lastRead = ""

    private func muteCall(_ gen: Int) {
        guard AXIsProcessTrusted() else {
            Self.note("call mic not muted: Accessibility is off for VoiceType")
            return
        }
        // The native call apps that have the mic open now (a muted Slack huddle closes the mic: nothing to do).
        let inCall = Set((CallDetector.testCall() ?? CallDetector.appsUsingMic()).filter { !$0.isBrowser }.map(\.name))
        guard !inCall.isEmpty else {
            Self.note("call mic: no call app has the mic open")
            return
        }
        let apps = NSWorkspace.shared.runningApplications.filter { app in
            guard let id = app.bundleIdentifier, !app.isTerminated, app.activationPolicy == .regular,
                  let call = CallApps.app(bundleID: id) else { return false }
            return inCall.contains(call.name)
        }
        // An Electron app (Slack) builds its accessibility tree only once asked: try again briefly.
        for attempt in 0..<3 {
            guard current.load(ordering: .relaxed) == gen else { return }
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.15) }
            for app in apps {
                let pid = app.processIdentifier
                let cached = known[pid].flatMap { b in Self.state(b).map { (element: b, state: $0) } }
                guard let button = cached ?? Self.micButton(pid: pid) else { continue }
                known[pid] = button.element
                guard current.load(ordering: .relaxed) == gen else { return }
                let name = app.localizedName ?? "call app"
                if button.state == .muted {
                    Self.note("already muted in \(name)")
                    return
                }
                guard AXUIElementPerformAction(button.element, kAXPressAction as CFString) == .success else {
                    Self.note("\(name) mic button didn't press")
                    return
                }
                call = (button.element, name)
                Self.heldCall.withLock { $0 = CallApps.app(bundleID: app.bundleIdentifier ?? "") }
                Self.note("muted the mic in \(name)")
                return
            }
        }
        Self.note("no mic button found in \(inCall.sorted().joined(separator: ", ")) (last read: \(Self.lastRead))")
    }

    /// Unmutes the call only if it still shows the mute VoiceType pressed (you may have unmuted yourself).
    private func restoreCall() {
        guard let call else { return }
        self.call = nil
        Self.heldCall.withLock { $0 = nil }
        AXUIElementSetMessagingTimeout(call.button, 0.3)
        guard Self.state(call.button) == .muted else {
            Self.note("\(call.app) not unmuted (mic button changed or gone)")
            return
        }
        let ok = AXUIElementPerformAction(call.button, kAXPressAction as CFString) == .success
        Self.note("\(ok ? "unmuted" : "couldn't unmute") the mic in \(call.app)")
    }

    private static let attrs = [kAXRoleAttribute, kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute, kAXChildrenAttribute] as CFArray

    private static func labels(_ v: [AnyObject]) -> [String] { (1...3).compactMap { v[$0] as? String }.filter { !$0.isEmpty } }

    private static func state(_ button: AXUIElement) -> CallMicButton.State? {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(button, attrs, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
              let v = values as? [AnyObject], v.count == 5 else { return nil }
        return CallMicButton.state(labels(v))
    }

    /// The app's own mic button, breadth-first over its windows, call-titled windows first.
    private static func micButton(pid: pid_t) -> (element: AXUIElement, state: CallMicButton.State)? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        // Left on: the meeting's speaker reading switches it on too, and switching it off makes Slack
        // drop its tree while a later dictation needs it again.
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var listed: AnyObject?
        AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &listed)
        var windows = (listed as? [AXUIElement]) ?? []
        for w in otherSpaceWindows(pid: pid) where !windows.contains(where: { CFEqual($0, w) }) { windows.append(w) }
        let ranked = windows.map { w -> (AXUIElement, Bool) in
            AXUIElementSetMessagingTimeout(w, 0.2)
            var title: AnyObject?
            AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &title)
            let t = (title as? String ?? "").lowercased()
            return (w, t.contains("huddle") || t.contains("meeting") || t.contains("call"))
        }.sorted { $0.1 && !$1.1 }.map(\.0)
        let deadline = ProcessInfo.processInfo.systemUptime + budget
        var queue = ranked, next = 0
        defer { lastRead = "\(windows.count) windows, \(next) elements" }
        while next < queue.count, next < maxElements, ProcessInfo.processInfo.systemUptime < deadline {
            let e = queue[next]
            next += 1
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(e, attrs, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
                  let v = values as? [AnyObject], v.count == 5 else { continue }
            let role = v[0] as? String ?? ""
            if role == kAXButtonRole as String || role == kAXCheckBoxRole as String, let state = CallMicButton.state(labels(v)) {
                return (e, state)
            }
            if let kids = v[4] as? [AXUIElement] { queue.append(contentsOf: kids) }
        }
        return nil
    }

    /// Windows on other Spaces are missing from AXWindows: a call in its own Space while you dictate
    /// in a full-screen app. The system's private remote-token call reaches them by element id, as
    /// window switchers (AltTab) do. Looked up at run time, so a macOS without it only loses this.
    private typealias CreateWithToken = @convention(c) (CFData) -> Unmanaged<AXUIElement>?
    private static let createWithToken: CreateWithToken? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementCreateWithRemoteToken") else { return nil } // RTLD_DEFAULT
        return unsafeBitCast(symbol, to: CreateWithToken.self)
    }()

    private static func otherSpaceWindows(pid: pid_t) -> [AXUIElement] {
        guard let create = createWithToken else { return [] }
        // pid, 0, "coco", element id: 20 bytes.
        var token = Data(count: 20)
        token.replaceSubrange(0..<4, with: withUnsafeBytes(of: pid) { Data($0) })
        token.replaceSubrange(8..<12, with: withUnsafeBytes(of: Int32(0x636f636f)) { Data($0) })
        var out: [AXUIElement] = []
        for id in UInt64(0)..<1000 {
            token.replaceSubrange(12..<20, with: withUnsafeBytes(of: id) { Data($0) })
            guard let e = create(token as CFData)?.takeRetainedValue() else { continue }
            AXUIElementSetMessagingTimeout(e, 0.05)
            var role: AnyObject?
            if AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &role) == .success, role as? String == kAXWindowRole as String {
                out.append(e)
            }
        }
        return out
    }
}
