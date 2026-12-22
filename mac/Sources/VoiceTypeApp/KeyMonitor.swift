import AppKit
import Carbon.HIToolbox
import CoreGraphics
import VoiceTypeCore

extension TriggerKey {
    var title: String { self == .fn ? "fn (globe)" : short }

    static var current: TriggerKey { TriggerKey(rawValue: UserDefaults.standard.string(forKey: Key.trigger) ?? "") ?? .fn }
}

/// Watches the trigger key system-wide and reports raw presses; `TriggerGesture` decides what they mean.
///
/// fn and right ⌥ are modifiers, which normal shortcuts can't use, so they are read with a
/// LISTEN-ONLY event tap: it sees key events but cannot block or change them, and it is allowed in
/// the App Sandbox once the user grants Input Monitoring. Only the trigger key, esc and the fact
/// that "some other key was pressed" are used; key contents are never recorded.
/// ⌥ Space keeps using Carbon's RegisterEventHotKey, which needs no permission; so do the
/// separate hands-free shortcut (⇧⌥ Space) and the meeting shortcut (⌃⌥ R).
/// While the saved key has neither (no Input Monitoring yet), only the first-run card hears it,
/// from its own window's events (`cardEvent`).
///
/// The tap runs on its own thread and stamps each press when it happens. On the main thread a slow
/// moment (starting the microphone) could delay or drop the release of a quick tap, which turned a
/// double-tap into a short hold.
final class KeyMonitor {
    /// Main thread. `time`: when the key moved (system uptime), not when this runs.
    var onTrigger: ((_ down: Bool, _ time: TimeInterval) -> Void)?
    var onOtherKey: (() -> Void)?
    var onEscape: (() -> Void)?
    var onHandsFreeKey: (() -> Void)?
    /// ⌃⌥ R: start or stop a meeting recording.
    var onMeetingKey: (() -> Void)?

    /// The saved key, while other apps hear it too. nil: only the card does.
    private(set) var activeKey: TriggerKey?
    private var selectedKey: TriggerKey = .fn
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var triggerDown = false // main thread only
    private let hotKey = HotKey(id: 1)
    private let handsFreeHotKey = HotKey(id: 2)
    private let meetingHotKey = HotKey(id: 3)
    private var lastHandsFreePress: TimeInterval = 0
    private var lastMeetingPress: TimeInterval = 0
    var pausedUntil: Date?

    var isPaused: Bool { (pausedUntil ?? .distantPast) > Date() }
    var tapRunning: Bool {
        guard let tap, CFMachPortIsValid(tap) else { return false }
        return CGEvent.tapIsEnabled(tap: tap)
    }

    static var hasInputMonitoring: Bool { CGPreflightListenEventAccess() }
    @discardableResult static func requestInputMonitoring() -> Bool { CGRequestListenEventAccess() }

    init() {
        hotKey.onPress = { [weak self] in self?.report(true, from: .optionSpace) }
        hotKey.onRelease = { [weak self] in self?.report(false, from: .optionSpace) }
        handsFreeHotKey.onPress = { [weak self] in
            guard let self, !self.isPaused else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - self.lastHandsFreePress > 0.25 else { return } // ignore key repeat
            self.lastHandsFreePress = now
            self.onHandsFreeKey?()
        }
        // Works while "Pause" is on: that pauses the dictation key, not meetings.
        meetingHotKey.onPress = { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - self.lastMeetingPress > 0.5 else { return } // key repeat, or a double press
            self.lastMeetingPress = now
            self.onMeetingKey?()
        }
    }

    /// ⌃⌥ R starts and stops a meeting recording (Settings → Meetings). Chosen to clash with neither
    /// VoiceType's dictation keys nor other dictation apps' usual meeting shortcuts.
    static var meetingShortcutOn: Bool { UserDefaults.standard.bool(forKey: Key.meetingShortcut) }
    static let meetingShortcutTitle = "⌃⌥R"

    /// ⇧⌥ Space starts and stops hands-free dictation (Settings → Dictation).
    static var handsFreeShortcutOn: Bool { UserDefaults.standard.bool(forKey: Key.handsFreeShortcut) }

