import Testing
@testable import VoiceTypeCore

struct CallMicButtonTests {
    @Test func readsMicButtons() {
        #expect(CallMicButton.state(["Mute mic (⌘+Shift+M)"]) == .live)
        #expect(CallMicButton.state(["Unmute mic (⌘+Shift+M)"]) == .muted)
        #expect(CallMicButton.state(["Mute"]) == .live)
        #expect(CallMicButton.state(["Unmute, ⌘⇧Space"]) == .muted)
        #expect(CallMicButton.state(["mute my audio"]) == .live)
        #expect(CallMicButton.state(["Unmute my audio"]) == .muted)
        #expect(CallMicButton.state(["Turn off microphone (⌘ + d)"]) == .live)
        #expect(CallMicButton.state(["Turn on microphone"]) == .muted)
        #expect(CallMicButton.state(["", "Mic", "Mute mic"]) == .live)
        #expect(CallMicButton.state(["Mute - Cmd+Shift+A"]) == .live)
        #expect(CallMicButton.state(["Unmute – Ctrl+Shift+Space"]) == .muted)
        #expect(CallMicButton.state(["Mute (Ctrl+Shift+M)"]) == .live)
        #expect(CallMicButton.state(["Mute, F5"]) == .live)
        // A toggle that stays "Mute" and is switched on: you are muted.
        #expect(CallMicButton.state(["Mute"], toggledOn: true) == .muted)
        #expect(CallMicButton.state(["Mute"], toggledOn: false) == .live)
        // One label names something else: never the mic button, whatever the other labels say.
        #expect(CallMicButton.state(["Mute Priya", "Mute"]) == nil)
        #expect(CallMicButton.state(["Mute", "Mute notifications"]) == nil)
        #expect(CallMicButton.state(["Mute mic (⌘+Shift+M)", "Mute"]) == .live)
        // A tooltip sentence neither blocks nor needs to match.
        #expect(CallMicButton.state(["Mute"], help: "Mute your microphone so others can't hear you") == .live)
        #expect(CallMicButton.state(["Mic"], help: "Unmute (⌘⇧Space)") == .muted)
        // A status next to the action: never pressed.
        #expect(CallMicButton.state(["Microphone muted", "Mute"]) == nil)
    }

    /// What tells the call's own button from a video's "Mute".
    @Test func knowsTheCallsWindow() {
        for label in ["Mute mic (⌘+Shift+M)", "Unmute my audio", "Turn off microphone (⌘ + d)", "Mute yourself"] {
            #expect(CallMicButton.namesMic(label), "\(label)")
        }
        for label in ["Mute", "Unmute", "Mute, ⌘⇧Space", "Mute Priya", "Microphone settings", "Muted"] {
            #expect(!CallMicButton.namesMic(label), "\(label)")
        }
        for label in ["Leave", "Leave huddle", "Leave Huddle, ⌘⇧H", "Leave (⌘+Shift+H)", "End call", "End", "Hang up", "Disconnect"] {
            #expect(CallMicButton.leavesCall(label), "\(label)")
        }
        for label in ["Leave channel", "Leave workspace", "Leave #general", "End date", "Calendar", "Ended", ""] {
            #expect(!CallMicButton.leavesCall(label), "\(label)")
        }
    }

    @Test func leavesOtherButtonsAlone() {
        for label in ["Mute all", "Mute notifications", "Mute Priya", "Mute channel", "Muted", "Mutes the mic",
                      "Turn off", "Turn off camera", "Turn on captions", "Mic", "Microphone settings", "Unmute video", "",
                      "Mute (all)", "Mute, Priya", "Mute, #general", "Mute (notifications)", "Mute – speaker", "Mute (muted)",
                      "Mute, currently muted",
                      // A name or channel after the delimiter is not a shortcut hint, even when a hint word is inside it.
                      "Mute (Walter)", "Mute, #space-team", "Mute (Salt Lake office)", "Mute – shift lead", "Mute (options)",
                      "Mute (1)", "Mute, A",
                      "Mute, #f1", "Mute, #opt", "Mute (Option 1)", "Mute (Shift)", "Mute (Shift A)", "Mute (Alt 2)", "Mute (⌘)",
                      "Mute audio", "Turn off audio"] {
            #expect(CallMicButton.state([label]) == nil, "\(label)")
        }
    }
}
