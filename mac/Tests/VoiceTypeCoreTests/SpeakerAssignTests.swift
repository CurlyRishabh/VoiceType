import Foundation
import Testing
@testable import VoiceTypeCore

@Suite struct SpeakerAssignTests {
    func o(_ s: Double, _ e: Double, _ t: String = "x") -> TranscriptSegment { TranscriptSegment(start: s, end: e, channel: .others, text: t) }

    @Test func timelineJoinsSpeechAndMapsBack() {
        let tl = SpeakerAssign.Timeline([o(10, 12), o(11.5, 14), o(30, 31)], pad: 0, total: 60)
        #expect(tl.ranges == [10...14, 30...31])
        #expect(tl.length == 5)
        let turns = tl.original([SpeakerTurn(start: 3, end: 5, speaker: 7)]) // spans the join
        #expect(turns == [SpeakerTurn(start: 13, end: 14, speaker: 7), SpeakerTurn(start: 30, end: 31, speaker: 7)])
    }

    /// Cut between two stretches of speech near the even cut, or through a long one.
    @Test func timelineInParts() {
        let tl = SpeakerAssign.Timeline([o(0, 100), o(200, 310), o(400, 490)], pad: 0, total: 1000) // joined: 0–100–210–300
        #expect(tl.parts(1) == [0..<300])
        #expect(tl.parts(3) == [0..<100, 100..<210, 210..<300])
        #expect(SpeakerAssign.Timeline([o(0, 300)], pad: 0, total: 300).parts(3) == [0..<100, 100..<200, 200..<300])
        #expect(SpeakerAssign.Timeline([], total: 10).parts(2).isEmpty)
    }

    @Test func meIsIgnored() {
        let tl = SpeakerAssign.Timeline([TranscriptSegment(start: 0, end: 5, channel: .me, text: "hi")], total: 10)
        #expect(tl.ranges.isEmpty)
    }

    @Test func assignsByOverlapAndNumbersInOrder() {
        let segs = [o(0, 4), TranscriptSegment(start: 2, end: 3, channel: .me, text: "me"), o(5, 9), o(10, 12)]
        let turns = [SpeakerTurn(start: 0, end: 4.5, speaker: 5), SpeakerTurn(start: 4.5, end: 9.5, speaker: 2), SpeakerTurn(start: 10, end: 12, speaker: 5)]
        let (out, n) = SpeakerAssign.assign(segs, turns: turns)
        #expect(n == 2)
        #expect(out.map(\.voice) == [1, nil, 2, 1])
    }

    @Test func oneVoiceStaysOthers() {
        let (out, n) = SpeakerAssign.assign([o(0, 2), o(3, 5)], turns: [SpeakerTurn(start: 0, end: 5, speaker: 0)])
        #expect(n == 1)
        #expect(out.allSatisfy { $0.voice == nil })
    }

    @Test func nearestTurnWithinTwoSeconds() {
        let (out, _) = SpeakerAssign.assign([o(0, 2), o(6, 7), o(30, 31)],
                                            turns: [SpeakerTurn(start: 0, end: 2, speaker: 0), SpeakerTurn(start: 8, end: 9, speaker: 1)])
        #expect(out.map(\.voice) == [1, 2, nil])
    }

    @Test func linesSplitByVoiceAndUseNames() {
        var a = o(0, 2, "Hello."), b = o(2.5, 4, "Hi there.")
        a.voice = 1; b.voice = 2
        let lines = MeetingTranscript.lines([a, b], names: [2: "Priya"])
        #expect(lines.map(\.label) == ["Speaker 1", "Priya"])
    }

    @Test func voiceRoundTripsInJSON() throws {
        var s = o(1, 2, "Yes")
        s.voice = 3
        let data = try JSONEncoder().encode(s)
        #expect(String(decoding: data, as: UTF8.self).contains("\"speaker\":\"Speaker 3\""))
        #expect(try JSONDecoder().decode(TranscriptSegment.self, from: data).voice == 3)
    }

    func v(_ s: Double, _ e: Double, _ voice: Int?) -> TranscriptSegment { TranscriptSegment(start: s, end: e, channel: .others, text: "x", voice: voice) }

