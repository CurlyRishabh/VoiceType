import Testing
import VoiceTypeCore

struct SetupStatusTests {
    @Test func onlyHardBlockersReopenCompletedSetup() {
        for accessibility in [false, true] {
            for monitoring in [false, true] {
                for model in [false, true] {
                    for mic in [false, true] {
                        let status = SetupStatus(modelReady: model, microphone: mic, accessibility: accessibility, inputMonitoring: monitoring)
                        #expect(status.shouldOpen(completed: false))
                        #expect(status.shouldOpen(completed: true) == (!model || !mic))
                        #expect((status.blocker == nil) == (model && mic))
                    }
                }
            }
        }
    }

    @Test func shortcutUsesActualRegistration() {
        for preferred in TriggerKey.allCases {
            #expect(preferred.active(tapRunning: false, registerOptionSpace: { true }) == .optionSpace)
            #expect(preferred.active(tapRunning: false, registerOptionSpace: { false }) == nil)
            #expect(preferred.active(tapRunning: true, registerOptionSpace: { true }) == preferred)
        }
        #expect(TriggerKey.optionSpace.active(tapRunning: true, registerOptionSpace: { false }) == nil)
        #expect(TriggerKey.fn.active(tapRunning: true, registerOptionSpace: { false }) == .fn)
    }

    @Test func temporaryInstallLocations() {
        #expect(ModelRoots.temporaryLocation("/Volumes/VoiceType/VoiceType.app"))
        #expect(ModelRoots.temporaryLocation("/private/var/folders/x/AppTranslocation/abc/d/VoiceType.app"))
        #expect(!ModelRoots.temporaryLocation("/Applications/VoiceType.app"))
        #expect(!ModelRoots.temporaryLocation("/Users/test/Applications/VoiceType.app"))
    }
}
