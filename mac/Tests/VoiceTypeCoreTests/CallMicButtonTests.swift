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
    }

    @Test func leavesOtherButtonsAlone() {
        for label in ["Mute all", "Mute notifications", "Mute Priya", "Mute channel", "Muted", "Mutes the mic",
                      "Turn off", "Turn off camera", "Turn on captions", "Mic", "Microphone settings", "Unmute video", ""] {
            #expect(CallMicButton.state([label]) == nil, "\(label)")
        }
    }
}
