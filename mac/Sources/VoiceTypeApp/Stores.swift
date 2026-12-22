import AppKit
import CryptoKit
import Foundation
import VoiceTypeCore

/// UserDefaults keys (stored inside the app's sandbox container; never synced or backed up by the app).
enum Key {
    static let language = "language"            // en | hi | auto
    static let englishEngine = "engine"         // fast_english | hindi_english
    static let script = "script"                // latin | devanagari
    static let translate = "translate_to_english" // type Hindi speech as English
    static let fillers = "rule_fillers", corrections = "rule_corrections", commands = "rule_commands"
    static let capitalize = "rule_capitalize", finalPunct = "rule_final_punct"
    static let polish = "polish_enabled"
    static let history = "history_enabled", keepRecordings = "keep_recordings"
    static let dictionary = "dictionary"
    static let snippets = "snippets"            // JSON [Snippet]; absent = the starter ones
    static let unlearned = "unlearned_fixes"     // learned fixes you undid or deleted: never learned again
    static let sounds = "sounds_enabled"         // start/stop cues
    static let trigger = "trigger"              // fn | right_option | option_space
    static let handsFreeShortcut = "hands_free_shortcut" // ⇧⌥ Space toggles hands-free (off by default: double-tap the key)
    static let flowBarIdle = "flow_bar_idle"    // show the idle sliver (off unless turned on in Advanced)
    static let firstRunDone = "onboarding_done" // the name 1.5 saved: a finished setup stays finished
    static let lostPermissionShown = "lost_permission_shown" // the build whose card said that an update lost a permission
    static let meetingShortcut = "meeting_shortcut"          // ⌃⌥R starts and stops a meeting recording (off by default: apps use it)
    static let meetingMaxMinutes = "meeting_max_minutes"     // 30 | 60 | 120 | 180
    static let meetingAudioDays = "meeting_audio_days"       // AudioRetention: 0 delete now, N days, -1 keep
    static let meetingCallDetection = "meeting_call_detection" // off | ask | auto
    static let meetingLanguage = "meeting_language"           // en | hi | auto (English + Hindi: Hinglish in Latin script)
    static let meetingSpeakers = "meeting_speakers"           // tell the other people on a call apart by voice
    static let meetingRememberVoices = "meeting_remember_voices" // name speakers from voices named before (prints stay on this Mac)
    static let meetingScreenNames = "meeting_screen_names"   // read who is speaking from the Teams / Slack window
    static let learnCorrections = "learn_corrections"         // add words you fix after dictating to the Dictionary
    static let screenNames = "screen_names"                   // names on screen as spelling hints for the speech model
    static let muteSpeakers = "mute_speakers_while_dictating" // silence the speakers while you dictate
    static let muteCallMic = "mute_call_mic_while_dictating"  // press the call app's mute button while you dictate
    static let meetingHideFromCapture = "meeting_hide_from_capture" // flow bar + windows hidden from screen sharing while recording
    static let meetingEchoFilter = "meeting_echo_filter"     // drop my mic's echo of the others (no headphones)
    static let meetingConsentShown = "meeting_consent_shown"
    static let systemAudioState = "system_audio_state"       // what the last meeting's system audio did: ok | silent | unavailable
    static func style(_ c: AppCategory) -> String { "style_\(c.rawValue)" }
}

enum AppSettings {
    static let d = UserDefaults.standard

