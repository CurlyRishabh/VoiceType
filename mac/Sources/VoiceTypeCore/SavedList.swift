import Foundation

/// A list kept in one JSON file: History and the scratchpad. A file that doesn't read is never saved
/// over: it is moved aside, and goes back into the list once it reads.
public final class SavedList<Item: Codable & Identifiable> {
    private let file: URL
    private let newest: KeyPath<Item, Date>
    private let options: Data.WritingOptions
    private let log: (String) -> Void
    /// What is there could be neither read nor set aside.
    private var readOnly = false
    /// Copies whose entries are in the list again: deleted once it is saved with them.
    private var putBack: [URL] = []

    /// `options`: with complete file protection macOS opens the file only while the Mac is unlocked.
    public init(file: URL, newest: KeyPath<Item, Date>, options: Data.WritingOptions = .completeFileProtection,
                log: @escaping (String) -> Void) {
        self.file = file
        self.newest = newest
        self.options = options
        self.log = log
    }

    private var name: String { file.deletingPathExtension().lastPathComponent }

    /// What is saved, newest first. Call it while the file can be opened.
    public func load() -> [Item] {
        var items: [Item] = [], changed = false
        if FileManager.default.fileExists(atPath: file.path) {
            if let (saved, dropped) = read(file) {
                items = saved
                if dropped > 0 { // the original stays beside it, before the readable ones are saved over it
                    aside("\(dropped) unreadable entr\(dropped == 1 ? "y" : "ies") skipped", FileManager.default.copyItem)
                    changed = true
                }
            } else {
                aside("couldn't be read", FileManager.default.moveItem)
            }
        }
        // Up to 1.7 a start on a locked Mac set a good file aside: those are whole, a damaged one isn't.
        let whole = copies().compactMap { copy in read(copy).flatMap { $0.dropped == 0 ? (copy, $0.items) : nil } }
        items = Self.merged(items + whole.flatMap(\.1), newest: newest)
        putBack = whole.map(\.0)
        for (copy, back) in whole { log("\(name): \(back.count) entries put back from \(copy.lastPathComponent)") }
        guard changed || !whole.isEmpty, !readOnly else { return items }
        do { try save(items) } catch { log("\(name): couldn't save (\(error.localizedDescription))") }
        return items
    }

    public func save(_ items: [Item]) throws {
        guard !readOnly else { throw CocoaError(.fileWriteNoPermission) }
        try JSONEncoder().encode(items).write(to: file, options: options.union(.atomic))
        putBack.removeAll { (try? FileManager.default.removeItem(at: $0)) != nil }
    }

    /// Deletes the file and what was set aside.
    public func clear() {
        for url in copies() + [file] { try? FileManager.default.removeItem(at: url) }
        if !FileManager.default.fileExists(atPath: file.path) { readOnly = false }
    }

    /// Newest first, each entry once (the newest of it).
    static func merged(_ items: [Item], newest: KeyPath<Item, Date>) -> [Item] {
        var seen = Set<Item.ID>()
        return items.sorted { $0[keyPath: newest] > $1[keyPath: newest] }.filter { seen.insert($0.id).inserted }
    }

    private func read(_ url: URL) -> (items: [Item], dropped: Int)? {
        (try? Data(contentsOf: url)).flatMap { SafeJSON.decodeArray(Item.self, from: $0) }
    }

    private func copies() -> [URL] {
        let folder = (try? FileManager.default.contentsOfDirectory(at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
        return folder.filter { $0.lastPathComponent.hasPrefix("\(name)-unreadable-") && $0.pathExtension == file.pathExtension }
    }

    private func aside(_ why: String, _ put: (URL, URL) throws -> Void) {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let copy = file.deletingLastPathComponent().appendingPathComponent("\(name)-unreadable-\(stamp).\(file.pathExtension)")
        do {
            try put(file, copy)
            log("\(name): \(why); the original is \(copy.lastPathComponent)")
        } catch {
            readOnly = true
            log("\(name): \(why) and couldn't be set aside (\(error.localizedDescription)); not saving over it")
        }
    }
}