    /// Two people a real call's voice models split into five voices: joined by how alike their
    /// prints are, numbered again by first appearance.
    @Test func voicesThatSoundAlikeAreJoined() {
        let segs = [v(0, 20, 1), v(20, 40, 2), v(40, 60, 3), v(60, 70, 4), v(70, 80, 5), TranscriptSegment(start: 80, end: 90, channel: .me, text: "me")]
        let prints: [Int: [Float]] = [1: [1, 0.1, 0], 2: [0, 0.2, 1], 3: [0.9, 0.3, 0], 4: [0.8, 0, 0.5], 5: [0.1, 0, 2]]
        let r = SpeakerAssign.joined(segs, prints: prints)
        #expect(r.speakers == 2)
        #expect(r.segments.map(\.voice) == [1, 2, 1, 1, 2, nil])
        // Prints that are not alike: as found.
        let apart = SpeakerAssign.joined(Array(segs[0..<2]), prints: [1: [1, 0.1, 0], 2: [0.4, 1, 0]])
        #expect(apart.speakers == 2)
        // One person in all of them (a huddle with one other person): one voice.
        let one = SpeakerAssign.joined(Array(segs[0..<3]), prints: [1: [1, 0.1, 0], 2: [1, 0.4, 0], 3: [0.9, 0.3, 0]])
        #expect(one.speakers == 1)
        #expect(one.segments.map(\.voice) == [1, 1, 1])
        // A line whose voice could not be told is not given to the one voice that could.
        let rest = SpeakerAssign.joined(Array(segs[0..<3]), prints: [1: [1, 0.1, 0], 2: [1, 0.4, 0]])
        #expect(rest.speakers == 1)
        #expect(rest.segments.map(\.voice) == [1, 1, nil])
    }

    /// The joined print is the average by seconds, however many joins it took: the last voice here is
    /// a hair under the bar.
    @Test func joinedPrintsKeepTheirWeight() {
        func at(_ degrees: Float) -> [Float] { [cos(degrees * .pi / 180), sin(degrees * .pi / 180)] }
        let r = SpeakerAssign.joined([v(0, 20, 1), v(20, 60, 2), v(60, 90, 3), v(90, 105, 4)], prints: [1: at(-2), 2: at(29), 3: at(56), 4: at(88)])
        #expect(r.segments.map(\.voice) == [1, 1, 1, 2])
    }

    /// Two people who sound somewhat alike (0.57 on a real call): one voice each when both were heard
    /// for long, however short the pieces they were found in; a short piece still joins at that likeness.
    @Test func longVoicesNeedACloserMatch() {
        func at(_ degrees: Float) -> [Float] { [cos(degrees * .pi / 180), sin(degrees * .pi / 180)] }
        let prints = [1: at(0), 2: at(55)] // 0.57
        #expect(SpeakerAssign.joined([v(0, 200, 1), v(200, 300, 2)], prints: prints).speakers == 2)
        #expect(SpeakerAssign.joined([v(0, 200, 1), v(200, 215, 2)], prints: prints).speakers == 1)
        #expect(SpeakerAssign.joined([v(0, 200, 1), v(200, 300, 2)], prints: [1: at(0), 2: at(40)]).speakers == 1) // 0.77
    }