    static func registerDefaults() {
        d.removeObject(forKey: "onboarding_step") // 1.5's setup wizard kept its page here; nothing reads it
        d.register(defaults: [
            Key.language: "en", Key.translate: false, Key.englishEngine: EngineKind.hindiEnglish.rawValue, Key.script: "latin",
            Key.fillers: true, Key.corrections: true, Key.commands: true,
            Key.capitalize: true, Key.finalPunct: true, Key.polish: true,
            Key.history: true, Key.keepRecordings: false,
            Key.trigger: "fn", Key.flowBarIdle: false, Key.handsFreeShortcut: false, Key.sounds: true, Key.firstRunDone: false,
            Key.meetingShortcut: false, Key.meetingMaxMinutes: MeetingLimit.defaultMinutes, Key.meetingCallDetection: "ask", Key.meetingLanguage: "auto", Key.learnCorrections: true, Key.screenNames: true, Key.muteSpeakers: false, Key.muteCallMic: false, Key.meetingSpeakers: true, Key.meetingRememberVoices: true, Key.meetingScreenNames: true,
            Key.meetingHideFromCapture: true, Key.meetingEchoFilter: true, Key.meetingConsentShown: false,
            Key.style(.messages): StyleChoice.casual.rawValue, Key.style(.email): StyleChoice.formal.rawValue,
            Key.style(.notes): StyleChoice.notes.rawValue, Key.style(.other): StyleChoice.off.rawValue,
        ])
    }

    static func styleChoice(_ c: AppCategory) -> StyleChoice {
        StyleChoice(rawValue: d.string(forKey: Key.style(c)) ?? "") ?? AppStyleMap.defaultChoice(c)
    }

    static var engineSpec: EngineSpec {
        let language = d.string(forKey: Key.language) ?? "en"
        return translatingSpec(language, translate: d.bool(forKey: Key.translate)) ?? {
            switch language {
            case "hi": return EngineSpec(kind: .hindiEnglish, language: "hi")
            case "auto": return EngineSpec(kind: .hindiEnglish, language: "")
            default: return EngineSpec(kind: EngineKind(rawValue: d.string(forKey: Key.englishEngine) ?? "") ?? .hindiEnglish, language: "en")
            }
        }()
    }

    /// Translate to English = Whisper told the speech is English: it then writes English for Hindi
    /// speech too. (Whisper's own translate task does nothing on large-v3-turbo, which was never
    /// trained for it; Apple's on-device model translated better but refused harmless sentences.)
    /// nil when there is nothing to translate (English only, or the switch is off).
    static func translatingSpec(_ language: String, translate: Bool) -> EngineSpec? {
        translate && language != "en" ? EngineSpec(kind: .hindiEnglish, language: "en", translating: true) : nil
    }

    /// The configured engine, but for English falls back to whichever model is actually imported
    /// (Whisper is the default; someone with only Moonshine still gets a working setup).
    static func engineSpec(_ models: ModelStore) -> EngineSpec {
        var s = engineSpec
        guard s.language == "en" else { return s }
        if s.kind == .hindiEnglish, !models.isReady(.whisper), models.isReady(.moonshine) { s.kind = .fastEnglish }
        if s.kind == .fastEnglish, !models.isReady(.moonshine), models.isReady(.whisper) { s.kind = .hindiEnglish }
        return s
    }

    /// The meetings' own language setting (calls are often in Hindi and English even when you dictate in English).
    static var meetingLanguage: String { d.string(forKey: Key.meetingLanguage) ?? "auto" }

    /// "English + Hindi" meetings in Latin script are Hinglish: Whisper told the speech is English,
    /// with a Hinglish prompt (`WhisperPrompt.hinglish`). In Devanagari, Hindi is detected per chunk.
    static func meetingHinglish(_ language: String) -> Bool {
        language == "auto" && OutputScript(rawValue: d.string(forKey: Key.script) ?? "") ?? .latin == .latin
    }

