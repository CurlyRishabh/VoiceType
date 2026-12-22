import Testing
import VoiceTypeCore

struct FirstRunTests {
    private static let microphones: [FirstRun.Microphone] = [.notAsked, .allowed, .denied, .restricted]

    /// Every (location, model, microphone, complete) combination.
    private static var all: [FirstRun] {
        var out: [FirstRun] = []
        for temporary in [false, true] {
            for model in [false, true] {
                for mic in microphones {
                    for complete in [false, true] {
                        out.append(FirstRun(temporaryLocation: temporary, modelReady: model, microphone: mic, complete: complete))
                    }
                }
            }
        }
        return out
    }

    @Test func oneCardStatePerSituation() {
        func card(_ temporary: Bool, _ model: Bool, _ mic: FirstRun.Microphone) -> FirstRun.Card {
            FirstRun(temporaryLocation: temporary, modelReady: model, microphone: mic, complete: false).card
        }
        // The disk image comes first: nothing else is shown or asked for there.
        for model in [false, true] {
            for mic in Self.microphones { #expect(card(true, model, mic) == .moveToApplications) }
        }
        // Then the model: until it is there, the microphone does not matter.
        for mic in Self.microphones { #expect(card(false, false, mic) == .addModel) }
        #expect(card(false, true, .notAsked) == .dictate)
        #expect(card(false, true, .allowed) == .dictate)
        #expect(card(false, true, .denied) == .microphoneDenied)
        #expect(card(false, true, .restricted) == .microphoneRestricted)
        // A complete first run changes when the card opens, never what it shows.
        #expect(Self.all.count == 32)
        for s in Self.all {
            var other = s
            other.complete.toggle()
            #expect(other.card == s.card)
        }
    }

    @Test func onlyTheReadyCardAsksAndOnlyForTheMicrophone() {
        for s in Self.all {
            #expect(s.asksMicrophone == (!s.temporaryLocation && s.modelReady && s.microphone == .notAsked))
        }
    }

    @Test func cardOpensAtLaunchOnlyUntilFirstRunIsComplete() {
        for s in Self.all {
            // Also with the model or the microphone missing: that was the loop on managed Macs.
            #expect(s.opensAtLaunch == !s.complete)
        }
    }

    @Test func firstWordsOrClosingACardWithNothingLeftToAskCompleteFirstRun() {
        #expect(FirstRun.completes("Hello."))
        #expect(!FirstRun.completes(""))
        #expect(!FirstRun.completes(" \n"))
        for s in Self.all {
            // Not while the app must be moved, a model is missing, or macOS has not asked yet.
            // A refused microphone counts: that card would come back at every launch for ever.
            #expect(s.completesOnClose == (!s.temporaryLocation && s.modelReady && s.microphone != .notAsked))
        }
    }

    @Test func blockerOnlyWhenDictationCannotStart() {
        for s in Self.all {
            #expect((s.blocker == nil) == (s.card == .dictate && s.microphone == .allowed))
        }
    }

    @Test func titleNamesTheSavedKey() {
        let card = FirstRun.Card.dictate
        #expect(card.title(key: .fn, listening: false) == "Hold fn and speak")
        #expect(card.title(key: .rightOption, listening: false) == "Hold Right ⌥ and speak")
        #expect(card.title(key: .optionSpace, listening: false) == "Hold ⌥ Space and speak")
        for key in TriggerKey.allCases { #expect(card.title(key: key, listening: true) == "Listening…") }
        #expect(card.detail(heard: false, handsFree: false) == "Release to see your words. Your voice stays on this Mac.")
        #expect(card.detail(heard: true, handsFree: false) == "It works. VoiceType is in your menu bar.")
        #expect(card.detail(heard: true, handsFree: true) == "Pause to see your words. Your voice stays on this Mac.")
    }

    @Test func cardSaysWhyItWaitsForTheMicrophone() {
        for s in Self.all where s.card == .dictate {
            let line = s.detail(heard: false, handsFree: false)
            #expect((line == "Allow the microphone to start. Your voice stays on this Mac.") == (s.microphone == .notAsked))
        }
    }

    @Test func otherStatesSayWhatToDo() {
        for listening in [false, true] {
            #expect(FirstRun.Card.moveToApplications.title(key: .fn, listening: listening) == "VoiceType is running from the disk image.")
            #expect(FirstRun.Card.addModel.title(key: .fn, listening: listening) == "Add the speech model")
            #expect(FirstRun.Card.microphoneDenied.title(key: .fn, listening: listening) == "Microphone access is off.")
            #expect(FirstRun.Card.microphoneRestricted.title(key: .fn, listening: listening)
                == "Your organisation controls microphone access on this Mac.")
        }
        #expect(FirstRun.Card.moveToApplications.detail(heard: false, handsFree: false)
            == "Drag it to Applications, then open it from there.")
        #expect(FirstRun.Card.microphoneDenied.detail(heard: false, handsFree: false) == "VoiceType cannot hear you until you allow it.")
        #expect(FirstRun.Card.microphoneRestricted.detail(heard: false, handsFree: false) == "Ask IT to allow VoiceType.")
        #expect(FirstRun.Card.addModel.detail(heard: false, handsFree: false) == nil)
    }

    @Test func savedKeyIsActiveOnlyThroughItsOwnRoute() {
        for key in [TriggerKey.fn, .rightOption] {
            for tap in [false, true] {
                // No automatic ⌥ Space: the hot key is not even tried for another saved key.
                var tried = false
                let active = key.active(tapRunning: tap) { tried = true; return true }
                #expect(active == (tap ? key : nil))
                #expect(!tried)
            }
        }
        for tap in [false, true] {
            #expect(TriggerKey.optionSpace.active(tapRunning: tap, registerOptionSpace: { true }) == .optionSpace)
            #expect(TriggerKey.optionSpace.active(tapRunning: tap, registerOptionSpace: { false }) == nil)
        }
    }

    @Test func keyProblemSaysWhyOtherAppsDoNotHearIt() {
        for key in TriggerKey.allCases {
            for monitoring in [false, true] { #expect(key.problem(active: true, inputMonitoring: monitoring) == nil) }
        }
        #expect(TriggerKey.fn.problem(active: false, inputMonitoring: false) == "fn is off in other apps")
        #expect(TriggerKey.rightOption.problem(active: false, inputMonitoring: false) == "Right ⌥ is off in other apps")
        #expect(TriggerKey.fn.problem(active: false, inputMonitoring: true) == "fn works after you reopen VoiceType")
        for monitoring in [false, true] {
            #expect(TriggerKey.optionSpace.problem(active: false, inputMonitoring: monitoring) == "⌥ Space is taken by another app")
        }
        // On the card fn and Right ⌥ need nothing; only a taken ⌥ Space cannot work there.
        for key in TriggerKey.allCases {
            #expect(key.cardProblem(active: true) == nil)
            #expect((key.cardProblem(active: false) != nil) == (key == .optionSpace))
        }
    }

    @Test func keyRowIsOfferedOnlyWhenItHelps() {
        for fn in [nil, false, true] as [Bool?] {
            for monitoring in [false, true] {
                #expect(FirstRun.keyRow(.optionSpace, inputMonitoring: monitoring, fnDoesNothing: fn) == .hidden)
            }
            #expect(FirstRun.keyRow(.fn, inputMonitoring: false, fnDoesNothing: fn) == .allow)
            #expect(FirstRun.keyRow(.rightOption, inputMonitoring: false, fnDoesNothing: fn) == .allow)
            #expect(FirstRun.keyRow(.rightOption, inputMonitoring: true, fnDoesNothing: fn) == .hidden)
            #expect(FirstRun.keyRow(.fn, inputMonitoring: true, fnDoesNothing: fn) == (fn == true ? .hidden : .keyboardSetting))
        }
    }

    /// Right ⌥ released while the left ⌥ is still down is a release.
    @Test func rightOptionIsReadFromItsOwnBit() {
        let option: UInt64 = 0x8_0000, left: UInt64 = 0x20, right: UInt64 = 0x40, other: UInt64 = 0x100
        #expect(TriggerKey.rightOptionDown(flags: option | right | other))
        #expect(TriggerKey.rightOptionDown(flags: option | left | right))
        #expect(!TriggerKey.rightOptionDown(flags: option | left | other))
        #expect(!TriggerKey.rightOptionDown(flags: other))
        #expect(TriggerKey.rightOptionDown(flags: option)) // from software that sets no side
    }

    @Test func cardOpensOnceWhenAnUpdateLosesAPermission() {
        func opens(_ complete: Bool, _ lost: Bool, _ last: String?) -> Bool {
            FirstRun.opensAfterUpdate(complete: complete, permissionLost: lost, build: "2", lastBuild: last)
        }
        #expect(opens(true, true, nil))
        #expect(opens(true, true, "1"))
        #expect(!opens(true, true, "2"))  // no update: switched off on purpose, or said already
        #expect(!opens(true, false, nil)) // nothing lost
        #expect(!opens(false, true, nil)) // first run opens by itself
    }
}
