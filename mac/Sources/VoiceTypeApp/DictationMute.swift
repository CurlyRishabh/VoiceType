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
    private var call: (button: AXUIElement, window: AXUIElement?, title: String, app: String, pid: pid_t, callApp: CallApps.App?, pressedAt: TimeInterval)?
    /// The call VoiceType last unmuted: still in the call for a moment, though Slack reopens its mic
    /// only after a while (a dictation right after must mute it again). callQueue only.
    private var lastUnmuted: (app: CallApps.App, at: TimeInterval)?
    /// The call VoiceType muted, while it is muted. Slack closes the mic when you mute: without this,
    /// a long dictation would look like the end of the call (and stop a meeting recording of it).
    static let heldCall = Mutex<CallApps.App?>(nil)
    /// The mic button found last time, per app: the next dictation in the same call skips the search.
    private var known: [pid_t: AXUIElement] = [:] // callQueue only
    /// The search for each call app's windows on other Spaces, for the current dictation (callQueue only).
    private var elsewhere: [pid_t: CallWindows.Search] = [:]

    /// A one-line notice for the user (main thread): the call mic was not muted, or may still be.
    var onProblem: ((String) -> Void)?
    private func problem(_ text: String) {
        Self.note(text)
        DispatchQueue.main.async { self.onProblem?(text) }
    }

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

    /// Output devices muted by VoiceType and not yet unmuted, by UID (persisted with the time). After a
    /// day an entry is dropped: a headset you mute yourself weeks later is not unmuted at launch.
    private static var leftovers: Set<String> {
        get {
            let all = UserDefaults.standard.dictionary(forKey: leftoverKey) as? [String: Double] ?? [:]
            let now = Date().timeIntervalSince1970
            return Set(all.filter { now - $0.value < 24 * 3600 }.keys)
        }
        set {
            let old = UserDefaults.standard.dictionary(forKey: leftoverKey) as? [String: Double] ?? [:]
            let now = Date().timeIntervalSince1970
            let kept = Dictionary(uniqueKeysWithValues: newValue.map { uid in (uid, old[uid].flatMap { now - $0 < 24 * 3600 ? $0 : nil } ?? now) })
            kept.isEmpty ? UserDefaults.standard.removeObject(forKey: leftoverKey) : UserDefaults.standard.set(kept, forKey: leftoverKey)
        }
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
            problem("Call mic not muted: allow Accessibility for VoiceType")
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
        var unsure: (button: Button, app: NSRunningApplication)?
        elsewhere = [:]
        // An Electron app (Slack) builds its accessibility tree only once asked: try again briefly.
        for attempt in 0..<3 {
            guard isCurrent(gen) else { return }
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.15) }
            alreadyMuted = []
            unsure = nil
            for app in apps {
                let pid = app.processIdentifier
                guard let found = micButton(pid: pid, in: CallApps.app(bundleID: app.bundleIdentifier ?? ""), gen: gen) else { continue }
                guard isCurrent(gen) else { return }
                guard found.sure else {
                    if unsure == nil { unsure = (found.0, app) }
                    continue
                }
                known[pid] = found.0.element
                if found.0.state == .muted {
                    alreadyMuted.append(app.localizedName ?? "call app")
                    continue
                }
                if press(found.0.element, in: app) { Self.note("muted the mic in \(app.localizedName ?? "call app")") }
                return
            }
            if !alreadyMuted.isEmpty, unsure == nil { break }
        }
        guard isCurrent(gen) else { return }
        if let unsure {
            // Every look found only this one, in a window that shows no sign of a call: most likely the
            // call's, but it can be a video's. Pressed, never taken as certain, and looked for again next time.
            let name = unsure.app.localizedName ?? "call app"
            if unsure.button.state == .muted || press(unsure.button.element, in: unsure.app) {
                problem("Check that \(name) shows you muted")
            }
        } else if !alreadyMuted.isEmpty {
            Self.note("already muted in \(alreadyMuted.joined(separator: ", "))")
        } else {
            let names = inCall.sorted().joined(separator: ", ")
            Self.note("no single mic button in \(names) (last read: \(Self.lastRead.windows) windows, \(Self.lastRead.elements) elements)")
            let frozen = apps.contains { CallApps.app(bundleID: $0.bundleIdentifier ?? "")?.freezesOutOfView == true }
            problem(frozen ? "Call mic not muted: the mute button of \(names) is out of view" : "Call mic not muted: no mute button found in \(names)")
        }
    }

    /// Presses the app's mic button and keeps the call to unmute it afterwards; false (and a notice)
    /// when it doesn't then show you muted. callQueue only.
    private func press(_ button: AXUIElement, in app: NSRunningApplication) -> Bool {
        let name = app.localizedName ?? "call app"
        // A busy Electron app may answer the press late: a longer wait than for reading. The
        // button must then show you muted: one whose label never changes can't be read, so
        // the press is undone (it may have unmuted you) and you are told to look.
        AXUIElementSetMessagingTimeout(button, 1.0)
        let pressed = AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
        let callApp = CallApps.app(bundleID: app.bundleIdentifier ?? "")
        // Covered in this very moment: pressed while in view, so it did mute, but can't show it any more.
        func coveredSince() -> Bool { pressed && callApp?.freezesOutOfView == true && !Self.isInView(button, pid: app.processIdentifier) }
        guard Self.wait(for: .muted, on: button, upTo: 0.6) || coveredSince() else {
            if pressed { AXUIElementPerformAction(button, kAXPressAction as CFString) }
            known[app.processIdentifier] = nil // look for the button afresh next time
            problem(pressed ? "Check your mic in \(name): its mute button didn't respond" : "Call mic not muted: \(name)'s mute button didn't respond")
            return false
        }
        let window = Self.window(of: button)
        call = (button, window, window.map(CallWindows.title) ?? "", name, app.processIdentifier, callApp, ProcessInfo.processInfo.systemUptime)
        Self.heldCall.withLock { $0 = callApp }
        return true
    }

    /// Unmutes the call if it still shows the mute VoiceType pressed. Right after the press the app
    /// may not have flipped the button yet, and Electron apps may swap the button for a new one: it
    /// waits briefly and looks for the button again, in the same window only (another call joined
    /// muted meanwhile is never unmuted), before deciding you unmuted yourself or the call ended.
    /// Out of view or closed, a button proves nothing: the call's button in view is asked instead (Slack
    /// has one call at a time, Teams' windows name theirs), with a second to show the mute, as its window
    /// may have come into view just now.
    /// It then waits for the button to show the mic on, so a dictation right after sees the truth.
    private func restoreCall() {
        guard let call else { return }
        self.call = nil
        defer { Self.heldCall.withLock { $0 = nil } }
        var button = call.button
        let freezes = call.callApp?.freezesOutOfView == true // its button may still be on its way into view
        var until = max(call.pressedAt + 0.6, ProcessInfo.processInfo.systemUptime + (freezes ? 1 : 0.2))
        var swapped = false
        while true {
            var state = Self.state(button)
            let inView = Self.isInView(button, pid: call.pid)
            if !inView, let seen = buttonInView(pid: call.pid, in: call.callApp, muted: call.title) {
                (button, state) = seen
                known[call.pid] = button
                if !swapped { until = ProcessInfo.processInfo.systemUptime + 1 }
                swapped = true
            }
            // A closed window answers nothing, so the search finds nothing.
            if state == nil, let window = call.window, let found = Self.search([window], named: freezes, deadline: ProcessInfo.processInfo.systemUptime + 0.2).only {
                button = found.element
                state = found.state
            }
            if state == .muted {
                AXUIElementSetMessagingTimeout(button, 1.0)
                let pressed = AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
                let confirmed = Self.wait(for: .live, on: button, upTo: 1.0)
                if pressed || confirmed, let app = call.callApp { lastUnmuted = (app, ProcessInfo.processInfo.systemUptime) }
                // Never taken as done unseen: a call that stays muted without a word is the worst outcome.
                if confirmed { Self.note("unmuted the mic in \(call.app)") } else { problem("You may still be muted in \(call.app)") }
                return
            }
            guard ProcessInfo.processInfo.systemUptime < until else {
                // Shows the mic on: you unmuted yourself. Gone (window closed: the call ended, or a button that
                // can't be found again), just come into view, or frozen: say so, you may still be muted.
                let certain = !swapped && (inView || !freezes)
                if state == .live, certain { Self.note("\(call.app) not unmuted (you unmuted yourself)") } else { problem("You may still be muted in \(call.app)") }
                return
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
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
    /// What the last look for a button read, for the log when none is found (callQueue only).
    private static var lastRead = (windows: 0, elements: 0)

    /// A button's own names, in `attrs` order; nil when it isn't a button you can press.
    private static func labels(_ v: [AnyObject]) -> [String]? {
        let role = v[0] as? String ?? ""
        guard role == kAXButtonRole as String || role == kAXCheckBoxRole as String, (v[5] as? Bool) != false else { return nil }
        return (1...2).compactMap { v[$0] as? String }.filter { !$0.isEmpty }
    }

    /// The mic button's state from role, labels, toggle value and enabled (in `attrs` order).
    private static func state(_ v: [AnyObject]) -> CallMicButton.State? {
        guard let labels = labels(v) else { return nil }
        // A toggle labelled "Mute" that is switched on (aria-pressed) shows you muted.
        let toggled = v[0] as? String == kAXCheckBoxRole as String ? (v[4] as? NSNumber).map { $0.intValue != 0 } : nil
        // The tooltip only for a button with no name of its own ("Priya Shah" with tooltip "Mute" is a row).
        let help = labels.isEmpty ? (v[3] as? String).flatMap { $0.isEmpty ? nil : $0 } : nil
        return CallMicButton.state(labels, help: help, toggledOn: toggled)
    }

    private static func state(_ button: AXUIElement) -> CallMicButton.State? {
        AXUIElementSetMessagingTimeout(button, 0.2)
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(button, stateAttrs, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
              let v = values as? [AnyObject], v.count == 6 else { return nil }
        return state(v)
    }

    private typealias Button = (element: AXUIElement, state: CallMicButton.State)

    /// What a look through some windows found.
    private struct Look {
        /// The one mic button of the call's window.
        var call: Button?
        /// Lone "Mute" buttons in windows with no sign of a call: a call this can't tell, or a video.
        var others: [Button] = []
        /// A window has several and none names the mic: which one is yours can't be told.
        var unclear = false

        var only: Button? { call ?? (others.count == 1 && !unclear ? others[0] : nil) }
    }

    private static func isInView(_ button: AXUIElement, pid: pid_t) -> Bool {
        window(of: button).map { !CallWindows.inView([$0], pid: pid).isEmpty } ?? false
    }

    /// The call's mic button in a window you can see at least a part of, so what it shows is true: the last
    /// one found, or another. Slack swaps its huddle window for a small floating panel as you go to
    /// another app, Teams its big window for a compact view. Only windows titled like a call are read, or
    /// like the one VoiceType muted (`title`): Slack's titles say nothing, but it has one call at a time.
    private func buttonInView(pid: pid_t, in callApp: CallApps.App?, muted title: String? = nil) -> Button? {
        if title == nil, let b = known[pid], let state = Self.state(b), Self.isInView(b, pid: pid) { return (b, state) }
        let freezes = callApp?.freezesOutOfView == true
        func look(_ windows: [AXUIElement]) -> Button? {
            let seen = CallWindows.inView(windows, pid: pid).filter { w in
                freezes || title.map { CallApps.sameCall($0, CallWindows.title(w)) } ?? CallWindows.isCallTitle(CallWindows.title(w))
            }
            return Self.search(seen, named: freezes, deadline: ProcessInfo.processInfo.systemUptime + Self.budget).call
        }
        if let button = look(CallWindows.listed(Self.element(pid))) { return button }
        // In case a panel floating over a full-screen app is not listed.
        return freezes ? look(elsewhere[pid, default: .init()].windows(pid: pid)) : nil
    }

    private static func element(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        // Left on: the meeting's speaker reading switches it on too, and switching it off makes Slack
        // drop its tree while a later dictation needs it again.
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return app
    }

    /// The app's own mic button: one you can see, else the last one found, else in its windows on this
    /// Space and its main window, then in all others (a call in its own window and Space while you dictate
    /// in a full-screen app). An app that freezes out of view is only asked in the windows you can see.
    /// `sure`: it is in the call's window.
    private func micButton(pid: pid_t, in callApp: CallApps.App?, gen: Int) -> (Button, sure: Bool)? {
        Self.lastRead = (0, 0)
        if let button = buttonInView(pid: pid, in: callApp) { return (button, true) }
        if callApp?.freezesOutOfView == true { return nil }
        if let b = known[pid], let state = Self.state(b) { return ((b, state), true) }
        let here = CallWindows.listed(Self.element(pid))
        var look = Self.search(here, deadline: ProcessInfo.processInfo.systemUptime + Self.budget)
        if let call = look.call { return (call, true) }
        guard isCurrent(gen) else { return nil }
        let windows = elsewhere[pid, default: .init()].windows(pid: pid).filter { w in !here.contains { CFEqual($0, w) } }
        let far = Self.search(windows, deadline: ProcessInfo.processInfo.systemUptime + Self.budget)
        if let call = far.call { return (call, true) }
        look.others += far.others
        look.unclear = look.unclear || far.unclear
        return look.only.map { ($0, false) }
    }

    /// Reads each window breadth-first in full (within the time), those titled like a call first, and
    /// stops at the call's: one that is titled so or has a "Leave" button, with one mic button; or
    /// any with one button that names the mic. A window read only in part proves nothing but that.
    /// `named`: only a button that names the mic, or a switch that says just "Microphone" (Slack's huddle
    /// and its floating panel: its main window has a "Leave huddle" too, and maybe a clip's "Mute").
    private static func search(_ windows: [AXUIElement], named onlyNamed: Bool = false, deadline: TimeInterval) -> Look {
        var look = Look()
        var read = 0
        defer { lastRead = (lastRead.windows + windows.count, lastRead.elements + read) }
        for window in CallWindows.callFirst(windows) {
            var queue = [window], next = 0
            var found: [Button] = [], named: [Button] = []
            var inCall = CallWindows.isCallTitle(CallWindows.title(window))
            while next < queue.count, read < maxElements, ProcessInfo.processInfo.systemUptime < deadline {
                let e = queue[next]
                next += 1
                read += 1
                AXUIElementSetMessagingTimeout(e, 0.1)
                var values: CFArray?
                guard AXUIElementCopyMultipleAttributeValues(e, attrs, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
                      let v = values as? [AnyObject], v.count == 7 else { continue }
                let names = labels(v) ?? []
                let isSwitch = CallMicButton.isSwitch(names)
                if let state = state(v), onlyNamed || !isSwitch {
                    found.append((e, state))
                    if isSwitch || names.contains(where: CallMicButton.namesMic) { named.append((e, state)) }
                    continue
                }
                if names.contains(where: CallMicButton.leavesCall) { inCall = true }
                if let kids = v[6] as? [AXUIElement] { queue.append(contentsOf: kids) }
            }
            if named.count == 1 {
                look.call = named[0]
            } else if onlyNamed {
                continue
            } else if found.count == 1, inCall, next == queue.count {
                look.call = found[0]
            } else if found.count == 1 {
                look.others.append(found[0])
            } else if found.count > 1 {
                note("\(found.count) mute buttons in one window: none pressed")
                look.unclear = true
            }
            if look.call != nil || ProcessInfo.processInfo.systemUptime >= deadline { break }
        }
        return look
    }
}
