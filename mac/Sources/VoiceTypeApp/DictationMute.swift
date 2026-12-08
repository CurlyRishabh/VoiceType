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
    /// What VoiceType muted: per device, the mute elements it switched (speakerQueue only).
    private var speakers: [(device: AudioObjectID, uid: String?, elements: [UInt32])] = []
    /// The call VoiceType muted: its button, and the window it is in (callQueue only).
    private var call: (button: AXUIElement, window: AXUIElement?, app: String, callApp: CallApps.App?, pressedAt: TimeInterval)?
    /// The call VoiceType last unmuted: still in the call for a moment, though Slack reopens its mic
    /// only after a while (a dictation right after must mute it again). callQueue only.
    private var lastUnmuted: (app: CallApps.App, at: TimeInterval)?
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
        for device in Self.outputsInUse() {
            // Only channels that are on now: one you muted stays muted afterwards.
            let switched = Self.muteElements(device).filter { Self.isMuted(device, $0) == false && Self.setMute(device, $0, true) }
            if !switched.isEmpty { speakers.append((device, AudioDevices.uid(device), switched)) }
        }
        Self.leftovers = Self.leftovers.union(speakers.compactMap(\.uid))
        if speakers.isEmpty { Self.note("speakers: nothing to mute (already muted, or no mute control)") }
    }

    private func restoreSpeakers() {
        var restored = Set<String>()
        for s in speakers {
            // A headset that reconnected meanwhile has a new id: find it again by its UID.
            guard let device = AudioDevices.isAlive(s.device) ? s.device : s.uid.flatMap(Self.device(uid:)) else { continue }
            let ok = s.elements.allSatisfy { Self.isMuted(device, $0) != true || Self.setMute(device, $0, false) }
            if ok, let uid = s.uid { restored.insert(uid) }
        }
        // A device that is gone or didn't unmute stays listed: put right at the next launch.
        Self.leftovers.subtract(restored)
        speakers = []
    }

    /// Output devices muted by VoiceType and not yet unmuted, by UID (persisted).
    private static var leftovers: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: leftoverKey) ?? []) }
        set { newValue.isEmpty ? UserDefaults.standard.removeObject(forKey: leftoverKey) : UserDefaults.standard.set(newValue.sorted(), forKey: leftoverKey) }
    }

    /// At launch: unmutes devices a dictation muted when VoiceType didn't get to put them back. A
    /// device that isn't connected stays listed for the next launch.
    static func restoreLeftovers() {
        let uids = leftovers
        guard !uids.isEmpty else { return }
        var done = Set<String>()
        for uid in uids {
            guard let device = device(uid: uid) else { continue }
            if muteElements(device).allSatisfy({ isMuted(device, $0) != true || setMute(device, $0, false) }) { done.insert(uid) }
        }
        leftovers = uids.subtracting(done)
        note("speakers left muted by the last run unmuted (\(done.count) of \(uids.count))")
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
        AudioDevices.list(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, AudioObjectID(0))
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

    private static func isMuted(_ device: AudioObjectID, _ element: UInt32) -> Bool? {
        var addr = muteAddress(element)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr ? value != 0 : nil
    }

    private static func setMute(_ device: AudioObjectID, _ element: UInt32, _ on: Bool) -> Bool {
        var addr = muteAddress(element)
        var value: UInt32 = on ? 1 : 0
        return AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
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
        var inCall = Set((CallDetector.testCall() ?? CallDetector.appsUsingMic()).filter { !$0.isBrowser }.map(\.name))
        if let last = lastUnmuted, ProcessInfo.processInfo.systemUptime - last.at < 5 { inCall.insert(last.app.name) }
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
                // A busy Electron app may answer the press late: a longer wait than for reading, and
                // when it still reports a failure, the button itself says whether the press landed.
                AXUIElementSetMessagingTimeout(button.element, 1.0)
                let pressed = AXUIElementPerformAction(button.element, kAXPressAction as CFString) == .success
                    || Self.wait(for: .muted, on: button.element, upTo: 0.5)
                guard pressed else {
                    known[pid] = nil // look for the button afresh next time
                    Self.note("\(name) mic button didn't press")
                    return
                }
                call = (button.element, Self.window(of: button.element), name, CallApps.app(bundleID: app.bundleIdentifier ?? ""),
                        ProcessInfo.processInfo.systemUptime)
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
    /// waits briefly and looks for the button again, in the same window only (another call joined
    /// muted meanwhile is never unmuted), before deciding you unmuted yourself or the call ended.
    /// It then waits for the button to show the mic on, so a dictation right after sees the truth.
    private func restoreCall() {
        guard let call else { return }
        self.call = nil
        defer { Self.heldCall.withLock { $0 = nil } }
        var button = call.button
        let until = max(call.pressedAt + 0.6, ProcessInfo.processInfo.systemUptime + 0.2)
        while true {
            var state = Self.state(button)
            // A closed window answers nothing, so the search finds nothing.
            if state == nil, let window = call.window, let found = Self.search([window], deadline: ProcessInfo.processInfo.systemUptime + 0.2) {
                button = found.element
                state = found.state
            }
            if state == .muted {
                AXUIElementSetMessagingTimeout(button, 1.0)
                let pressed = AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
                let confirmed = Self.wait(for: .live, on: button, upTo: 0.6)
                guard pressed || confirmed else {
                    Self.note("couldn't unmute the mic in \(call.app)")
                    return
                }
                if let app = call.callApp { lastUnmuted = (app, ProcessInfo.processInfo.systemUptime) }
                Self.note("unmuted the mic in \(call.app)\(confirmed ? "" : " (not shown yet)")")
                return
            }
            guard ProcessInfo.processInfo.systemUptime < until else { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        Self.note("\(call.app) not unmuted (you unmuted yourself, or the call ended)")
    }

    /// Polls the button until it shows `state` (true) or the time is up (false).
    private static func wait(for target: CallMicButton.State, on button: AXUIElement, upTo seconds: TimeInterval) -> Bool {
        let until = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            if state(button) == target { return true }
            Thread.sleep(forTimeInterval: 0.03)
        } while ProcessInfo.processInfo.systemUptime < until
        return false
    }

    /// The window an element is in (nil when the app doesn't say).
    private static func window(of element: AXUIElement) -> AXUIElement? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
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
        let labels = (1...2).compactMap { v[$0] as? String }.filter { !$0.isEmpty }
        // A toggle labelled "Mute" that is switched on (aria-pressed) shows you muted.
        let toggled = role == kAXCheckBoxRole as String ? (v[4] as? NSNumber).map { $0.intValue != 0 } : nil
        return CallMicButton.state(labels, help: (v[3] as? String).flatMap { $0.isEmpty ? nil : $0 }, toggledOn: toggled)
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
