import Foundation
import Testing
@testable import VoiceTypeCore

@Suite struct VoiceLibraryTests {
    let a: [Float] = [1, 0, 0, 0]
    let a2: [Float] = [0.9, 0.3, 0, 0]
    let b: [Float] = [0, 1, 0, 0]
    let c: [Float] = [0, 0, 1, 0]

    @Test func remembersAndMatches() {
        var lib = VoiceLibrary()
        lib.remember(name: "Priya", vector: a, source: "m1#1")
        lib.remember(name: "Rishabh", vector: b, source: "m1#2")
        let m = lib.match([1: a2, 2: b, 3: c])
        #expect(m[1]?.name == "Priya")
        #expect(m[2]?.name == "Rishabh")
        #expect(m[3] == nil) // unknown voice stays unnamed
    }

    @Test func sameNameAnyCapitalsIsOnePerson() {
        var lib = VoiceLibrary()
        lib.remember(name: "Priya", vector: a, source: "m1#1")
        lib.remember(name: " priya ", vector: a2, source: "m2#1")
        #expect(lib.voices.count == 1)
        #expect(lib.voices[0].prints.count == 2)
    }

    @Test func renamingAgainMovesThePrint() {
        var lib = VoiceLibrary()
        lib.remember(name: "Priya", vector: a, source: "m1#1")
        lib.remember(name: "Pooja", vector: a, source: "m1#1")
        #expect(lib.voices.map(\.name) == ["Pooja"])
        lib.remember(name: "", vector: a, source: "m1#1") // name cleared
        #expect(lib.voices.isEmpty)
    }

    @Test func oneNamePerSpeakerBestPairWins() {
        var lib = VoiceLibrary()
        lib.remember(name: "Priya", vector: a, source: "m1#1")
        let m = lib.match([1: a2, 2: a])
        #expect(m[2]?.name == "Priya")
        #expect(m[1] == nil)
    }

    @Test func ambiguousMatchIsLeftUnnamed() {
        var lib = VoiceLibrary()
        lib.remember(name: "Priya", vector: [1, 0.05, 0, 0], source: "m1#1")
        lib.remember(name: "Pooja", vector: [1, 0, 0.05, 0], source: "m1#2")
        #expect(lib.match([1: a]).isEmpty)
    }

    @Test func keepsTheNewestPrints() {
        var lib = VoiceLibrary()
        for i in 0..<(VoiceLibrary.maxPrints + 3) {
            lib.remember(name: "Priya", vector: a, source: "m\(i)#1", at: Date(timeIntervalSince1970: Double(i)))
        }
        #expect(lib.voices[0].prints.count == VoiceLibrary.maxPrints)
        #expect(lib.voices[0].prints.contains { $0.source == "m0#1" } == false)
    }

    @Test func meanIsNormalised() {
        let m = VoiceLibrary.mean([(a, 1), (b, 1)])
        #expect(abs(VoiceLibrary.dot(m, m) - 1) < 1e-5)
        #expect(VoiceLibrary.mean([]).isEmpty)
    }

    @Test func roundTripsAsJSON() throws {
        var lib = VoiceLibrary()
        lib.remember(name: "Priya", vector: a, source: "m1#1")
        let back = try JSONDecoder().decode(VoiceLibrary.self, from: JSONEncoder().encode(lib))
        #expect(back.voices.map(\.name) == ["Priya"])
        #expect(try JSONDecoder().decode(VoiceLibrary.self, from: Data("{}".utf8)).voices.isEmpty)
    }
}

@Suite struct ScreenSpeakersTests {
    @Test func readsSpeakingLabels() {
        #expect(ScreenSpeakers.speakingName(in: "Priya Shah is speaking") == "Priya Shah")
        #expect(ScreenSpeakers.speakingName(in: "Priya Shah, speaking") == "Priya Shah")
        #expect(ScreenSpeakers.speakingName(in: "Priya Shah (Guest), Speaking") == "Priya Shah")
        #expect(ScreenSpeakers.speakingName(in: "Speaking: Rishabh Bisht") == "Rishabh Bisht")
        #expect(ScreenSpeakers.speakingName(in: "Rishabh Bisht is talking") == "Rishabh Bisht")
        #expect(ScreenSpeakers.speakingName(in: "Rishabh Bisht (speaking)") == "Rishabh Bisht")
    }

