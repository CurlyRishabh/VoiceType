import Foundation
import Testing
@testable import VoiceTypeCore

@Suite struct CallScreenReadingTests {
    /// An accessibility element, as the call app gives it.
    struct E {
        var role = "AXGroup", labels: [String] = [], classes: [String] = [], kids: [E] = []
    }

    /// Reads a window breadth first, as the app does.
    func read(_ window: E) -> CallScreenReading {
        var r = CallScreenReading()
        var queue: [(E, Int?)] = [(window, nil)], next = 0
        while next < queue.count {
            let (e, tile) = queue[next]
            next += 1
            let inside = r.visit(role: e.role, labels: e.labels, classes: e.classes, tile: tile)
            queue += e.kids.map { ($0, inside) }
        }
        return r
    }

    func tile(_ label: String, talking: Bool = false) -> E {
        E(role: "AXMenuItem", labels: [label], kids: [E(kids: [E(classes: talking ? ["ui-box", "vdi-frame-occlusion"] : ["ui-box"])])])
    }

    @Test func teamsGallery() {
        let r = read(E(role: "AXWindow", labels: ["Daily stand-up | Microsoft Teams"], kids: [E(kids: [
            tile("Myself video, Test User, Unmuted, Has context menu"),
            tile("Priya Shah (Guest), Unmuted, Context menu is available", talking: true),
            tile("Rao, Rahul (External), muted, Context menu is available"),
            tile("Bad network connection indicator, Mira Novak, Muted, Has context menu"),
            tile("Shared content, Has context menu"),
            E(role: "AXButton", labels: ["Leave"]),
        ])]))
        #expect(r.isCall)
        #expect(r.me == "Test User")
        #expect(r.people == ["Priya Shah", "Rao, Rahul", "Mira Novak"])
        #expect(r.muted == ["Rao, Rahul", "Mira Novak"])
        #expect(r.talking == ["Priya Shah"])
    }

    /// Your own tile lights up too: never one of the others. A mark in a menu inside a tile isn't the tile's.
    @Test func onlyTheOthersTalk() {
        var other = tile("Priya Shah, Unmuted, Has context menu")
        other.kids.append(E(role: "AXMenuItem", labels: ["Pin"], kids: [E(classes: ["vdi-frame-occlusion"])]))
        let r = read(E(kids: [tile("Myself video, Test User, Unmuted, Has context menu", talking: true), other,
                              E(labels: ["Test User is speaking"])]))
        #expect(r.talking.isEmpty)
        #expect(r.people == ["Priya Shah"])
    }

    @Test func compactViewSaysIt() {
        let some = read(E(labels: ["Meeting compact view | Daily"], kids: [E(labels: ["Priya Shah (Guest) is speaking"])]))
        #expect(some.isCall && some.talking == ["Priya Shah"])
        let none = read(E(labels: ["Meeting compact view | Daily"], kids: [E(labels: ["Nobody is speaking"])]))
        #expect(none.isCall && none.talking.isEmpty)
        #expect(read(E(labels: ["You are speaking is speaking"])).talking.isEmpty) // Teams' own words for you
    }

    @Test func peoplePanel() {
        let rows = ["Test User (You), Organizer, Unmuted", "Priya Shah (Guest), Meeting guest, Muted", "Rahul Rao, Presenter, Unmuted"]
        let r = read(E(kids: rows.map { E(role: "AXRow", labels: [$0]) }))
        #expect(r.me == "Test User")
        #expect(r.people == ["Priya Shah", "Rahul Rao"])
        #expect(r.muted == ["Priya Shah"])
    }

    /// A badge before your tile, longer states, surnames that are also states.
    @Test func labelsWithMoreInThem() {
        let r = read(E(kids: ["Bad network connection indicator, Myself video, Test User, Unmuted, Has context menu",
                              "Priya Hand, External, Microphone muted, Has context menu", "Shah, Asha, Hand raised, unmuted, Has context menu"].map { E(role: "AXMenuItem", labels: [$0]) }))
        #expect(r.me == "Test User")
        #expect(r.people == ["Priya Hand", "Shah, Asha"])
        #expect(r.muted == ["Priya Hand"])
    }

    /// "Hide me", and nobody talking: the Leave button beside the tiles says it is the call.
    @Test func yourTileHidden() {
        let tile = E(role: "AXMenuItem", labels: ["Priya Shah, muted, Has context menu"])
        #expect(!read(E(kids: [tile])).isCall)
        #expect(read(E(kids: [tile, E(role: "AXButton", labels: ["Leave (⌘+Shift+H)"])])).muted == ["Priya Shah"])
    }

