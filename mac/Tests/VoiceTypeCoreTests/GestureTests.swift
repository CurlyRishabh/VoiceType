import Foundation
import Testing
@testable import VoiceTypeCore

struct GestureTests {
    typealias E = TriggerGesture.Effect

    /// Feeds events in order and returns all effects, sending ticks at deadlines like the app does.
    func run(_ events: [TriggerGesture.Event], into g: inout TriggerGesture) -> [E] {
        events.flatMap { g.handle($0) }
    }

    @Test func holdIsPushToTalk() {
        var g = TriggerGesture()
        #expect(g.handle(.keyDown(0)) == [.begin])
        #expect(g.handle(.tick(0.3)) == [.becameHold])
        #expect(g.handle(.keyUp(4.2)) == [.finish])
        #expect(g.state == .idle)
    }

    @Test func longPressWithoutTickStillFinishes() {
        var g = TriggerGesture()
        #expect(run([.keyDown(0), .keyUp(2.0)], into: &g) == [.begin, .finish])
    }

    @Test func pausesDoNotStopAHold() {
        var g = TriggerGesture()
        _ = run([.keyDown(0), .tick(0.3)], into: &g)
        #expect(g.handle(.tick(9)) == [])
        #expect(g.state == .holding)
    }

    @Test func singleTapIsDiscarded() {
        var g = TriggerGesture()
        #expect(run([.keyDown(0), .keyUp(0.1)], into: &g) == [.begin])
        #expect(abs((g.nextDeadline ?? 0) - 0.45) < 1e-9)
        #expect(g.handle(.tick(0.2)) == [])
        #expect(g.handle(.tick(0.46)) == [.cancel])
        #expect(g.state == .idle)
    }

    @Test func doubleTapIsHandsFreeAndNextPressFinishes() {
        var g = TriggerGesture()
        #expect(run([.keyDown(0), .keyUp(0.1), .keyDown(0.3)], into: &g) == [.begin, .becameHandsFree])
        #expect(g.handle(.keyUp(0.4)) == [])
        #expect(g.handle(.tick(60)) == [])          // long pause: still listening
        #expect(g.handle(.otherKey) == [])          // typing while dictating is allowed
        #expect(g.handle(.keyDown(95)) == [.finish])
        #expect(g.handle(.keyUp(95.1)) == [])       // the release after finishing is ignored
        #expect(g.state == .idle)
    }

    @Test func handsFreeKeyStartsAndFinishes() {
        var g = TriggerGesture()
        #expect(g.handle(.handsFreeKey) == [.begin, .becameHandsFree])
        #expect(g.handle(.tick(30)) == [])
        #expect(g.handle(.otherKey) == [])              // typing meanwhile is fine
        #expect(g.handle(.handsFreeKey) == [.finish])
        #expect(g.state == .idle)
    }

    @Test func handsFreeKeyLocksAHold() {
        var g = TriggerGesture()
        _ = run([.keyDown(0), .tick(0.3)], into: &g)
        #expect(g.handle(.handsFreeKey) == [.becameHandsFree])
        #expect(g.handle(.keyUp(2)) == [])              // letting go of fn no longer stops it
        #expect(g.handle(.keyDown(9)) == [.finish])
    }

    @Test func handsFreeKeyDuringATapKeepsRecording() {
        var g = TriggerGesture()
        _ = run([.keyDown(0), .keyUp(0.1)], into: &g)
        #expect(g.handle(.handsFreeKey) == [.becameHandsFree])
        #expect(g.handle(.tick(0.5)) == [])             // no "single tap" cancel afterwards
        #expect(g.state == .handsFree)
    }

    @Test func handsFreeKeyFinishesOnlyOnce() {
        var g = TriggerGesture()
        _ = g.handle(.handsFreeKey)
        #expect(g.handle(.escape) == [.cancel])
        #expect(g.handle(.handsFreeKey) == [.begin, .becameHandsFree]) // a fresh session
    }

    @Test func doubleTapWithinASlowerWindow() {
        var g = TriggerGesture()
        g.doubleTapWindow = 0.5                          // macOS's default double-click speed
        #expect(run([.keyDown(0), .keyUp(0.12), .keyDown(0.55)], into: &g) == [.begin, .becameHandsFree])
    }

    @Test func slowSecondTapStartsAFreshPress() {
        var g = TriggerGesture()
        _ = run([.keyDown(0), .keyUp(0.1)], into: &g)
        #expect(g.handle(.keyDown(0.9)) == [.cancel, .begin])
        #expect(g.state == .pressed(since: 0.9))
    }