    @Test func ignoresOtherLabels() {
        #expect(ScreenSpeakers.speakingName(in: "Priya Shah, muted") == nil)
        #expect(ScreenSpeakers.speakingName(in: "Priya Shah is not speaking") == nil)
        #expect(ScreenSpeakers.speakingName(in: "You are speaking") == nil)
        #expect(ScreenSpeakers.speakingName(in: "Speaking") == nil)
        #expect(ScreenSpeakers.speakingName(in: "Public speaking tips for engineers and managers") == nil)
    }

    @Test func cleansNames() {
        #expect(ScreenSpeakers.cleanName("Priya Shah (You)") == "Priya Shah")
        #expect(ScreenSpeakers.cleanName("Neel Goyal, Organizer") == "Neel Goyal")
        #expect(ScreenSpeakers.cleanName("Everyone") == nil)
    }

    func o(_ s: Double, _ e: Double, _ v: Int?) -> TranscriptSegment { TranscriptSegment(start: s, end: e, channel: .others, text: "x", voice: v) }

    @Test func namesVoicesByTime() {
        let segs = [o(0, 10, 1), o(10, 20, 2), TranscriptSegment(start: 20, end: 30, channel: .me, text: "hi")]
        var sightings = (1...8).map { ScreenSighting(at: Double($0), names: ["Priya"]) }
        sightings += (12...18).map { ScreenSighting(at: Double($0), names: ["Rishabh"]) }
        sightings += (22...28).map { ScreenSighting(at: Double($0), names: ["Ganapathi"]) } // me: no Others there
        let n = ScreenSpeakers.names(segments: segs, sightings: sightings)
        #expect(n == [1: "Priya", 2: "Rishabh"])
    }

    @Test func tooFewSightingsGiveNoName() {
        let n = ScreenSpeakers.names(segments: [o(0, 10, 1)], sightings: [ScreenSighting(at: 2, names: ["Priya"])])
        #expect(n.isEmpty)
    }

    @Test func excludesMeAndOneNamePerVoice() {
        let segs = [o(0, 10, nil)]
        let s = (1...6).map { ScreenSighting(at: Double($0), names: ["Ganapathi"]) } + (1...4).map { ScreenSighting(at: Double($0), names: ["Priya"]) }
        #expect(ScreenSpeakers.names(segments: segs, sightings: s, exclude: ["ganapathi"]) == [0: "Priya"])
    }

    @Test func liveNameNeedsOnePerson() {
        let s = [ScreenSighting(at: 1, names: ["Priya"]), ScreenSighting(at: 2, names: ["Priya"]), ScreenSighting(at: 3, names: ["Rishabh"])]
        #expect(ScreenSpeakers.name(during: 0...2, sightings: s) == "Priya")
        #expect(ScreenSpeakers.name(during: 5...9, sightings: s) == nil)
        let mixed = [ScreenSighting(at: 1, names: ["Priya"]), ScreenSighting(at: 2, names: ["Rishabh"])]
        #expect(ScreenSpeakers.name(during: 0...3, sightings: mixed) == nil)
    }
}

@Suite struct DraftEchoTests {
    @Test func stripsTheOthersWordsFromMyDraft() {
        let mine = "Hi both, quick check. Finance signed off the estimate yesterday, so we are clear."
        let theirs = "Finance signed off the estimate yesterday, so we are clear to start."
        #expect(EchoFilter.stripEcho(mine, heard: theirs) == "Hi both, quick check.")
        #expect(EchoFilter.stripEcho("Sounds good to me", heard: "Thursday works") == "Sounds good to me")
        #expect(EchoFilter.stripEcho("Yes", heard: "") == "Yes")
        // Mostly their words: the whole draft is echo.
        #expect(EchoFilter.stripEcho("signed off the estimate yesterday", heard: theirs) == "")
        // A reply that shares a few words in the middle stays whole.
        #expect(EchoFilter.stripEcho("Okay so the estimate yesterday was fine for me and the team", heard: theirs)
                == "Okay so the estimate yesterday was fine for me and the team")
    }
}
