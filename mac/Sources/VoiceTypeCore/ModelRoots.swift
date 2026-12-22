import Foundation

/// Keep only the roots. Resolve again on each load, including after an import or reset.
public struct ModelRoots: Sendable {
    public let user: URL
    public let bundle: URL?

    public init(user: URL, bundle: URL? = nil) {
        self.user = user
        self.bundle = bundle
    }

    public func dir(_ slot: ModelSlot) -> URL { user.appendingPathComponent(slot.rawValue, isDirectory: true) }

    private func resolve<T>(_ slot: ModelSlot, _ find: (URL) -> T?) -> T? {
        find(dir(slot)) ?? bundle.flatMap { find($0.appendingPathComponent(slot.rawValue)) }
    }

    public var vad: URL? { resolve(.vad, ModelLayout.vad) }
    public var moonshine: SpeechFiles? { resolve(.moonshine, ModelLayout.moonshine) }
    public var whisperCpp: URL? { resolve(.whisper) { ModelLayout.whisperCpp($0, checkSize: true) } }
    public var whisperONNX: SpeechFiles? { resolve(.whisper, ModelLayout.whisper) }
    public var bundledWhisper: URL? { bundle.flatMap { ModelLayout.whisperCpp($0.appendingPathComponent("whisper"), checkSize: true) } }

    public func isReady(_ slot: ModelSlot) -> Bool {
        switch slot {
        case .vad: return vad != nil
        case .moonshine: return moonshine != nil
        case .whisper: return whisperCpp != nil || whisperONNX != nil
        }
    }

    /// Report only files used by the selected engine, never a broken override or the seed marker.
    public func files(_ slot: ModelSlot) -> [URL] {
        if slot == .vad { return vad.map { [$0] } ?? [] }
        if slot == .whisper, let file = whisperCpp { return [file] }
        guard let speech = slot == .moonshine ? moonshine : whisperONNX else { return [] }
        let paths: [String]
        switch speech.kind {
        case let .moonshineV1(p, e, u, c): paths = [p, e, u, c]
        case let .moonshineV2(e, d), let .whisper(e, d): paths = [e, d]
        }
        return (paths + [speech.tokens]).map { URL(fileURLWithPath: $0) }
    }

    /// A mounted disk image or App Translocation. A writable volume under /Volumes is a permanent
    /// external drive, where an installed copy is as good as in Applications.
    public static func temporaryLocation(_ path: String, volumeIsReadOnly: (String) -> Bool = volumeIsReadOnly) -> Bool {
        path.contains("/AppTranslocation/") || (path.hasPrefix("/Volumes/") && volumeIsReadOnly(path))
    }

    public static func volumeIsReadOnly(_ path: String) -> Bool {
        (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
    }

    // File identity and modification time also protect manual replacements of the same name and size.
    private struct Seed: Codable, Equatable {
        let filename: String
        let bytes: Int
        let inode: UInt64
        let modified: TimeInterval
        let build: String

        init(_ file: URL, as name: String? = nil, build: String) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? Int, let number = attributes[.systemFileNumber] as? UInt64,
                  let date = attributes[.modificationDate] as? Date else { throw CocoaError(.fileReadUnknown) }
            filename = name ?? file.lastPathComponent
            bytes = size
            inode = number
            modified = date.timeIntervalSinceReferenceDate
            self.build = build
        }
    }

    private var marker: URL { dir(.whisper).appendingPathComponent(".seeded-from-bundle") }
    private func matchingSeed(_ file: URL) -> Seed? {
        guard let data = try? Data(contentsOf: marker), let seeds = try? JSONDecoder().decode([Seed].self, from: data) else { return nil }
        return seeds.first { $0 == (try? Seed(file, build: $0.build)) }
    }

    public func isBuiltIn(_ slot: ModelSlot) -> Bool {
        guard let bundle, let file = files(slot).first else { return false }
        if file.resolvingSymlinksInPath().path.hasPrefix(bundle.resolvingSymlinksInPath().path + "/") { return true }
        return slot == .whisper && bundledWhisper != nil && matchingSeed(file) != nil
    }

    public func clearSeed() throws {
        if FileManager.default.fileExists(atPath: marker.path) { try FileManager.default.removeItem(at: marker) }
    }

    /// A clone on the same APFS volume. Never replace a user model, even after a failed marker write.
    /// Safe to interrupt at any step: a model that was there stays usable (Lite has no other), and the
    /// next launch of the full app starts over. `publish` puts the finished copy in place in one step.
    public func seedWhisper(build: String, bundlePath: String, volumeIsReadOnly: (String) -> Bool = volumeIsReadOnly,
                            publish: (URL, URL) throws -> Void = ModelRoots.rename) throws {
        let fm = FileManager.default
        guard !Self.temporaryLocation(bundlePath, volumeIsReadOnly: volumeIsReadOnly), fm.isWritableFile(atPath: user.path), let source = bundledWhisper else { return }
        let folder = dir(.whisper)
        let target = folder.appendingPathComponent(source.lastPathComponent)
        let existing = ModelLayout.files(folder).filter { ModelLayout.accepts(.whisper, $0.lastPathComponent) }
        let seeds = existing.compactMap(matchingSeed)
        guard seeds.count == existing.count, !seeds.contains(where: { $0.build == build }) else { return }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        // One fixed name, so a copy that a quit cut short is replaced, not left behind.
        let staged = folder.appendingPathComponent(".seeding")
        if fm.fileExists(atPath: staged.path) { try fm.removeItem(at: staged) }
        do { try fm.copyItem(at: source, to: staged) } catch {
            try? fm.removeItem(at: staged)
            throw error
        }
        // The marker first, for the old and the new model (a rename keeps a file's identity): whichever
        // is there after a quit is known as built in. A model without a marker counts as the user's own.
        try JSONEncoder().encode([Seed(staged, as: target.lastPathComponent, build: build)] + seeds).write(to: marker, options: .atomic)
        try publish(staged, target)
        for old in existing where old.lastPathComponent != target.lastPathComponent { try fm.removeItem(at: old) }
    }

    /// Replaces the target if there is one, in one step: at no moment is there no file.
    public static func rename(_ file: URL, to target: URL) throws {
        guard Darwin.rename(file.path, target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Stage alongside the destination. A failed copy must not destroy the installed model.
    public static func replace(_ target: URL, with source: URL) throws {
        let fm = FileManager.default
        let temp = target.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)")
        try fm.copyItem(at: source, to: temp)
        defer { try? fm.removeItem(at: temp) }
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: temp, options: .usingNewMetadataOnly)
        } else {
            try fm.moveItem(at: temp, to: target)
        }
    }

    public func useBuiltInModel() throws {
        guard bundledWhisper != nil else { return }
        try clearSeed()
        for file in ModelLayout.files(dir(.whisper)) where ModelLayout.accepts(.whisper, file.lastPathComponent) {
            try FileManager.default.removeItem(at: file)
        }
    }
}
