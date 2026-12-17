/// Optional permissions improve dictation, but a managed Mac may never allow either one.
public struct SetupStatus: Equatable, Sendable {
    public let modelReady: Bool
    public let microphone: Bool
    public let accessibility: Bool
    public let inputMonitoring: Bool

    public init(modelReady: Bool, microphone: Bool, accessibility: Bool, inputMonitoring: Bool) {
        self.modelReady = modelReady
        self.microphone = microphone
        self.accessibility = accessibility
        self.inputMonitoring = inputMonitoring
    }

    public var blocker: String? {
        if !modelReady { return "Add a speech model for this language" }
        if !microphone { return "Allow microphone access" }
        return nil
    }

    public func shouldOpen(completed: Bool) -> Bool { !completed || blocker != nil }
}

public enum TriggerKey: String, CaseIterable, Sendable {
    case fn
    case rightOption = "right_option"
    case optionSpace = "option_space"

    /// A failed Carbon registration is not an active shortcut, even if explicitly selected.
    public func active(tapRunning: Bool, registerOptionSpace: () -> Bool) -> TriggerKey? {
        if self != .optionSpace && tapRunning { return self }
        return registerOptionSpace() ? .optionSpace : nil
    }
}
