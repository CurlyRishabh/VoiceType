import Foundation
import Testing
@testable import VoiceTypeCore

@Suite struct SavedListTests {
    struct Row: Codable, Identifiable, Equatable { let id: Int; let at: Date; var text = "" }

    let folder: URL
    var file: URL { folder.appendingPathComponent("history.json") }
    var names: [String] { (try? FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()) ?? [] }

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("SavedListTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    // No protection here: these tests also run while the Mac is locked.
    func list() -> SavedList<Row> { SavedList(file: file, newest: \.at, options: [], log: { _ in }) }
    func row(_ id: Int, _ text: String = "") -> Row { Row(id: id, at: Date(timeIntervalSince1970: Double(id)), text: text) }
    func write(_ rows: [Row], _ name: String) throws { try JSONEncoder().encode(rows).write(to: folder.appendingPathComponent(name)) }

    @Test func aFileThatCannotBeOpenedComesBackOnceItCan() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try list().save([row(2), row(1)])
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        let shut = list()
        #expect(shut.load().isEmpty)
        try shut.save([row(3)])
        let copy = try #require(names.first { $0.hasPrefix("history-unreadable-") })
        #expect(list().load() == [row(3)]) // still shut: left alone
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: folder.appendingPathComponent(copy).path)
        #expect(list().load() == [row(3), row(2), row(1)])
        #expect(names == ["history.json"])
        #expect(list().load() == [row(3), row(2), row(1)])
    }

    @Test func severalCopiesEachEntryOnceNewestFirst() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try write([row(5), row(2)], "history.json")
        try write([row(2), row(1)], "history-unreadable-a.json")
        try write([row(4), row(3)], "history-unreadable-b.json")
        try write([row(9)], "scratchpad-unreadable-a.json")
        #expect(list().load().map(\.id) == [5, 4, 3, 2, 1])
        #expect(names == ["history.json", "scratchpad-unreadable-a.json"])
    }

    @Test func aDeletedEntryStaysDeletedWhenTheFirstSaveFailed() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try write([row(3)], "history.json")
        try write([row(2), row(1)], "history-unreadable-a.json")
        let l = list()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        #expect(l.load().map(\.id) == [3, 2, 1])
        #expect(names.count == 2)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try l.save([row(3), row(1)])
        #expect(names == ["history.json"])
        #expect(list().load().map(\.id) == [3, 1])
    }

    @Test func damagedFileAndSkippedEntriesStayAside() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(#"[{"id":1,"at":1,"text":"a"},{"id":2,"te"#.utf8).write(to: file)
        #expect(list().load().isEmpty)
        #expect(names.count == 1 && names[0].hasPrefix("history-unreadable-"))
        try FileManager.default.removeItem(at: folder.appendingPathComponent(names[0]))

        try Data(#"[{"id":1,"at":1,"text":"a"},{"id":"x"}]"#.utf8).write(to: file)
        #expect(list().load().map(\.id) == [1])
        #expect(names.count == 2)
        #expect(list().load().map(\.id) == [1])
        #expect(names.count == 2) // not copied again
    }

    @Test func clearDeletesTheCopiesToo() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try write([row(1)], "history.json")
        try write([row(2)], "history-unreadable-a.json")
        list().clear()
        #expect(names.isEmpty && list().load().isEmpty)
    }

    @Test func theNewestOfOneEntryWins() {
        let old = Row(id: 1, at: .init(timeIntervalSince1970: 1), text: "old"), new = Row(id: 1, at: .init(timeIntervalSince1970: 2), text: "new")
        #expect(SavedList<Row>.merged([old, new], newest: \.at) == [new])
    }
}
