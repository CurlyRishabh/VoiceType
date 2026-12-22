import Foundation

/// The first-run card: one small window that shows one state at a time. Every decision is here,
/// so each state is tested without a screen.
public struct FirstRun: Equatable, Sendable {
    public enum Microphone: Sendable { case notAsked, allowed, denied, restricted }

    public enum Card: Equatable, Sendable {
        /// Run from the disk image or App Translocation: macOS forgets what it allows a copy there.
        case moveToApplications
        case addModel
        case microphoneDenied
        /// Blocked by the organisation's profile: the user cannot change it.
        case microphoneRestricted
        case dictate
    }

    public var temporaryLocation: Bool
    public var modelReady: Bool
    public var microphone: Microphone
    public var complete: Bool

    public init(temporaryLocation: Bool, modelReady: Bool, microphone: Microphone, complete: Bool) {
        self.temporaryLocation = temporaryLocation
        self.modelReady = modelReady
        self.microphone = microphone
        self.complete = complete
    }

    public var card: Card {
        if temporaryLocation { return .moveToApplications }
        if !modelReady { return .addModel }
        switch microphone {
        case .denied: return .microphoneDenied
        case .restricted: return .microphoneRestricted
        case .notAsked, .allowed: return .dictate
        }
    }

    /// The only thing the card asks for by itself.
    public var asksMicrophone: Bool { card == .dictate && microphone == .notAsked }

    /// The line under the title. While macOS asks for the microphone, it says why nothing else works yet.
    public func detail(heard: Bool, handsFree: Bool) -> String? {
        asksMicrophone ? "Allow the microphone to start. Your voice stays on this Mac." : card.detail(heard: heard, handsFree: handsFree)
    }

    /// Only until first run is complete. A model or microphone that goes missing later shows in the
    /// menu bar and in the notice when dictating: a card at every launch was a loop on a Mac whose
    /// organisation blocks the microphone.
    public var opensAtLaunch: Bool { !complete }

    /// Without a Developer ID, macOS can take an updated VoiceType for another app and forget what it
    /// allowed: the key goes quiet with nothing on screen. The card then opens at the first launch of
    /// the new build only. A permission that goes off without an update was switched off on purpose.
    public static func opensAfterUpdate(complete: Bool, permissionLost: Bool, build: String, lastBuild: String?) -> Bool {
        complete && permissionLost && build != lastBuild
    }

    /// The first words complete first run by themselves.
    public static func completes(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// So does closing a card that has nothing left to ask: it can dictate, or the microphone is
    /// refused, which only System Settings or the organisation can change. That card must not come
    /// back at every launch. A card that still waits for the app to be moved or for a model does.
    public var completesOnClose: Bool {
        switch card {
        case .moveToApplications, .addModel: return false
        case .microphoneDenied, .microphoneRestricted: return true
        case .dictate: return microphone == .allowed
        }
    }

    /// What stops dictation, for the menu bar and the main window. nil: nothing does.
    public var blocker: String? {
        switch card {
        case .moveToApplications: return "VoiceType is running from the disk image"
        case .addModel: return "Add a speech model for this language"
        case .microphoneDenied: return "Microphone access is off"
        case .microphoneRestricted: return "Your organisation controls microphone access"
        case .dictate: return microphone == .notAsked ? "Allow microphone access" : nil
        }
    }

    /// The row for the dictation key under "It works" (and in Settings). Never needed to dictate.
    public enum KeyRow: Equatable, Sendable {
        case hidden
        /// Input Monitoring, so fn or Right ⌥ works in every app.
        case allow
        /// fn works everywhere, but macOS also acts on every press until "Press fn key to" is Do Nothing.
        case keyboardSetting
    }

    /// `fnDoesNothing`: nil when the sandbox does not let the app read the setting.
    public static func keyRow(_ key: TriggerKey, inputMonitoring: Bool, fnDoesNothing: Bool?) -> KeyRow {
        if key == .optionSpace { return .hidden }
        if !inputMonitoring { return .allow }
        return key == .fn && fnDoesNothing != true ? .keyboardSetting : .hidden
    }
}

extension FirstRun.Card {
    public func title(key: TriggerKey, listening: Bool) -> String {
        switch self {
        case .moveToApplications: return "VoiceType is running from the disk image."
        case .addModel: return "Add the speech model"
        case .microphoneDenied: return "Microphone access is off."
        case .microphoneRestricted: return "Your organisation controls microphone access on this Mac."
        case .dictate: return listening ? "Listening…" : "Hold \(key.short) and speak"
        }
    }

    /// `heard`: the card has shown words. `handsFree`: recording started with the button, which a
    /// pause ends, so "release" would be wrong.
    public func detail(heard: Bool, handsFree: Bool) -> String? {
        switch self {
        case .moveToApplications: return "Drag it to Applications, then open it from there."
        case .addModel: return nil
        case .microphoneDenied: return "VoiceType cannot hear you until you allow it."
        case .microphoneRestricted: return "Ask IT to allow VoiceType."
        case .dictate:
            if handsFree { return "Pause to see your words. Your voice stays on this Mac." }
            return heard ? "It works. VoiceType is in your menu bar." : "Release to see your words. Your voice stays on this Mac."
        }
    }
}

public enum TriggerKey: String, CaseIterable, Sendable {
    case fn
    case rightOption = "right_option"
    case optionSpace = "option_space"

    /// For titles and short hints.
    public var short: String {
        switch self {
        case .fn: return "fn"
        case .rightOption: return "Right ⌥"
        case .optionSpace: return "⌥ Space"
        }
    }

    /// The saved key works in other apps only through its own route: Input Monitoring's listen-only
    /// tap for fn and Right ⌥, a Carbon hot key for ⌥ Space. Never another key in its place:
    /// registering ⌥ Space at every launch took it away from the apps that use it.
    /// A failed Carbon registration is not an active shortcut.
    public func active(tapRunning: Bool, registerOptionSpace: () -> Bool) -> TriggerKey? {
        if self == .optionSpace { return registerOptionSpace() ? self : nil }
        return tapRunning ? self : nil
    }

    /// Why the saved key does nothing in other apps; nil when it works there.
    public func problem(active: Bool, inputMonitoring: Bool) -> String? {
        if active { return nil }
        if self == .optionSpace { return "⌥ Space is taken by another app" }
        return inputMonitoring ? "\(short) works after you reopen VoiceType" : "\(short) is off in other apps"
    }

    /// Whether Right ⌥ is down, from an event's modifier bits. The Option bit alone also stays on while
    /// the LEFT ⌥ is held, which hid the release and left the microphone open. Events made by other
    /// software may carry no left or right bit: then the Option bit decides.
    public static func rightOptionDown(flags: UInt64) -> Bool {
        let option: UInt64 = 0x8_0000, left: UInt64 = 0x20, right: UInt64 = 0x40 // IOLLEvent.h: NX_DEVICE{L,R}ALTKEYMASK
        guard flags & option != 0 else { return false }
        return flags & right != 0 || flags & left == 0
    }

    /// The card hears fn and Right ⌥ with no permission. Only an ⌥ Space that another app holds
    /// never reaches it, so its title would promise a key that does nothing.
    public func cardProblem(active: Bool) -> String? {
        self == .optionSpace && !active ? "⌥ Space is taken by another app. Choose another key below." : nil
    }
}