    @Test func aHalfReadWindowDoesNotSayWhoIsMuted() {
        var r = read(E(kids: [E(role: "AXMenuItem", labels: ["Myself video, Test User, Unmuted, Has context menu"])]))
        #expect(r.muted == [])
        r.cut = true
        #expect(r.muted == nil)
    }

    /// Teams' other windows: chats with names, menus and rows, but no call.
    @Test func chatListIsNoCall() {
        let r = read(E(kids: [E(role: "AXMenuItem", labels: ["Priya Shah, Has context menu"]), E(role: "AXRow", labels: ["Rahul Rao, last message, Muted"]),
                              E(role: "AXTextArea", labels: ["Priya is speaking"])]))
        #expect(!r.isCall)
        #expect(r.people.isEmpty && r.muted == nil && r.talking.isEmpty)
    }
}

@Suite struct NamesByMutingTests {
    func o(_ s: Double, _ e: Double, _ voice: Int) -> TranscriptSegment { TranscriptSegment(start: s, end: e, channel: .others, text: "x", voice: voice) }
    /// A read a second for `seconds`; who is `muted` from those seconds on (nothing: the window doesn't say).
    func reads(_ seconds: Int, _ muted: [Int: [String]]) -> [ScreenSighting] {
        (0..<seconds).map { t in ScreenSighting(at: Double(t) + 0.5, names: [], muted: muted.filter { $0.key <= t }.max { $0.key < $1.key }?.value) }
    }

    @Test func theOneNotMuted() {
        let segs = [o(0, 10, 1), o(10, 20, 2)]
        let s = reads(20, [0: ["Rahul"], 11: ["Priya"]]) // unmuting shows a second late
        #expect(ScreenSpeakers.namesByMuting(segments: segs, sightings: s, people: ["Priya", "Rahul"], named: [:]) == [1: "Priya", 2: "Rahul"])
    }

    /// The host never mutes: named first, then the others by what is left.
    @Test func namedVoicesLeaveFewer() {
        let segs = [o(0, 10, 1), o(10, 20, 2)]
        let s = reads(20, [0: ["Rahul"], 10: []])
        #expect(ScreenSpeakers.namesByMuting(segments: segs, sightings: s, people: ["Priya", "Rahul"], named: [:]) == [1: "Priya", 2: "Rahul"])
        #expect(ScreenSpeakers.namesByMuting(segments: segs, sightings: s, people: ["Priya", "Rahul"], named: [1: "priya"]) == [2: "Rahul"])
    }

    /// Somebody named and the last one left both unmuted all along: the voice may be a piece of either.
    @Test func noNameWithoutAnyMuting() {
        let segs = [o(0, 10, 1), o(10, 20, 2)]
        #expect(ScreenSpeakers.namesByMuting(segments: segs, sightings: reads(20, [0: []]), people: ["Priya", "Rahul"], named: [1: "Priya"]).isEmpty)
        // Alone on the call with you: theirs, when there is one voice.
        #expect(ScreenSpeakers.namesByMuting(segments: segs, sightings: reads(20, [0: []]), people: ["Priya"], named: [:]).isEmpty)
        #expect(ScreenSpeakers.namesByMuting(segments: [o(0, 10, 1)], sightings: reads(20, [0: []]), people: ["Priya"], named: [:]) == [1: "Priya"])
    }

    @Test func noNameWhenItCouldBeTwo() {
        let segs = [o(0, 10, 1), o(10, 12, 2)]
        // Asha's state was never seen: she may be the one.
        #expect(ScreenSpeakers.namesByMuting(segments: segs, sightings: reads(20, [0: ["Rahul"]]), people: ["Priya", "Rahul", "Asha"], named: [:]).isEmpty)
        // Known for the first second only (then another window was in front): that says nothing about the rest.
        #expect(ScreenSpeakers.namesByMuting(segments: segs, sightings: Array(reads(1, [0: ["Rahul"]])) + (1..<20).map { ScreenSighting(at: Double($0) + 0.5, names: []) },
                                             people: ["Priya", "Rahul"], named: [:]).isEmpty)
        // Too short to tell.
        #expect(ScreenSpeakers.namesByMuting(segments: [o(10, 12, 2)], sightings: reads(20, [0: ["Rahul"]]), people: ["Priya", "Rahul"], named: [:]).isEmpty)
    }
}