    /// Don't ask for Input Monitoring on launch: until it is on, the card hears fn and Right ⌥.
    func start(_ key: TriggerKey) {
        selectedKey = key
        if Self.hasInputMonitoring {
            if let tap, CFMachPortIsValid(tap) {
                if !tapRunning { CGEvent.tapEnable(tap: tap, enable: true) }
            } else {
                installTap()
            }
        } else if let tap {
            CFMachPortInvalidate(tap)
            self.tap = nil
            source = nil
        }
        let previous = activeKey
        activeKey = key.active(tapRunning: tapRunning) {
            hotKey.register(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey))
        }
        if activeKey != .optionSpace { hotKey.unregister() }
        if previous != activeKey { triggerDown = false }
        if Self.handsFreeShortcutOn {
            handsFreeHotKey.register(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey | shiftKey))
        } else {
            handsFreeHotKey.unregister()
        }
        if Self.meetingShortcutOn {
            meetingHotKey.register(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(controlKey | optionKey))
        } else {
            meetingHotKey.unregister()
        }
    }

    private func installTap() {
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            let me = Unmanaged<KeyMonitor>.fromOpaque(refcon!).takeUnretainedValue()
            me.handle(type, event)
            return Unmanaged.passUnretained(event)
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                        eventsOfInterest: CGEventMask(mask), callback: callback,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        tap = t
        CGEvent.tapEnable(tap: t, enable: true)
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        source = src
        // Its own thread, so nothing the app does on the main thread can delay or drop a key event.
        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
            CFRunLoopRun()
        }
        thread.name = "VoiceType key listener"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// `time`: when the key moved. The tap's thread is never busy, so for it that is now.
    private func handle(_ type: CGEventType, _ event: CGEvent, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            DispatchQueue.main.async { self.start(self.selectedKey) }
            return
        }
        let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        switch type {
        case .flagsChanged:
            switch code {
            case kVK_Function:
                report(event.flags.contains(.maskSecondaryFn), from: .fn, at: time)
            case kVK_RightOption:
                report(TriggerKey.rightOptionDown(flags: event.flags.rawValue), from: .rightOption, at: time)
            default:
                break
            }
        case .keyDown:
            if code == kVK_Escape {
                DispatchQueue.main.async { self.onEscape?() }
            } else {
                DispatchQueue.main.async {
                    if self.selectedKey != .optionSpace || code != kVK_Space { self.onOtherKey?() }
                }
            }
        default:
            break
        }
    }

    /// A key event of the first-run card's window: reading those needs no Input Monitoring. Used
    /// only while other apps don't hear the saved key, so one press starts one dictation.
    /// Returns nil for ⌥ Space, which must not also be typed.
    func cardEvent(_ event: NSEvent) -> NSEvent? {
        guard activeKey == nil else {
            // ⌥ Space reaches other apps without Input Monitoring, but esc comes only from here.
            if !tapRunning, event.type == .keyDown, Int(event.keyCode) == kVK_Escape { onEscape?() }
            return event
        }
        if selectedKey == .optionSpace, event.type != .flagsChanged, Int(event.keyCode) == kVK_Space {
            let down = event.type == .keyDown
            // A held Space repeats. With ⌥ let go a moment before Space, a repeat is still this
            // press, not "another key" that would throw the dictation away.
            if !down || triggerDown || event.modifierFlags.intersection([.option, .command, .control, .shift]) == .option {
                report(down, from: .optionSpace, at: event.timestamp)
                if down { return nil }
            }
        }
        if let cg = event.cgEvent { handle(cg.type, cg, at: event.timestamp) }
        return event
    }

    /// A press that only the card heard is still down.
    var cardHoldsPress: Bool { activeKey == nil && triggerDown }

    /// The card is no longer the key window: a release would not arrive here, so the press ends now.
    func cardResignedKey() {
        if activeKey == nil { report(false, from: selectedKey) }
    }

    /// Called on the tap thread (fn, right ⌥) or the main thread (⌥ Space, the card).
    private func report(_ down: Bool, from key: TriggerKey, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        DispatchQueue.main.async {
            // With no active key, only the card reports (the tap is off or hears another key).
            guard key == self.activeKey ?? self.selectedKey, down != self.triggerDown else { return }
            self.triggerDown = down
            if self.isPaused { return }
            self.onTrigger?(down, time)
        }
    }
}

/// Carbon global hot key (works in the sandbox, no permission). Reports press and release.
/// Several can be registered: each reacts only to its own `id`.
final class HotKey {
    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?
    private let id: UInt32
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?

    init(id: UInt32) {
        self.id = id
        var types = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, user in
            let me = Unmanaged<HotKey>.fromOpaque(user!).takeUnretainedValue()
            var hit = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hit)
            guard hit.id == me.id else { return OSStatus(eventNotHandledErr) } // another HotKey's
            if GetEventKind(event) == UInt32(kEventHotKeyPressed) { me.onPress?() } else { me.onRelease?() }
            return noErr
        }, 2, &types, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    // Each HotKey instance has a fixed combination. Do not lose a release on a retry.
    @discardableResult func register(keyCode: UInt32, modifiers: UInt32) -> Bool {
        if ref != nil { return true }
        guard handler != nil else { return false }
        let id = EventHotKeyID(signature: OSType(0x5654_5950), id: self.id) // "VTYP"
        var registered: EventHotKeyRef?
        guard RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &registered) == noErr,
              let registered else { return false }
        ref = registered
        return true
    }

    func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
    }
}

/// macOS's "Press 🌐 key to" setting. Must be "Do Nothing", or every fn press also opens emoji etc.
enum FnKeySetting {
    /// nil when it was never changed (fn then opens emoji or switches the language), or can't be read.
    static var isDoNothing: Bool? {
        guard let v = CFPreferencesCopyAppValue("AppleFnUsageType" as CFString, "com.apple.HIToolbox" as CFString) as? Int else { return nil }
        return v == 0
    }

    static func openKeyboardSettings() {
        for u in ["x-apple.systempreferences:com.apple.Keyboard-Settings.extension", "x-apple.systempreferences:com.apple.preference.keyboard"] {
            if let url = URL(string: u), NSWorkspace.shared.open(url) { return }
        }
    }
}
