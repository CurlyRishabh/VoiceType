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
    private var speakers: [(device: AudioObjectID, uid: String?)] = [] // speakerQueue only
    private var call: (button: AXUIElement, pid: pid_t, app: String, pressedAt: TimeInterval)? // callQueue only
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
            speakerQueue.asyncAfter(deadline: .now() + delay) { if self.isCurrent(gen) { self.muteSpeakers() } }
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

    private func isCurrent(_ gen: Int) -> Bool { current.load(ordering: .relaxed) == gen }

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
        for device in Self.outputsInUse() where Self.isMuted(device) == false && Self.setMute(device, true) {
            speakers.append((device, AudioDevices.uid(device)))
        }
        let uids = speakers.compactMap(\.uid)
        if !uids.isEmpty { UserDefaults.standard.set(uids, forKey: Self.leftoverKey) }
        if speakers.isEmpty { Self.note("speakers: nothing to mute (already muted, or no mute control)") }
    }

    private func restoreSpeakers() {
        for s in speakers {
            // A headset that reconnected meanwhile has a new id: find it again by its UID.
            let device = AudioDevices.isAlive(s.device) ? s.device : s.uid.flatMap(Self.device(uid:))
            if let device, Self.isMuted(device) == true { _ = Self.setMute(device, false) }
        }
        speakers = []
        UserDefaults.standard.removeObject(forKey: Self.leftoverKey)
    }

    /// At launch: unmutes devices a dictation muted when VoiceType didn't get to put them back.
    static func restoreLeftovers() {
        guard let uids = UserDefaults.standard.stringArray(forKey: leftoverKey) else { return }
        for uid in uids {
            guard let device = device(uid: uid), isMuted(device) == true else { continue }
            _ = setMute(device, false)
        }
        UserDefaults.standard.removeObject(forKey: leftoverKey)
        note("speakers left muted by the last run unmuted (\(uids.count))")
    }

    /// The default output, plus every real output device something is playing through (a call app
    /// may use a headset that isn't the default). Virtual devices (a call app's own) and aggregates
    /// (the meeting recorder's private one) are left alone.
    private static func outputsInUse() -> [AudioObjectID] {
        var out: [AudioObjectID] = []
        if let d = AudioDevices.defaultOutput { out.append(d) }
        for d in allDevices() where !out.contains(d) {
            let transport = AudioDevices.get(d, kAudioDevicePropertyTransportType, UInt32(0))
            guard !muteElements(d).isEmpty, (AudioDevices.get(d, kAudioDevicePropertyDeviceIsRunningSomewhere, UInt32(0)) ?? 0) != 0,
                  transport != kAudioDeviceTransportTypeVirtual, transport != kAudioDeviceTransportTypeAggregate else { continue }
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

    private static func device(uid: String) -> AudioObjectID? {
        allDevices().first { AudioDevices.uid($0) == uid }
    }

    private static func muteAddress(_ element: UInt32) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
    }

    /// Where the device's output mute is: the main element, or (some USB headsets and docks) only
    /// the first two channels. Empty when it has none (some HDMI devices); input-only devices too.
    private static func muteElements(_ device: AudioObjectID) -> [UInt32] {
        func settable(_ element: UInt32) -> Bool {
            var addr = muteAddress(element)
            var ok: DarwinBoolean = false
            return AudioObjectHasProperty(device, &addr) && AudioObjectIsPropertySettable(device, &addr, &ok) == noErr && ok.boolValue
        }
        if settable(kAudioObjectPropertyElementMain) { return [kAudioObjectPropertyElementMain] }
        return [1, 2].filter(settable)
    }

    private static func isMuted(_ device: AudioObjectID) -> Bool? {
        guard let element = muteElements(device).first else { return nil }
        var addr = muteAddress(element)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr ? value != 0 : nil
    }

    private static func setMute(_ device: AudioObjectID, _ on: Bool) -> Bool {
        let elements = muteElements(device)
        var value: UInt32 = on ? 1 : 0
        return !elements.isEmpty && elements.allSatisfy { element in
            var addr = muteAddress(element)
            return AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
        }
    }

    // MARK: - Call mic

    /// Per search of one app's windows (and once more for its windows on other Spaces).
    private static let budget: TimeInterval = 0.5
    private static let maxElements = 6000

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
        var alreadyMuted: [String] = []
        // An Electron app (Slack) builds its accessibility tree only once asked: try again briefly.
        for attempt in 0..<3 {
            guard isCurrent(gen) else { return }
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.15) }
            alreadyMuted = []
            for app in apps {
                let pid = app.processIdentifier
                let cached = known[pid].flatMap { b in Self.state(b).map { (element: b, state: $0) } }
                guard let button = cached ?? micButton(pid: pid, gen: gen) else { continue }
                known[pid] = button.element
                guard isCurrent(gen) else { return }
                let name = app.localizedName ?? "call app"
                if button.state == .muted {
                    alreadyMuted.append(name)
                    continue
                }
                guard AXUIElementPerformAction(button.element, kAXPressAction as CFString) == .success else {
                    Self.note("\(name) mic button didn't press")
                    return
                }
                call = (button.element, pid, name, ProcessInfo.processInfo.systemUptime)
                Self.heldCall.withLock { $0 = CallApps.app(bundleID: app.bundleIdentifier ?? "") }
                Self.note("muted the mic in \(name)")
                return
            }
            if !alreadyMuted.isEmpty { break }
        }
        if !alreadyMuted.isEmpty {
            Self.note("already muted in \(alreadyMuted.joined(separator: ", "))")
        } else {
            Self.note("no mic button found in \(inCall.sorted().joined(separator: ", ")) (last read: \(Self.lastRead))")
        }
    }

    /// Unmutes the call if it still shows the mute VoiceType pressed. Right after the press the app
    /// may not have flipped the button yet, and Electron apps may swap the button for a new one: it
    /// waits briefly and looks for the button again before deciding you unmuted yourself.
    private func restoreCall() {
        guard let call else { return }
        self.call = nil
        defer { Self.heldCall.withLock { $0 = nil } }
        var button = call.button
        let until = max(call.pressedAt + 0.6, ProcessInfo.processInfo.systemUptime + 0.2)
        while true {
            var state = Self.state(button)
            if state == nil, let found = micButton(pid: call.pid, gen: nil) {
                button = found.element
                state = found.state
                known[call.pid] = button
            }
            if state == .muted {
                let ok = AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
                Self.note("\(ok ? "unmuted" : "couldn't unmute") the mic in \(call.app)")
                return
            }
            guard ProcessInfo.processInfo.systemUptime < until else { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        Self.note("\(call.app) not unmuted (you unmuted yourself, or the mic button is gone)")
    }

    private static let attrs = [kAXRoleAttribute, kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute,
                                kAXValueAttribute, kAXEnabledAttribute, kAXChildrenAttribute] as CFArray
    private static let stateAttrs = [kAXRoleAttribute, kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute,
                                     kAXValueAttribute, kAXEnabledAttribute] as CFArray
    /// For the log when no button is found (callQueue only).
    private static var lastRead = ""

    /// The mic button's state from role, labels, toggle value and enabled (in `attrs` order).
    private static func state(_ v: [AnyObject]) -> CallMicButton.State? {
        let role = v[0] as? String ?? ""
        guard role == kAXButtonRole as String || role == kAXCheckBoxRole as String, (v[5] as? Bool) != false else { return nil }
        let labels = (1...3).compactMap { v[$0] as? String }.filter { !$0.isEmpty }
        // A toggle labelled "Mute" that is switched on (aria-pressed) shows you muted.
        let toggled = role == kAXCheckBoxRole as String ? (v[4] as? NSNumber).map { $0.intValue != 0 } : nil
        return CallMicButton.state(labels, toggledOn: toggled)
    }

    private static func state(_ button: AXUIElement) -> CallMicButton.State? {
        AXUIElementSetMessagingTimeout(button, 0.2)
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(button, stateAttrs, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
              let v = values as? [AnyObject], v.count == 6 else { return nil }
        return state(v)
    }

    /// The app's own mic button: its windows on this Space first, then those on other Spaces (a call
    /// in its own Space while you dictate in a full-screen app). `gen` nil: never cut short.
    private func micButton(pid: pid_t, gen: Int?) -> (element: AXUIElement, state: CallMicButton.State)? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        // Left on: the meeting's speaker reading switches it on too, and switching it off makes Slack
        // drop its tree while a later dictation needs it again.
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let here = CallWindows.listed(app)
        if let found = Self.search(here, deadline: ProcessInfo.processInfo.systemUptime + Self.budget) { return found }
        guard gen.map(isCurrent) ?? true else { return nil }
        let elsewhere = CallWindows.otherSpaces(pid: pid).filter { w in !here.contains { CFEqual($0, w) } }
        return Self.search(elsewhere, deadline: ProcessInfo.processInfo.systemUptime + Self.budget)
    }

    /// Breadth-first over the windows, call-titled ones first.
    private static func search(_ windows: [AXUIElement], deadline: TimeInterval) -> (element: AXUIElement, state: CallMicButton.State)? {
        guard !windows.isEmpty else { return nil }
        var queue = CallWindows.callFirst(windows), next = 0
        defer { lastRead = "\(windows.count) windows, \(next) elements" }
        while next < queue.count, next < maxElements, ProcessInfo.processInfo.systemUptime < deadline {
            let e = queue[next]
            next += 1
            AXUIElementSetMessagingTimeout(e, 0.1)
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(e, attrs, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
                  let v = values as? [AnyObject], v.count == 7 else { continue }
            if let state = state(v) { return (e, state) }
            if let kids = v[6] as? [AXUIElement] { queue.append(contentsOf: kids) }
        }
        return nil
    }
}
