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

    @Test func onePersonNeedsAHigherScore() {
        var lib = VoiceLibrary()
        lib.remember(name: "Priya", vector: a, source: "m1#1")
        let near: [Float] = [0.58, 0.8146, 0, 0] // cosine 0.58 with Priya: above the usual bar, below the solo one
        #expect(lib.match([1: near]).isEmpty)
        lib.remember(name: "Rishabh", vector: c, source: "m1#2")
        #expect(lib.match([1: near])[1]?.name == "Priya")
        #expect(lib.match([1: near], short: true).isEmpty) // a short live clip needs more
        var logged: [(Int, String, Float, Float)] = []
        _ = lib.match([1: near]) { logged.append(($0, $1, $2, $3)) }
        #expect(logged.count == 1 && logged[0].1 == "Priya" && abs(logged[0].2 - 0.58) < 1e-3)
    }

    @Test func guessesAreMarked() {
        #expect(VoiceLibrary.guess("Priya") == "Priya?")
        #expect(VoiceLibrary.isGuess("Priya?"))
        #expect(!VoiceLibrary.isGuess("Priya"))
    }

    @Test func roundTripsAsJSON() throws {
        var lib = VoiceLibrary()
        lib.remember(name: "Priya", vector: a, source: "m1#1")
        let back = try JSONDecoder().decode(VoiceLibrary.self, from: JSONEncoder().encode(lib))
        #expect(back.voices.map(\.name) == ["Priya"])
        #expect(try JSONDecoder().decode(VoiceLibrary.self, from: Data("{}".utf8)).voices.isEmpty)
    }

    @Test func detachedPrintsStayButNoLongerAnswerToTheMeeting() {
        var lib = VoiceLibrary()
        lib.remember(name: "Raj", vector: [1, 0, 0], source: "100#2")
        lib.remember(name: "Mia", vector: [0, 1, 0], source: "200#2")
        lib.detach(sourcePrefix: "100#", tag: "~1")
        lib.forget(source: "100#2") // the re-transcribed meeting's new speaker 2, renamed
        #expect(lib.voices.map(\.name).sorted() == ["Mia", "Raj"])
        #expect(lib.voices.first { $0.name == "Raj" }?.prints.map(\.source) == ["100#2~1"])
    }

    /// One bad entry fails the load (the store then moves the file aside), never reads as "no voices".
    @Test func badEntryFailsTheLoad() {
        let json = #"{"version":1,"voices":[{"id":"not-a-uuid","name":"Priya","prints":[]}]}"#
        #expect(throws: (any Error).self) { try JSONDecoder().decode(VoiceLibrary.self, from: Data(json.utf8)) }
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

    /// Chat lines and buttons (what a Slack or Teams window also holds): never a name.
    @Test func ignoresSentencesAndButtons() {
        for label in ["Priya is talking to the client now", "Rahul is speaking at the conference tomorrow", "Public speaking",
                      "Start speaking", "Who's speaking", "Thanks for speaking", "Who is speaking?", "Stop talking",
                      "Speaking: about yesterday's meeting", "Tips for speaking clearly", "I was talking to Priya",
                      "Priya Shah is speaking about the roadmap", "Keep talking"] {
            #expect(ScreenSpeakers.speakingName(in: label) == nil, "\(label)")
        }
    }

    /// Commas only before "speaking" (a chat line, say): no name, and no crash.
    @Test func commasOnlyGiveNoName() {
        for label in [", is speaking", ",, speaking", "Speaking: ,"] {
            #expect(ScreenSpeakers.speakingName(in: label) == nil, "\(label)")
        }
    }

    @Test func readsMarksWithStates() {
        #expect(ScreenSpeakers.speakingName(in: "Priya Shah, Speaking, Video on") == "Priya Shah")
        #expect(ScreenSpeakers.speakingName(in: "Priya Shah is speaking now") == "Priya Shah")
        #expect(ScreenSpeakers.speakingName(in: "Will Smith, speaking") == "Will Smith")
        #expect(ScreenSpeakers.speakingName(in: "He Wei, speaking") == "He Wei")
        #expect(ScreenSpeakers.speakingName(in: "Tra My is speaking") == "Tra My")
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

    /// Two people the voice models split into four voices: the screen names each piece, and the
    /// pieces with the same name are joined, so two speakers, numbered 1 and 2.
    @Test func voicesWithTheSameNameAreJoined() {
        let segs = [o(0, 10, 1), o(10, 20, 2), o(20, 30, 3), o(30, 40, 4)]
        var s: [ScreenSighting] = []
        for t in 1...39 where t % 10 != 0 {
            let name = (t / 10) % 2 == 0 ? "Priya" : "Rahul"
            s.append(ScreenSighting(at: Double(t), names: [name]))
        }
        #expect(ScreenSpeakers.names(segments: segs, sightings: s).count == 2) // one voice per name: two pieces unnamed
        let named = ScreenSpeakers.names(segments: segs, sightings: s, shared: true)
        #expect(named == [1: "Priya", 2: "Rahul", 3: "Priya", 4: "Rahul"])
        let m = ScreenSpeakers.merged(segs, names: named)
        #expect(m.speakers == 2)
        let joined: [Int?] = m.segments.map { $0.voice }
        #expect(joined == [1, 2, 1, 2])
        #expect(m.names == [1: "Priya", 2: "Rahul"])
        // Short split pieces (2 sightings, all one name already given): joined too.
        let pieces = segs + [o(41, 43, 5), o(44, 46, 6)]
        let short = s + [ScreenSighting(at: 41.5, names: ["Priya"]), ScreenSighting(at: 42.5, names: ["Priya"]),
                         ScreenSighting(at: 44.5, names: ["Rahul"]), ScreenSighting(at: 45.5, names: ["Rahul"])]
        let all = ScreenSpeakers.merged(pieces, names: ScreenSpeakers.names(segments: pieces, sightings: short, shared: true))
        #expect(all.speakers == 2)
        // Unnamed voices keep their own number.
        let partly = ScreenSpeakers.merged(segs + [o(40, 50, 5)], names: [1: "Priya", 3: "Priya"])
        let voices: [Int?] = partly.segments.map { $0.voice }
        #expect(voices == [1, 2, 1, 3, 4])
        #expect(partly.speakers == 4)
    }

    /// One voice found, two people on screen (6 and 4 sightings): not all lines under one name.
    @Test func oneVoiceTwoPeopleStaysUnnamed() {
        let segs = [o(0, 30, 1)]
        let s = (1...6).map { ScreenSighting(at: Double($0) * 4, names: ["Priya Shah"]) }
            + (1...4).map { ScreenSighting(at: Double($0) * 4 + 2, names: ["Rahul"]) }
        #expect(ScreenSpeakers.names(segments: segs, sightings: s).isEmpty)
        // One person with a stray sighting at a turn change: still named.
        let one = (1...9).map { ScreenSighting(at: Double($0) * 3, names: ["Priya Shah"]) } + [ScreenSighting(at: 29, names: ["Rahul"])]
        #expect(ScreenSpeakers.names(segments: segs, sightings: one) == [1: "Priya Shah"])
    }

    /// A Slack huddle with one other person: the screen shows one name (and mine while I talk),
    /// so at most one voice among the others. An app the screen can't read gives no count.
    @Test func countsOthersSeenOnScreen() {
        let segs = [o(0, 20, 1), o(30, 50, 2), TranscriptSegment(start: 20, end: 30, channel: .me, text: "hi")]
        var s = (1...19).map { ScreenSighting(at: Double($0), names: ["Rishabh"]) }
        s += (31...49).map { ScreenSighting(at: Double($0), names: $0 % 5 == 0 ? [] : ["Rishabh"]) }
        s += (21...29).map { ScreenSighting(at: Double($0), names: ["Ganapathi"]) }
        #expect(ScreenSpeakers.othersSeen(segments: segs, sightings: s) == 1)
        let two = s + [ScreenSighting(at: 40.5, names: ["Priya"]), ScreenSighting(at: 41.5, names: ["Priya"])]
        #expect(ScreenSpeakers.othersSeen(segments: segs, sightings: two) == 2)
        // Nobody shown in most polls while they talk: the screen can't tell.
        let blank = (1...49).map { ScreenSighting(at: Double($0), names: $0 < 8 ? ["Rishabh"] : []) }
        #expect(ScreenSpeakers.othersSeen(segments: segs, sightings: blank) == nil)
        #expect(ScreenSpeakers.othersSeen(segments: segs, sightings: []) == nil)
    }

    @Test func tooFewSightingsGiveNoName() {
        let n = ScreenSpeakers.names(segments: [o(0, 10, 1)], sightings: [ScreenSighting(at: 2, names: ["Priya"])])
        #expect(n.isEmpty)
    }

    @Test func excludesMeAndOneNamePerVoice() {
        let segs = [o(0, 10, nil), TranscriptSegment(start: 12, end: 20, channel: .me, text: "hi")]
        // My tile: lit while only I talk (and twice while the others talk too).
        let mine = (13...18).map { ScreenSighting(at: Double($0), names: ["Ganapathi"]) } + (1...2).map { ScreenSighting(at: Double($0), names: ["Ganapathi"]) }
        let s = mine + (1...6).map { ScreenSighting(at: Double($0) + 0.5, names: ["Priya"]) }
        #expect(ScreenSpeakers.myNames(sightings: s, segments: segs) == ["ganapathi"])
        #expect(ScreenSpeakers.names(segments: segs, sightings: s) == [0: "Priya"])
    }

    @Test func surnameFirstNamesStayWhole() {
        #expect(ScreenSpeakers.speakingName(in: "Shah, Priya is speaking") == "Shah, Priya")
        #expect(ScreenSpeakers.speakingName(in: "Shah, Priya, speaking") == "Shah, Priya")
        #expect(ScreenSpeakers.speakingName(in: "Speaking: Shah, Priya") == "Shah, Priya")
        #expect(ScreenSpeakers.speakingName(in: "Priya Shah, muted, speaking") == "Priya Shah")
        #expect(ScreenSpeakers.speakingName(in: "Shah, Priya, video on, speaking") == "Shah, Priya")
        #expect(ScreenSpeakers.speakingName(in: "Shah, Priya (External), speaking") == "Shah, Priya")
        #expect(ScreenSpeakers.speakingName(in: "Rahul, muted, speaking") == "Rahul")
        #expect(ScreenSpeakers.speakingName(in: "Priya Shah, attendee, is speaking") == "Priya Shah")
        #expect(ScreenSpeakers.speakingName(in: "Speaking: Priya Shah, Raj Kumar") == "Priya Shah")
    }

    @Test func liveNameNeedsOnePerson() {
        let s = [ScreenSighting(at: 0, names: ["Priya"]), ScreenSighting(at: 1, names: ["Priya"]), ScreenSighting(at: 2, names: ["Priya"]),
                 ScreenSighting(at: 3, names: ["Rishabh"])]
        #expect(ScreenSpeakers.name(during: 0...2, sightings: s) == "Priya")
        #expect(ScreenSpeakers.name(during: 0...2, sightings: s, exclude: ["priya"]) == nil)
        #expect(ScreenSpeakers.name(during: 5...9, sightings: s) == nil)
        let mixed = [ScreenSighting(at: 1, names: ["Priya"]), ScreenSighting(at: 2, names: ["Rishabh"]), ScreenSighting(at: 3, names: ["Priya"])]
        #expect(ScreenSpeakers.name(during: 0...3, sightings: mixed) == nil)
    }

    @Test func liveNameNeedsThreeSightings() {
        let two = [ScreenSighting(at: 1, names: ["Priya"]), ScreenSighting(at: 2, names: ["Priya"])]
        #expect(ScreenSpeakers.name(during: 0...2, sightings: two) == nil)
    }

    /// A label that stays on screen (a chat line) is seen in every poll, also while nobody talks.
    @Test func stuckLabelNamesNobody() {
        let segs = [o(10, 20, 1), o(40, 50, 2)]
        var polls = (0..<60).map { ScreenSighting(at: Double($0), names: ["Rahul"]) } // on all the time
        for i in 11...19 { polls[i].names.append("Priya") }                          // a real mark: only while voice 1 talks
        for i in 41...49 { polls[i].names = ["Rahul", "Neel"] }
        #expect(ScreenSpeakers.stuckNames(sightings: polls, others: segs) == ["rahul"])
        let n = ScreenSpeakers.names(segments: segs, sightings: polls)
        #expect(n == [1: "Priya", 2: "Neel"])
        // Too few quiet polls to judge: nothing is called stuck.
        #expect(ScreenSpeakers.stuckNames(sightings: Array(polls[10...21]), others: segs).isEmpty)
    }

    /// A presenter who talks nearly all the time, marked also in a few transcript gaps: not stuck.
    @Test func presenterInTranscriptGapsIsNotStuck() {
        // Speech 0–100 s with gaps at 30–45 and 70–85 (a dropped chunk, say).
        let segs = [o(0, 30, 1), o(45, 70, 1), o(85, 100, 1)]
        var polls = (0..<100).map { ScreenSighting(at: Double($0), names: ["Priya"]) }
        for i in [34, 40, 74, 78, 80] { polls[i].names = [] } // in the gaps the mark is on 11 of 16 quiet polls
        #expect(ScreenSpeakers.stuckNames(sightings: polls, others: segs).isEmpty)
        // The same rate in the gaps as while talking: stuck.
        let always = (0..<100).map { ScreenSighting(at: Double($0), names: ["Priya"]) }
        #expect(ScreenSpeakers.stuckNames(sightings: always, others: segs) == ["priya"])
    }

    @Test func coverageFindsTimes() {
        let cover = ScreenSpeakers.Coverage([o(10, 12, 1), o(11, 15, 1), o(30, 31, 2)])
        #expect(cover.contains(9.5) && cover.contains(16) && cover.contains(29))
        #expect(!cover.contains(20) && !cover.contains(33))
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
        // Their long run in the middle of my draft (no headphones) goes; my words on both sides stay.
        #expect(EchoFilter.stripEcho("Yes I agree with that. Finance signed off the estimate yesterday, so we are clear. Then we ship on Friday and tell the client.",
                                     heard: theirs) == "Yes I agree with that. Then we ship on Friday and tell the client.")
    }
}