    /// The call app's screen knows better: voices it gave two names stay two, also a brief one.
    @Test func voicesNamedApartStayApart() {
        let segs = [v(0, 200, 1), v(200, 400, 2), v(400, 403, 3)]
        let prints: [Int: [Float]] = [1: [1, 0.1], 2: [1, 0.2], 3: [1, 0.15]]
        #expect(SpeakerAssign.joined(segs, prints: prints).speakers == 1)
        let r = SpeakerAssign.joined(segs, prints: prints, names: [1: "Priya", 2: "Rahul", 3: "Asha"])
        #expect(r.segments.map(\.voice) == [1, 2, 3])
        #expect(SpeakerAssign.joined(segs, prints: prints, names: [1: "Priya", 3: "priya"]).speakers == 1)
        // Two brief ones with different names don't meet in the unnamed one between them.
        let brief = SpeakerAssign.joined([v(0, 200, 1), v(200, 207, 2), v(207, 214, 3)], prints: prints, names: [2: "Rahul", 3: "Asha"])
        #expect(brief.segments[1].voice != brief.segments[2].voice)
        // A few seconds a little like the long voice go to it, but not with a name of their own on it.
        let rough: [Int: [Float]] = [1: [1, 0], 2: [0.4, 0.9]]
        #expect(SpeakerAssign.joined([v(0, 200, 1), v(200, 204, 2)], prints: rough).speakers == 1)
        #expect(SpeakerAssign.joined([v(0, 200, 1), v(200, 204, 2)], prints: rough, names: [2: "Asha"]).speakers == 2)
    }

    /// A print of zeros or of numbers that aren't (silence, a model hiccup) is no print.
    @Test func brokenPrintsAreIgnored() {
        for bad in [[0, 0], [.nan, 0], [.infinity, 1]] as [[Float]] {
            let r = SpeakerAssign.joined([v(0, 20, 1), v(20, 40, 2)], prints: [1: [1, 0], 2: bad])
            #expect(r.segments.map(\.voice) == [1, nil])
            #expect(VoiceLibrary.mean([(bad, 3)]).isEmpty)
            #expect(VoiceLibrary.mean([(bad, 3), ([0, 2], 1)]) == [0, 1]) // the good one still counts
        }
    }

    /// A second or two of a voice gives a rough print: it goes to the voice it is most like. One like
    /// nobody's is a person when heard for 3 s, "Others" when shorter; so is a voice with no print.
    @Test func briefVoicesJoinTheNearestPerson() {
        let segs = [v(0, 200, 1), v(200, 400, 2), v(400, 402, 3), v(402, 404, 4), v(404, 408, 5), v(408, 408.5, 6)]
        let prints: [Int: [Float]] = [1: [1, 0, 0, 0, 0], 2: [0, 1, 0, 0, 0], 3: [0.5, 0.1, 1, 0, 0], 4: [0.1, 0, 0, 1, 0], 5: [0.1, 0, 0, 0, 1]]
        let r = SpeakerAssign.joined(segs, prints: prints)
        #expect(r.segments.map(\.voice) == [1, 2, 1, nil, 3, nil])
        #expect(r.speakers == 3)
        // No prints at all (the model did not load): the voices as they were.
        #expect(SpeakerAssign.joined(segs, prints: [:]).speakers == 6)
    }

    @Test func headerListsNamedSpeakers() {
        var info = MeetingInfo(title: "T", startedAt: Date(timeIntervalSince1970: 0), status: .ready)
        info.speakers = 2
        info.speakerNames = ["1": "Rishabh"]
        let h = MeetingRender.header(info, timeZone: TimeZone(identifier: "UTC")!)
        #expect(h.contains("Rishabh (Speaker 1), Speaker 2"))
    }

    @Test func segmentPastEndOfAudioIsSkipped() {
        #expect(SpeakerAssign.Timeline([o(50, 55), o(2, 3)], pad: 0.3, total: 10).ranges == [1.7...3.3])
    }

    @Test func duplicateNameKeysDontCrash() throws {
        let json = #"{"title":"T","startedAt":"2026-01-01T00:00:00Z","status":"ready","speakerNames":{"1":"A","01":"B"}}"#
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        let info = try d.decode(MeetingInfo.self, from: Data(json.utf8))
        #expect(info.names.count == 1)
    }

    @Test func pendingSpeakersHoldTheAudio() {
        var info = MeetingInfo(title: "T", startedAt: Date(timeIntervalSince1970: 0), status: .ready)
        info.endedAt = Date(timeIntervalSince1970: 0)
        info.audioKept = true
        info.speakersPending = true
        #expect(!AudioRetention.expired(info, days: 0, now: Date(timeIntervalSince1970: 100)))
        info.speakersPending = false
        #expect(AudioRetention.expired(info, days: 0, now: Date(timeIntervalSince1970: 100)))
    }
}