    /// The engine for meetings: Whisper (whisper.cpp when imported) in the meeting language. Never
    /// "Translate to English": a meeting is transcribed as spoken. Only Moonshine imported: English
    /// meetings with chunk-level times (also for "English + Hindi", the default). nil when no model can do it.
    /// `language`: "en", "hi" or "auto"; nil = the meeting language setting.
    static func meetingSpec(_ models: ModelStore, language: String? = nil) -> EngineSpec? {
        let language = language ?? meetingLanguage
        if models.isReady(.whisper) {
            let spec = EngineSpec(kind: .hindiEnglish, language: language == "auto" ? "" : language)
            // The prompt needs whisper.cpp (sherpa-onnx Whisper takes none, and would translate).
            let cpp = Recognizers.whisperCppModel(spec, roots: models.roots) != nil
            return meetingHinglish(language) && cpp ? EngineSpec(kind: .hindiEnglish, language: "en") : spec
        }
        if language != "hi", models.isReady(.moonshine) { return EngineSpec(kind: .fastEnglish, language: "en") }
        return nil
    }

    /// Days meeting audio is kept (AudioRetention).
    static var meetingAudioDays: Int { d.object(forKey: Key.meetingAudioDays) as? Int ?? AudioRetention.defaultDays }

    static var meetingKeepsAudio: Bool { AudioRetention.keeps(meetingAudioDays) }

    static var dictionary: PersonalDictionary {
        get { PersonalDictionary.parse(d.string(forKey: Key.dictionary)) }
        set { d.set(newValue.serialize(), forKey: Key.dictionary) }
    }

    /// Spoken cues and the text they type. Until you change them: the starter ones (date, time).
    static var snippets: [Snippet] {
        get {
            guard let s = d.string(forKey: Key.snippets) else { return Snippet.defaults }
            return (try? JSONDecoder().decode([Snippet].self, from: Data(s.utf8))) ?? Snippet.defaults
        }
        set {
            let clean = SnippetSet(newValue).snippets
            if let data = try? JSONEncoder().encode(clean) { d.set(String(decoding: data, as: UTF8.self), forKey: Key.snippets) }
        }
    }

    /// Fixes learned from your edits that you then undid or deleted (like Wispr Flow, they aren't
    /// learned again; adding one by hand still works). The latest 500.
    static func isUnlearned(_ e: PersonalDictionary.Entry) -> Bool {
        (d.stringArray(forKey: Key.unlearned) ?? []).contains(unlearnedKey(e))
    }

    static func unlearn(_ entries: [PersonalDictionary.Entry]) {
        let keys = entries.map(unlearnedKey)
        let kept = (d.stringArray(forKey: Key.unlearned) ?? []).filter { !keys.contains($0) }
        d.set(Array((kept + keys).suffix(500)), forKey: Key.unlearned)
    }

    private static func unlearnedKey(_ e: PersonalDictionary.Entry) -> String { "\(e.from.lowercased())\t\(e.to.lowercased())" }

    /// `style` comes from the app being typed in (Styles screen); nil = instant rules only.
    static func cleanup(startsSentence: Bool, endsSentence: Bool, polishAvailable: Bool, style: PolishStyle?) -> CleanupSettings {
        var o = CleanupOptions()
        o.removeFillers = d.bool(forKey: Key.fillers)
        o.applySelfCorrections = d.bool(forKey: Key.corrections)
        o.applySpokenCommands = d.bool(forKey: Key.commands)
        o.autoCapitalize = d.bool(forKey: Key.capitalize)
        o.addFinalPunctuation = d.bool(forKey: Key.finalPunct) && endsSentence
        o.dictionary = dictionary
        o.snippets = SnippetSet(snippets)
        o.startsSentence = startsSentence
        var s = CleanupSettings()
        s.options = o
        s.script = OutputScript(rawValue: d.string(forKey: Key.script) ?? "") ?? .latin
        s.polishEnabled = d.bool(forKey: Key.polish) && polishAvailable && style != nil
        s.polishStyle = style ?? .casual
        return s
    }
}

/// Speech models, in ONE folder shared with Homebrew: `~/Library/Application Support/VoiceType/Models`
/// (see `SharedModels`). A model the `voicetype-model` cask installed is simply there; Import copies
/// into the same folder. Never seed or update a model from a mounted or translocated copy.
final class ModelStore {
    let roots: ModelRoots
    static var bundled: URL? { Bundle.main.resourceURL?.appendingPathComponent("models", isDirectory: true) }

