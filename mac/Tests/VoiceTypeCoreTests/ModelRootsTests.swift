import Foundation
import Testing
@testable import VoiceTypeCore

struct ModelRootsTests {
    private let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    private func canonical(_ file: URL?) -> String? { file?.resolvingSymlinksInPath().path }
    private var user: URL { base.appendingPathComponent("user") }
    private var bundle: URL { base.appendingPathComponent("bundle") }
    private var roots: ModelRoots { ModelRoots(user: user, bundle: bundle) }

    @discardableResult private func write(_ root: URL, _ path: String, _ text: String = "x") throws -> URL {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file, options: .atomic)
        return file
    }

    @Test func liveResolutionAndReset() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let models = roots
        let builtIn = try write(bundle, "whisper/ggml-default.bin")
        try write(user, "whisper/.seeded-from-bundle")
        try write(user, "whisper/.ggml-turbo.bin")
        try write(user, "whisper/.encoder.onnx")
        try write(user, "whisper/decoder.onnx")
        try write(user, "whisper/tokens.txt")
        try write(user, "whisper/" + KnownModels.recommended.fileName)
        let explicit = ModelRoots(user: user)
        #expect(!explicit.isReady(.whisper))
        #expect(models.files(.whisper).map { canonical($0) } == [canonical(builtIn)])
        try write(user, "whisper/encoder.onnx")
        #expect(explicit.isReady(.whisper))
        #expect(canonical(models.whisperCpp) == canonical(builtIn))
        let custom = try write(user, "whisper/ggml-custom.bin")
        #expect(canonical(models.whisperCpp) == canonical(custom))
        #expect(!models.isBuiltIn(.whisper))
        try models.useBuiltInModel()
        #expect(canonical(models.whisperCpp) == canonical(builtIn))
        #expect(models.isBuiltIn(.whisper))
        #expect(!FileManager.default.fileExists(atPath: models.dir(.whisper).appendingPathComponent(".seeded-from-bundle").path))
    }

    @Test func slotsDoNotMixRoots() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try write(user, "vad/.bad.onnx")
        try write(bundle, "vad/vad.onnx")
        try write(bundle, "moonshine/encoder_model.ort")
        try write(bundle, "moonshine/decoder_model_merged.ort")
        try write(user, "moonshine/tokens.txt")
        #expect(!roots.isReady(.moonshine))
        try write(bundle, "moonshine/tokens.txt")
        #expect(roots.isBuiltIn(.moonshine))
        #expect(roots.isBuiltIn(.vad))
        let vad = try write(user, "vad/custom.onnx")
        #expect(canonical(roots.vad) == canonical(vad))
        try write(user, "moonshine/encoder_model.ort")
        try write(user, "moonshine/decoder_model_merged.ort")
        #expect(!roots.isBuiltIn(.moonshine))
    }

    @Test func seedOnceUpdateAndProtectManualReplacement() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let path = "whisper/ggml-default.bin"
        try write(bundle, path, "one")
        try write(user, "whisper/.hidden.bin")
        let target = user.appendingPathComponent(path)
        let lite = ModelRoots(user: user)
        for location in ["/Volumes/VoiceType/VoiceType.app", "/private/tmp/AppTranslocation/uuid/VoiceType.app"] {
            try roots.seedWhisper(build: "1", bundlePath: location, volumeIsReadOnly: { _ in true }) // a mounted disk image
            #expect(!lite.isReady(.whisper))
        }
        func seed(_ build: String) throws { try roots.seedWhisper(build: build, bundlePath: "/Applications/VoiceType.app") }
        try seed("1")
        #expect(canonical(lite.whisperCpp) == canonical(target))
        #expect(roots.isBuiltIn(.whisper))
        #expect(roots.files(.whisper).map { canonical($0) } == [canonical(target)])
        try write(bundle, path, "two")
        try seed("1")
        #expect(try String(contentsOf: target, encoding: .utf8) == "one")
        try seed("2")
        #expect(try String(contentsOf: target, encoding: .utf8) == "two")
        #expect(roots.isBuiltIn(.whisper))
        try write(user, path, "own")
        try seed("3")
        #expect(try String(contentsOf: target, encoding: .utf8) == "own")
        #expect(!roots.isBuiltIn(.whisper))
        try roots.clearSeed()
        try seed("4")
        #expect(try String(contentsOf: target, encoding: .utf8) == "own")
    }

    @Test func seedReplacesRenamedBundledModelOnly() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
        let oldBundle = try write(bundle, "whisper/ggml-v1.bin", "v1")
        let oldUser = user.appendingPathComponent("whisper/ggml-v1.bin")
        try roots.seedWhisper(build: "1", bundlePath: "/Applications/VoiceType.app")
        #expect(try String(contentsOf: oldUser, encoding: .utf8) == "v1")
        try FileManager.default.removeItem(at: oldBundle)
        try write(bundle, "whisper/ggml-v2.bin", "v2")
        try roots.seedWhisper(build: "2", bundlePath: "/Applications/VoiceType.app")
        let newUser = user.appendingPathComponent("whisper/ggml-v2.bin")
        #expect(!FileManager.default.fileExists(atPath: oldUser.path))
        #expect(try String(contentsOf: newUser, encoding: .utf8) == "v2")
        #expect(roots.isBuiltIn(.whisper))
        try write(user, "whisper/ggml-v2.bin", "custom")
        try FileManager.default.removeItem(at: bundle.appendingPathComponent("whisper/ggml-v2.bin"))
        try write(bundle, "whisper/ggml-v3.bin", "v3")
        try roots.seedWhisper(build: "3", bundlePath: "/Applications/VoiceType.app")
        #expect(try String(contentsOf: newUser, encoding: .utf8) == "custom")
        #expect(!FileManager.default.fileExists(atPath: user.appendingPathComponent("whisper/ggml-v3.bin").path))
    }

    /// Every point where a quit or crash can stop the seeding: the next launch ends with one model, known
    /// as built in, and nothing left over.
    @Test func interruptedSeedStartsOver() throws {
        let file = "whisper/ggml-default.bin", staged = "whisper/.seeding"
        func seed(_ build: String) throws { try roots.seedWhisper(build: build, bundlePath: "/Applications/VoiceType.app") }
        func check(_ text: String, _ comment: Comment) throws {
            #expect(try String(contentsOf: user.appendingPathComponent(file), encoding: .utf8) == text, comment)
            #expect(roots.isBuiltIn(.whisper), comment)
            #expect(!FileManager.default.fileExists(atPath: user.appendingPathComponent(staged).path), comment)
        }
        defer { try? FileManager.default.removeItem(at: base) }
        try write(bundle, file, "one")
        try write(user, staged, "half a cop")
        #expect(!ModelRoots(user: user).isReady(.whisper)) // the unfinished copy is never used
        try seed("1")
        try check("one", "stopped while copying")

        try FileManager.default.moveItem(at: user.appendingPathComponent(file), to: user.appendingPathComponent(staged))
        #expect(roots.isReady(.whisper)) // the bundled model meanwhile
        try seed("1")
        try check("one", "stopped after the marker, before the model")

        try write(bundle, file, "two")
        struct Quit: Error {}
        #expect(throws: Quit.self) {
            try roots.seedWhisper(build: "2", bundlePath: "/Applications/VoiceType.app", publish: { _, _ in throw Quit() })
        }
        let lite = ModelRoots(user: user) // has no model of its own
        #expect(try String(contentsOf: #require(lite.whisperCpp), encoding: .utf8) == "one", "an update stopped before the swap")
        try seed("2")
        try check("two", "the update after that")
        try write(bundle, file, "three")
        try seed("3")
        try check("three", "and later updates still arrive")
    }

    /// A full disk: the copy fails, the installed model stays.
    @Test func failedCopyKeepsTheInstalledModel() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let file = "whisper/ggml-default.bin"
        let source = try write(bundle, file, "one")
        try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
        try roots.seedWhisper(build: "1", bundlePath: "/Applications/VoiceType.app")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: source.path)
        #expect(throws: (any Error).self) { try roots.seedWhisper(build: "2", bundlePath: "/Applications/VoiceType.app") }
        #expect(try String(contentsOf: user.appendingPathComponent(file), encoding: .utf8) == "one")
        #expect(!FileManager.default.fileExists(atPath: user.appendingPathComponent("whisper/.seeding").path))
    }

    @Test func temporaryInstallLocations() {
        let readOnly: (String) -> Bool = { _ in true }, writable: (String) -> Bool = { _ in false }
        // A mounted disk image is read-only; an external drive under /Volumes is not.
        #expect(ModelRoots.temporaryLocation("/Volumes/VoiceType/VoiceType.app", volumeIsReadOnly: readOnly))
        #expect(!ModelRoots.temporaryLocation("/Volumes/External SSD/Applications/VoiceType.app", volumeIsReadOnly: writable))
        for check in [readOnly, writable] {
            #expect(ModelRoots.temporaryLocation("/private/var/folders/x/AppTranslocation/abc/d/VoiceType.app", volumeIsReadOnly: check))
            #expect(!ModelRoots.temporaryLocation("/Applications/VoiceType.app", volumeIsReadOnly: check))
            #expect(!ModelRoots.temporaryLocation("/Users/test/Applications/VoiceType.app", volumeIsReadOnly: check))
        }
        // The real check: this test's own folder is on a writable volume.
        #expect(!ModelRoots.volumeIsReadOnly(FileManager.default.temporaryDirectory.path))
    }
}