    @Test func fnPlusAnotherKeyIsANormalShortcut() {
        var g = TriggerGesture()
        #expect(run([.keyDown(0), .otherKey], into: &g) == [.begin, .cancel])
        var h = TriggerGesture()
        #expect(run([.keyDown(0), .tick(0.3), .otherKey], into: &h) == [.begin, .becameHold, .cancel])
    }

    @Test func typingRightAfterATapCancels() {
        var g = TriggerGesture()
        #expect(run([.keyDown(0), .keyUp(0.1), .otherKey], into: &g) == [.begin, .cancel])
    }

    @Test func escapeCancelsEverywhere() {
        var a = TriggerGesture(); _ = a.handle(.keyDown(0))
        #expect(a.handle(.escape) == [.cancel])
        var b = TriggerGesture(); _ = run([.keyDown(0), .tick(0.3)], into: &b)
        #expect(b.handle(.escape) == [.cancel])
        var c = TriggerGesture(); _ = run([.keyDown(0), .keyUp(0.1), .keyDown(0.2)], into: &c)
        #expect(c.handle(.escape) == [.cancel])
        var d = TriggerGesture()
        #expect(d.handle(.escape) == [])
    }

    @Test func flowBarButtons() {
        var g = TriggerGesture()
        _ = run([.keyDown(0), .keyUp(0.1), .keyDown(0.2)], into: &g)
        #expect(g.handle(.stopButton) == [.finish])
        var h = TriggerGesture()
        _ = run([.keyDown(0), .keyUp(0.1), .keyDown(0.2)], into: &h)
        #expect(h.handle(.cancelButton) == [.cancel])
    }

    @Test func startHandsFreeFromMenu() {
        var g = TriggerGesture()
        #expect(g.startHandsFree() == [.begin, .becameHandsFree])
        #expect(g.startHandsFree() == [])
        #expect(g.handle(.keyDown(5)) == [.finish])
    }

    @Test func keyRepeatIsIgnored() {
        var g = TriggerGesture()
        _ = g.handle(.keyDown(0))
        #expect(g.handle(.keyDown(0.05)) == [])
    }
}

struct AppStyleTests {
    @Test func categories() {
        #expect(AppStyleMap.category(bundleID: "com.tinyspeck.slackmacgap") == .messages)
        #expect(AppStyleMap.category(bundleID: "com.apple.mail") == .email)
        #expect(AppStyleMap.category(bundleID: "md.obsidian") == .notes)
        #expect(AppStyleMap.category(bundleID: "com.google.Chrome") == .other)
        #expect(AppStyleMap.category(bundleID: nil) == .other)
    }

    @Test func defaults() {
        #expect(AppStyleMap.defaultChoice(.messages) == .casual)
        #expect(AppStyleMap.defaultChoice(.email) == .formal)
        #expect(AppStyleMap.defaultChoice(.notes) == .notes)
        #expect(AppStyleMap.defaultChoice(.other) == .off)
        #expect(StyleChoice.formal.polishStyle == .professional)
        #expect(StyleChoice.off.polishStyle == nil)
    }