    /// The real home folder: inside the sandbox, FileManager's home is the app's container.
    static var realHome: URL {
        if let dir = getpwuid(getuid())?.pointee.pw_dir { return URL(fileURLWithPath: String(cString: dir), isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// VoiceType's folder in the real home, the one place outside the container (`AppIdentity`).
    static var dataFolder: URL { AppIdentity.dataFolder(home: realHome, bundleID: Bundle.main.bundleIdentifier) }

    /// Where versions up to 1.0 kept models: inside the sandbox container.
    private static var legacyRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VoiceType/models", isDirectory: true)
    }

    init() {
        let fm = FileManager.default
        let shared = SharedModels.folder(in: Self.dataFolder)
        let legacy = Self.legacyRoot
        let root: URL
        try? fm.createDirectory(at: shared, withIntermediateDirectories: true)
        if fm.isWritableFile(atPath: shared.path) {
            if !SharedModels.isSameFolder(shared, legacy) { Self.moveModels(from: legacy, to: shared) }
            root = shared
        } else {
            // The shared folder isn't reachable (a build without its sandbox exception): old behaviour.
            NSLog("VoiceType: %@ not writable, keeping models in the app container", shared.path)
            try? fm.createDirectory(at: legacy, withIntermediateDirectories: true)
            root = legacy
        }
        roots = ModelRoots(user: root, bundle: Self.bundled)
        let whisper = roots.dir(.whisper)
        if let first = ModelLayout.whisperCpp(whisper), first != ModelLayout.whisperCpp(whisper, checkSize: true) {
            NSLog("VoiceType: ignoring incomplete user Whisper model")
        }
        // Keep multi-hundred-MB models out of Time Machine / backups.
        var r = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? r.setResourceValues(values)
    }

    /// The full app shares its model with later Lite updates and Homebrew. Not on the main thread: from
    /// another disk this copies 574 MB, and the bundled model already works meanwhile.
    func shareBundledModel() {
        guard roots.bundledWhisper != nil else { return }
        do { try roots.seedWhisper(build: Self.buildStamp, bundlePath: Bundle.main.bundlePath) }
        catch { NSLog("VoiceType: could not share the built-in speech model; using it from the app") }
    }

    /// Different for every build, also for two builds of one version.
    static let buildStamp: String = {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        let number = info?["CFBundleVersion"] as? String ?? ""
        let exe = try? Bundle.main.executableURL?.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return "\(version)-\(number)-\(exe?.fileSize ?? 0)-\(exe?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
    }()

    /// One-time move of models imported into the container (1.0) to the shared folder. Same disk, so
    /// it's a rename, not a copy. Files already in the shared folder win; leftovers are removed.
    private static func moveModels(from old: URL, to new: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: old.path) else { return }
        for slot in ModelSlot.allCases {
            let from = old.appendingPathComponent(slot.rawValue, isDirectory: true)
            let to = new.appendingPathComponent(slot.rawValue, isDirectory: true)
            let files = (try? fm.contentsOfDirectory(at: from, includingPropertiesForKeys: nil)) ?? []
            guard !files.isEmpty else { continue }
            try? fm.createDirectory(at: to, withIntermediateDirectories: true)
            for file in files where !file.hasDirectoryPath {
                let dest = to.appendingPathComponent(file.lastPathComponent)
                if fm.fileExists(atPath: dest.path) { try? fm.removeItem(at: file); continue }
                do { try fm.moveItem(at: file, to: dest) } catch {
                    NSLog("VoiceType: could not move %@: %@", file.lastPathComponent, error.localizedDescription)
                }
            }
        }
        // Drop the old folder once it's empty (anything that failed to move stays put).
        let leftovers = (fm.enumerator(at: old, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []).filter { !$0.hasDirectoryPath }
        if leftovers.isEmpty { try? fm.removeItem(at: old) }
    }

    func isReady(_ slot: ModelSlot) -> Bool { roots.isReady(slot) }
    var vadFile: URL? { roots.vad }
    func files(_ slot: ModelSlot) -> [URL] { roots.files(slot) }

    func size(_ slot: ModelSlot) -> Int64 {
        files(slot).reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    /// Imports what the user picked in the Open panel: a single model file (normally the downloaded
    /// `ggml-large-v3-turbo-q5_0.bin`) or a models folder. Returns a human-readable report.
    func importItem(_ url: URL) -> String {
        url.hasDirectoryPath ? importFolder(url) : importFile(url)
    }

    func importFile(_ file: URL) -> String {
        let name = file.lastPathComponent
        let slot: ModelSlot
        if ModelLayout.accepts(.whisper, name) && file.pathExtension.lowercased() == "bin" { slot = .whisper }
        else if name.lowercased().contains("vad") && file.pathExtension.lowercased() == "onnx" { slot = .vad }
        else { return "\(name) isn't a VoiceType model. Choose \(KnownModels.recommended.fileName) (or a models folder)." }
        if let problem = verify(file) { return problem }
        do { try install(file, in: slot) } catch { return "\(slot.title): \(error.localizedDescription)" }
        return "\(slot.title): \(isReady(slot) ? "Ready" : "incomplete")"
    }

    private func install(_ file: URL, in slot: ModelSlot) throws {
        let fm = FileManager.default
        let dest = roots.dir(slot)
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        let target = dest.appendingPathComponent(file.lastPathComponent)
        try ModelRoots.replace(target, with: file)
        guard slot == .whisper else { return }
        try roots.clearSeed()
        // Only remove old user binaries, never the resolved bundle fallback.
        if file.pathExtension.lowercased() == "bin" {
            for old in ModelLayout.files(dest) where old.pathExtension.lowercased() == "bin"
                && ModelLayout.accepts(slot, old.lastPathComponent) && old.lastPathComponent != target.lastPathComponent {
                try fm.removeItem(at: old)
            }
        }
    }

    /// Size + SHA-256 check for model files VoiceType knows by name.
    private func verify(_ file: URL) -> String? {
        let bytes = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        return KnownModels.problem(fileName: file.lastPathComponent.lowercased(), bytes: bytes) { Self.sha256(file) }
    }

    private static func sha256(_ file: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try? h.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Imports from a folder the user picked: either the whole `models` folder (with vad/, moonshine/,
    /// whisper/ inside) or a single model's folder. Returns a human-readable report.
    func importFolder(_ folder: URL) -> String {
        let fm = FileManager.default
        var report: [String] = []
        var sources: [(ModelSlot, URL)] = ModelSlot.allCases.compactMap { slot in
            let sub = folder.appendingPathComponent(slot.rawValue)
            return fm.fileExists(atPath: sub.path) ? (slot, sub) : nil
        }
        if sources.isEmpty {
            // A single model folder: guess the slot from its files.
            if ModelLayout.whisper(folder) != nil || ModelLayout.whisperCpp(folder) != nil { sources = [(.whisper, folder)] }
            else if ModelLayout.moonshine(folder) != nil { sources = [(.moonshine, folder)] }
            else if ModelLayout.vad(folder) != nil { sources = [(.vad, folder)] }
        }
        if sources.isEmpty { return "No model files found in \(folder.lastPathComponent). Pick the `models` folder (with vad/, moonshine/, whisper/ inside)." }
        for (slot, src) in sources {
            let items = ModelLayout.files(src)
            let preferred = ModelLayout.whisperCpp(src, checkSize: true) ?? ModelLayout.whisperCpp(src)
            var copied = 0
            for item in items where ModelLayout.accepts(slot, item.lastPathComponent) {
                if slot == .whisper, item.pathExtension.lowercased() == "bin", item != preferred { continue }
                if let problem = verify(item) { report.append(problem); continue }
                do { try install(item, in: slot); copied += 1 } catch { report.append("\(slot.title): \(error.localizedDescription)") }
            }
            report.append("\(slot.title): \(copied) file(s) — \(isReady(slot) ? "Ready" : "incomplete")")
        }
        return report.joined(separator: "\n")
    }
}

/// Local-only transcript history (JSON in the sandbox container).
final class HistoryStore: ObservableObject {
    struct Item: Codable, Identifiable, Hashable {
        var id = UUID()
        let date: Date
        let text: String
        let raw: String
        let engine: String
        let polished: Bool
        // Added with the redesign; optional so older history files still load.
        var app: String? = nil
        var style: String? = nil
        var audioMillis: Int? = nil
        var handsFree: Bool? = nil
    }

    @Published private(set) var items: [Item] = []
    private let file: URL
    private let maxItems = 500
    /// Saving failed (disk full…); told once until a save works again.
    private var saveFailed = false
    /// A history file that couldn't be read or set aside: never saved over this session.
    private var readOnly = false
    /// Saving History failed (the reason); shown to the user once.
    var onSaveFailed: ((String) -> Void)?

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("VoiceType")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        file = base.appendingPathComponent("history.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        // A damaged file used to load as empty and be saved over with the next dictation, losing it all.
        guard let data = try? Data(contentsOf: file) else { setAside("couldn't be read"); return }
        guard let (loaded, dropped) = SafeJSON.decodeArray(Item.self, from: data) else { setAside("isn't valid"); return }
        items = loaded
        if dropped > 0 {
            keepCopy("\(dropped) unreadable entr\(dropped == 1 ? "y" : "ies") skipped")
            if !readOnly { save() } // the readable entries, so the next launch doesn't copy it again
        }
    }

    /// Moves an unreadable history file out of the way (kept next to it), so saving starts afresh.
    private func setAside(_ why: String) {
        let copy = damagedCopyURL()
        do {
            try FileManager.default.moveItem(at: file, to: copy)
            Diagnostics.log("history: history.json \(why); moved to \(copy.lastPathComponent)")
        } catch {
            readOnly = true
            Diagnostics.log("history: history.json \(why) and couldn't be moved (\(error.localizedDescription)); not saving over it")
        }
    }

    /// Some entries were dropped: the original stays next to it before it's saved over.
    private func keepCopy(_ why: String) {
        let copy = damagedCopyURL()
        if (try? FileManager.default.copyItem(at: file, to: copy)) != nil {
            Diagnostics.log("history: \(why); original kept as \(copy.lastPathComponent)")
        } else {
            readOnly = true
            Diagnostics.log("history: \(why) and the original couldn't be copied; not saving over it")
        }
    }

    private func damagedCopyURL() -> URL {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        return file.deletingLastPathComponent().appendingPathComponent("history-unreadable-\(stamp).json")
    }

    func add(_ item: Item) {
        items.insert(item, at: 0)
        items = Array(items.prefix(maxItems))
        save()
    }

    func delete(_ item: Item) { items.removeAll { $0.id == item.id }; save() }

    func clearAll() {
        items = []
        try? FileManager.default.removeItem(at: file)
        if !FileManager.default.fileExists(atPath: file.path) { readOnly = false }
    }

    private func save() {
        guard !readOnly else {
            if !saveFailed { saveFailed = true; onSaveFailed?("history.json can’t be replaced") }
            return
        }
        do {
            try JSONEncoder().encode(items).write(to: file, options: [.atomic, .completeFileProtection])
            saveFailed = false
        } catch {
            Diagnostics.log("history: couldn't save (\(error.localizedDescription))")
            guard !saveFailed else { return }
            saveFailed = true
            onSaveFailed?(error.localizedDescription)
        }
    }
}
