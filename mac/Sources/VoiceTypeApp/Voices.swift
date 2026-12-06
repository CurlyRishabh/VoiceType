import Foundation
import VoiceTypeCore

/// The remembered voices (voices.json next to the meetings). Thread-safe; changes are saved at once.
/// Voice prints are personal data: they never leave this Mac, and Settings › Meetings forgets them.
final class VoiceStore: ObservableObject {
    static let shared = VoiceStore()

    private let lock = NSLock()
    private var lib: VoiceLibrary
    let file: URL

    /// For the Settings list (main thread).
    @Published private(set) var voices: [KnownVoice] = []

    /// VOICETYPE_VOICES: another file (headless tests).
    init(file: URL = ProcessInfo.processInfo.environment["VOICETYPE_VOICES"].map { URL(fileURLWithPath: $0) }
            ?? ModelStore.realHome.appendingPathComponent("Library/Application Support/VoiceType/voices.json")) {
        self.file = file
        lib = Self.load(file)
        voices = lib.voices
    }

    /// A file that doesn't read is moved aside (voices.json.unreadable-<time>), not written over.
    private static func load(_ file: URL) -> VoiceLibrary {
        guard FileManager.default.fileExists(atPath: file.path) else { return VoiceLibrary() }
        if let data = try? Data(contentsOf: file), let lib = try? JSONDecoder().decode(VoiceLibrary.self, from: data) { return lib }
        let aside = file.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))")
        try? FileManager.default.moveItem(at: file, to: aside)
        NSLog("VoiceType: voices.json could not be read; moved to %@", aside.lastPathComponent)
        return VoiceLibrary()
    }

    /// Reading every meeting folder: off the main thread.
    private static let files = DispatchQueue(label: "voice-files", qos: .utility)

    var library: VoiceLibrary { lock.lock(); defer { lock.unlock() }; return lib }

    func remember(name: String, vector: [Float], source: String) {
        change { $0.remember(name: name, vector: vector, source: source) }
    }

    func forget(source: String) { change { $0.forget(source: source) } }

    /// See `VoiceLibrary.detach`; only saves when the meeting had prints in the library.
    func detach(meeting info: MeetingInfo) {
        let prefix = MeetingVoiceFiles.source(info, voice: 0).dropLast() // "<start>#"
        guard library.voices.contains(where: { $0.prints.contains { $0.source.hasPrefix(prefix) } }) else { return }
        change { $0.detach(sourcePrefix: String(prefix), tag: "~\(Int(Date().timeIntervalSince1970))") }
    }

    /// Forgets a person, and removes their prints from the meetings they came from too (otherwise
    /// renaming that speaker again would bring the voice back).
    func forget(_ id: UUID) {
        let sources = Set(library.voices.first { $0.id == id }?.prints.map(\.source) ?? [])
        change { $0.forget(id: id) }
        Self.files.async { MeetingVoiceFiles.removePrints(in: MeetingStore.defaultRoot) { sources.contains($0) } }
    }

    func forgetAll() {
        change { $0.voices = [] }
        Self.removeMeetingPrints()
    }

    /// "Remember voices" turned off, or Forget all: no meeting keeps a voice print.
    static func removeMeetingPrints() {
        files.async { MeetingVoiceFiles.removeAllPrints(in: MeetingStore.defaultRoot) }
    }

    private func change(_ edit: (inout VoiceLibrary) -> Void) {
        lock.lock()
        edit(&lib)
        let snapshot = lib
        lock.unlock()
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
        } catch {
            NSLog("VoiceType: couldn't save voices: %@", error.localizedDescription)
        }
        let publish = { self.voices = snapshot.voices }
        if Thread.isMainThread { publish() } else { DispatchQueue.main.async(execute: publish) }
    }
}

/// Per-meeting files for naming speakers: voice prints (prints.json) and what the call app's screen
/// showed (screen.json). Both stay in the meeting folder; deleting the meeting deletes them.
enum MeetingVoiceFiles {
    static let printsName = "prints.json"
    static let screenName = "screen.json"

    /// Ties a remembered print to one speaker of one meeting (stable across folder renames).
    static func source(_ info: MeetingInfo, voice: Int) -> String {
        "\(Int(info.startedAt.timeIntervalSince1970))#\(voice)"
    }

    static func writePrints(_ prints: [Int: [Float]], to folder: URL) {
        let url = folder.appendingPathComponent(printsName)
        guard !prints.isEmpty else { try? FileManager.default.removeItem(at: url); return }
        let byKey = Dictionary(uniqueKeysWithValues: prints.map { (String($0.key), $0.value) })
        try? JSONEncoder().encode(byKey).write(to: url, options: .atomic)
    }

    static func readPrints(_ folder: URL) -> [Int: [Float]] {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(printsName)),
              let byKey = try? JSONDecoder().decode([String: [Float]].self, from: data) else { return [:] }
        return Dictionary(byKey.compactMap { k, v in Int(k).map { ($0, v) } }, uniquingKeysWith: { a, _ in a })
    }

    /// Drops the prints whose source matches, in every meeting folder under `root`.
    static func removePrints(in root: URL, where matches: (String) -> Bool) {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for f in folders where FileManager.default.fileExists(atPath: f.appendingPathComponent(printsName).path) {
            guard let info = MeetingFiles.readInfo(f) else { continue }
            let prints = readPrints(f)
            let kept = prints.filter { !matches(source(info, voice: $0.key)) }
            if kept.count != prints.count { writePrints(kept, to: f) }
        }
    }

    /// Every meeting's prints.json, also one whose files don't read.
    static func removeAllPrints(in root: URL) {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for f in folders { try? FileManager.default.removeItem(at: f.appendingPathComponent(printsName)) }
    }

    static func writeSightings(_ s: [ScreenSighting], to folder: URL) {
        guard !s.isEmpty else { return }
        try? JSONEncoder().encode(s).write(to: folder.appendingPathComponent(screenName), options: .atomic)
    }

    static func readSightings(_ folder: URL) -> [ScreenSighting] {
        (try? Data(contentsOf: folder.appendingPathComponent(screenName))).flatMap { try? JSONDecoder().decode([ScreenSighting].self, from: $0) } ?? []
    }
}