    @Test func stats() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let entries = [
            UsageStats.Entry(date: now.addingTimeInterval(-60), text: "one two three four five six", audioMillis: 3000),
            UsageStats.Entry(date: now.addingTimeInterval(-3600), text: "- seven, eight!", audioMillis: 1000),
            UsageStats.Entry(date: now.addingTimeInterval(-8 * 24 * 3600), text: "old words not counted", audioMillis: 5000),
        ]
        let s = UsageStats.lastSevenDays(entries, now: now)
        #expect(s.words == 8)
        #expect(abs(s.speakingMinutes - 4.0 / 60) < 1e-9)
        #expect(s.wordsPerMinute == 120)
        #expect(UsageStats.wordCount("नमस्ते, मेरा नाम राहुल है") == 5)
        #expect(UsageStats(words: 900, speakingMinutes: 6).minutesSaved == 14)
    }

    @Test func statsIgnoreUntimedHistoryForSpeed() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let entries = [
            UsageStats.Entry(date: now.addingTimeInterval(-60), text: "one two three four five six", audioMillis: 3000),
            UsageStats.Entry(date: now.addingTimeInterval(-120), text: Array(repeating: "old", count: 50).joined(separator: " "), audioMillis: nil),
        ]
        let s = UsageStats.lastSevenDays(entries, now: now)
        #expect(s.words == 56)            // every word counts towards the total
        #expect(s.wordsPerMinute == 120)  // but only timed ones towards speed (not 1120)
    }

    @Test func dashboardStats() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_000_000)  // day 11, ~13:46 UTC
        let day: TimeInterval = 24 * 3600
        let entries = [
            UsageStats.Entry(date: now.addingTimeInterval(-60), text: "one two three", audioMillis: nil, app: "Slack"),
            UsageStats.Entry(date: now.addingTimeInterval(-day), text: "four", audioMillis: nil, app: "Mail"),
            UsageStats.Entry(date: now.addingTimeInterval(-2 * day), text: "five six", audioMillis: nil, app: "Slack"),
            UsageStats.Entry(date: now.addingTimeInterval(-4 * day), text: "gap day", audioMillis: nil),
        ]
        let perDay = UsageStats.wordsPerDay(entries, now: now, calendar: cal)
        #expect(perDay.map(\.words) == [0, 0, 2, 0, 2, 1, 3])
        #expect(perDay.last?.day == cal.startOfDay(for: now))
        #expect(UsageStats.streak(entries, now: now, calendar: cal) == 3)
        // Nothing today yet: the streak still counts back from yesterday.
        #expect(UsageStats.streak(Array(entries.dropFirst()), now: now, calendar: cal) == 2)
        #expect(UsageStats.streak([], now: now, calendar: cal) == 0)
        #expect(UsageStats.topApps(entries, now: now) == [.init(app: "Slack", percent: 83), .init(app: "Mail", percent: 17)])
    }

    /// The week's total, its chart and the top apps count the same calendar days.
    @Test func weekTotalMatchesTheChart() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_000_000)  // 13:46 UTC
        let day: TimeInterval = 24 * 3600
        let first = cal.startOfDay(for: now).addingTimeInterval(-6 * day)
        let entries = [
            UsageStats.Entry(date: now, text: "today", audioMillis: nil, app: "Slack"),
            UsageStats.Entry(date: first, text: "first day", audioMillis: nil, app: "Slack"),
            // Under 168 hours ago, but on the day before the chart's first bar.
            UsageStats.Entry(date: first.addingTimeInterval(-60), text: "the day before that", audioMillis: nil, app: "Mail"),
        ]
        let chart = UsageStats.wordsPerDay(entries, now: now, calendar: cal).reduce(0) { $0 + $1.words }
        #expect(chart == 3)
        #expect(UsageStats.lastSevenDays(entries, now: now, calendar: cal).words == chart)
        #expect(UsageStats.topApps(entries, now: now, calendar: cal) == [.init(app: "Slack", percent: 100)])
    }

    /// In Santiago the clocks changed at midnight: 7 September 2025 starts at 1:00.
    @Test func weekSurvivesAClockChangeAtMidnight() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/Santiago")!
        func at(_ day: Int, _ hour: Int, _ minute: Int) -> Date {
            cal.date(from: DateComponents(year: 2025, month: 9, day: day, hour: hour, minute: minute))!
        }
        let now = at(7, 12, 0)
        let entries = (1...7).map { UsageStats.Entry(date: at($0, $0 == 7 ? 9 : 0, 30), text: "one two", audioMillis: nil, app: "Slack") }
        #expect(UsageStats.lastSevenDays(entries, now: now, calendar: cal).words == 14)
        #expect(UsageStats.wordsPerDay(entries, now: now, calendar: cal).map(\.words) == Array(repeating: 2, count: 7))
        #expect(UsageStats.streak(entries, now: now, calendar: cal) == 7)
    }

    @Test func savedTimeSaysWhatItKnows() {
        #expect(UsageStats(words: 6, speakingMinutes: 0, timedWords: 0).savedText == "—")      // no length known
        #expect(UsageStats(words: 6, speakingMinutes: 0.03).savedText == "<1 min")
        #expect(UsageStats(words: 6, speakingMinutes: 1).savedText == "0 min")                 // slower than typing
        #expect(UsageStats(words: 900, speakingMinutes: 6).savedText == "14 min")
    }

    @Test func personalBests() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_000_000)
        let ten = Array(repeating: "word", count: 10).joined(separator: " ")
        let b = UsageStats.bests([
            UsageStats.Entry(date: now, text: ten, audioMillis: 4000),               // 150 wpm
            UsageStats.Entry(date: now.addingTimeInterval(-60), text: "yes", audioMillis: 200), // too short to count for pace
            UsageStats.Entry(date: now.addingTimeInterval(-86_400), text: ten + " " + ten, audioMillis: nil),
        ], calendar: cal)
        #expect(b.fastestWPM == 150)
        #expect(b.longestWords == 20)
        #expect(b.bestDay == .init(day: cal.startOfDay(for: now.addingTimeInterval(-86_400)), words: 20))
        #expect(UsageStats.bests([]).bestDay == nil)
    }

    @Test func statsWithNothingTimed() {
        let s = UsageStats.lastSevenDays([UsageStats.Entry(date: Date(), text: "hello there", audioMillis: nil)])
        #expect(s.words == 2 && s.wordsPerMinute == 0 && s.minutesSaved == 0)
    }
}
