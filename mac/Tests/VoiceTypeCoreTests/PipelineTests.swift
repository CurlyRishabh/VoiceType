import Foundation
import Testing
@testable import VoiceTypeCore

struct DictionaryTests {
    func dict(_ pairs: (String, String)...) -> PersonalDictionary { PersonalDictionary(pairs.map { .init($0.0, $0.1) }) }

    @Test func caseInsensitive() { #expect(dict(("acme", "Acme")).apply("I work at acme and ACME is great") == "I work at Acme and Acme is great") }
    @Test func wholeWordsOnly() { #expect(dict(("acme", "Acme")).apply("acmefied stays") == "acmefied stays") }
    @Test func phraseFlexibleSpacing() { #expect(dict(("acme h q", "AcmeHQ")).apply("Ask acme  h q today") == "Ask AcmeHQ today") }
    @Test func longerPhraseWins() { #expect(dict(("new york", "New York"), ("new york times", "NYT")).apply("new york times and new york") == "NYT and New York") }
    @Test func literalReplacement() { #expect(dict(("five bucks", "$5")).apply("cost five bucks") == "cost $5") }
    @Test func devanagari() { #expect(dict(("एक्मे", "Acme")).apply("एक्मे में") == "Acme में") }
    @Test func roundTrip() {
        let d = dict(("acme", "Acme"), ("gpt", "GPT"))
        #expect(PersonalDictionary.parse(d.serialize()).entries == d.entries)
    }
    @Test func parseIgnoresJunk() {
        #expect(PersonalDictionary.parse("a\tb\nbroken line\n\n c \t d ").entries == [.init("a", "b"), .init("c", "d")])
    }
    @Test func plusReplaces() {
        let d = dict(("acme", "Acme")).plus(.init("ACME", "ACME Inc"))
        #expect(d.entries.count == 1 && d.entries[0].to == "ACME Inc")
    }
    @Test func minusRemoves() { #expect(dict(("a", "b")).minus("A").isEmpty) }
}

struct PolishPromptGuardTests {
    @Test func promptHasRulesAndDelimiters() {
        let r = PolishPrompt.build("hello there", style: .professional, script: .latin)
        #expect(r.instructions.contains("Never translate"))
        #expect(r.instructions.contains("professional email"))
        #expect(r.userMessage == "<<<\nhello there\n>>>")
    }
    @Test func notesAndCasual() {
        #expect(PolishPrompt.build("a", style: .notes, script: .latin).instructions.contains("bullet"))
        #expect(PolishPrompt.build("a", style: .casual, script: .latin).instructions.contains("casual"))
    }
    @Test func scriptInstructions() {
        #expect(PolishPrompt.build("kal meeting hai, main nahi aa paunga", style: .casual, script: .latin).instructions.contains("Latin script"))
        #expect(PolishPrompt.build("कल मीटिंग है", style: .casual, script: .devanagari).instructions.contains("Devanagari"))
    }
    @Test func tokenBudget() {
        #expect(PolishPrompt.build("", style: .casual, script: .latin).maxOutputTokens == 48)
        #expect(PolishPrompt.build(String(repeating: "x", count: 5000), style: .casual, script: .latin).maxOutputTokens == 512)
    }
    @Test(arguments: [
        "Here is the cleaned text:\nHello there.", "<<<\nHello there.\n>>>", "```\nHello there.\n```",
        "\"Hello there.\"", "Sure! Here's the corrected text: Hello there.",
    ]) func extractStripsWrappers(_ raw: String) { #expect(PolishPrompt.extract(raw) == "Hello there.") }

    func ok(_ i: String, _ o: String, _ s: PolishStyle = .casual) -> Bool { PolishGuard.check(input: i, output: o, style: s) == .accept }
    @Test func guardAccepts() {
        #expect(ok("me and him goes to the store tomorrow", "He and I are going to the store tomorrow."))
        #expect(ok("kal miting hai office mein", "Kal meeting hai office mein."))
        #expect(ok("buy milk and eggs and call mom", "- Buy milk and eggs\n- Call mom", .notes))
    }
    @Test func guardRejects() {
        #expect(!ok("hello", "  "))
        #expect(!ok("what is the capital of France", "The capital of France is Paris, a city known for the Eiffel Tower and its museums and long history."))
        #expect(!ok("send the file", "Sure! I have sent the file."))
        #expect(!ok("मैं कल ऑफिस आऊँगा", "I will come to the office tomorrow."))
        #expect(!ok("I will come to the office tomorrow", "मैं कल ऑफिस आऊँगा।"))
        #expect(!ok("please remember to send the quarterly report to the whole finance team", "Send it."))
        #expect(!ok("thanks for the update", "Thanks for the update! I really appreciate your hard work and dedication on this project."))
    }
}

final class FakePolisher: Polisher, @unchecked Sendable {
    let reply: @Sendable (PolishRequest) async throws -> String
    var isReady: Bool
    var warmUps = 0
    var last: PolishRequest?
    init(ready: Bool = true, _ reply: @escaping @Sendable (PolishRequest) async throws -> String) { isReady = ready; self.reply = reply }
    func warmUp() { warmUps += 1 }
    func polish(_ r: PolishRequest) async throws -> String { last = r; return try await reply(r) }
}

struct PipelineTests {
    var on: CleanupSettings { var s = CleanupSettings(); s.polishEnabled = true; return s }

    @Test func stage1WhenPolishOff() async {
        let p = FakePolisher { _ in "NO" }
        let r = await CleanupPipeline(polisher: p).process("um hello world", CleanupSettings())
        #expect(r.text == "Hello world." && !r.polished && p.last == nil)
    }
    @Test func usesPolish() async {
        let p = FakePolisher { _ in "Hello, world." }
        let r = await CleanupPipeline(polisher: p).process("um hello world", on)
        #expect(r.stage1 == "Hello world." && r.text == "Hello, world." && r.polished)
    }
    @Test func timesOutQuickly() async {
        let p = FakePolisher { _ in try await Task.sleep(for: .seconds(10)); return "late" }
        let start = ContinuousClock.now
        let r = await CleanupPipeline(polisher: p, timeout: .milliseconds(200)).process("hello world", on)
        #expect(r.text == "Hello world." && !r.polished)
        #expect(r.fallbackReason?.contains("timed out") == true)
        #expect(ContinuousClock.now - start < .milliseconds(1500))
    }
    @Test func timesOutEvenIfPolisherIgnoresCancellation() async {
        let p = FakePolisher { _ in
            // Blocks a thread and never checks for cancellation.
            Thread.sleep(forTimeInterval: 2)
            return "late"
        }
        let start = ContinuousClock.now
        let r = await CleanupPipeline(polisher: p, timeout: .milliseconds(200)).process("hello world", on)
        #expect(r.text == "Hello world." && !r.polished)
        #expect(ContinuousClock.now - start < .milliseconds(1000))
    }

    @Test func errorFallsBack() async {
        struct Boom: Error {}
        let r = await CleanupPipeline(polisher: FakePolisher { _ in throw Boom() }).process("hello world", on)
        #expect(r.text == "Hello world." && r.fallbackReason != nil)
    }
    @Test func notReadyWarmsUp() async {
        let p = FakePolisher(ready: false) { _ in "x" }
        let r = await CleanupPipeline(polisher: p).process("hello world", on)
        #expect(r.text == "Hello world." && p.warmUps == 1)
    }
    @Test func rejectsTranslation() async {
        let r = await CleanupPipeline(polisher: FakePolisher { _ in "मैं कल आऊँगा।" }).process("main kal aaunga", on)
        #expect(r.text == "Main kal aaunga." && r.fallbackReason?.contains("rejected") == true)
    }
    @Test func dictionaryWins() async {
        var s = on
        s.options.dictionary = PersonalDictionary([.init("acme", "Acme")])
        let r = await CleanupPipeline(polisher: FakePolisher { _ in "I work at Acm and acme." }).process("i work at acme", s)
        #expect(r.text == "I work at Acm and Acme.")
    }
    @Test func transliterates() async {
        #expect(await CleanupPipeline(polisher: nil).process("कल मीटिंग है", CleanupSettings()).text == "Kal meeting hai.")
        var s = CleanupSettings(); s.script = .devanagari
        #expect(await CleanupPipeline(polisher: nil).process("कल मीटिंग है", s).text == "कल मीटिंग है।")
    }
    @Test func midSentenceLowercase() async {
        var s = on; s.options.startsSentence = false
        let r = await CleanupPipeline(polisher: FakePolisher { _ in "And then we left." }).process("and then we left", s)
        #expect(r.text == "and then we left.")
    }
}

struct TextJoinTests {
    @Test func sentences() {
        #expect(TextJoin.startsSentence(nil) && TextJoin.startsSentence("Done. ") && TextJoin.startsSentence("Line\n"))
        #expect(!TextJoin.startsSentence("I went to"))
        #expect(TextJoin.endsSentence("") && TextJoin.endsSentence("  \nnext") && !TextJoin.endsSentence(" and more"))
    }
    @Test func pad() {
        #expect(TextJoin.pad("world", before: "hello", after: nil) == " world")
        #expect(TextJoin.pad("world", before: "hello ", after: nil) == "world")
        #expect(TextJoin.pad("big", before: "a ", after: "house") == "big ")
        #expect(TextJoin.pad("big", before: "a", after: ", ok") == " big")
    }
}

struct AudioLogicTests {
    let s = sampleRate
    @Test func noVad() {
        let p = AudioChunker.plan(total: s * 60, segments: nil)
        #expect(p.count == 3 && p.allSatisfy { $0.count <= AudioChunker.maxChunk } && p.map(\.count).reduce(0, +) == s * 60)
    }
    @Test func noSpeech() { #expect(AudioChunker.plan(total: s * 5, segments: []).isEmpty) }
    @Test func merges() { #expect(AudioChunker.plan(total: s * 10, segments: [.init(start: s, length: s), .init(start: 3 * s, length: s)]).count == 1) }
    @Test func keepsApart() { #expect(AudioChunker.plan(total: s * 20, segments: [.init(start: s, length: s), .init(start: 10 * s, length: s)]).count == 2) }
    @Test func hallucinations() {
        #expect(HallucinationFilter.clean("[Music] Hello (upbeat music) there ♪", speechMillis: 5000) == "Hello there")
        #expect(HallucinationFilter.clean("Thanks for watching!", speechMillis: 900) == "")
        #expect(HallucinationFilter.clean("Thank you.", speechMillis: 100) == "")
        #expect(HallucinationFilter.clean("Thank you.", speechMillis: 700) == "Thank you.")
    }
    @Test func collapsesDecoderLoops() {
        #expect(HallucinationFilter.collapseRepeats("अप आप आप आप आप आप आप") == "अप आप")
        #expect(HallucinationFilter.collapseRepeats("go to the go to the go to the go to the end") == "go to the end")
        #expect(HallucinationFilter.collapseRepeats("very very good") == "very very good") // real speech untouched
    }
    @Test func whisperBudgetPadding() {
        #expect(!WhisperBudget.needsPadding(whisper: true, language: "en"))
        #expect(WhisperBudget.needsPadding(whisper: true, language: "hi") && WhisperBudget.needsPadding(whisper: true, language: ""))
        #expect(!WhisperBudget.needsPadding(whisper: false, language: "hi"))
        // 2 s of speech -> 7 s, so 6 tok/s * 7 s = 42 tokens >= 21 tok/s * 2 s
        #expect(WhisperBudget.paddedLength(2 * s) == 7 * s)
        // never beyond Whisper's window
        #expect(WhisperBudget.paddedLength(20 * s) == 29 * s)
        let chunks = DecodePlan.chunks(samples: [Float](repeating: 0.1, count: 20 * s), segments: nil, whisper: true, language: "hi")
        #expect(chunks.count == 3 && chunks.allSatisfy { $0.count <= 29 * s })
        #expect(DecodePlan.chunks(samples: [Float](repeating: 0.1, count: 20 * s), segments: nil, whisper: false, language: "en").count == 1)
    }
    @Test func modelLayout() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for n in ["small-encoder.onnx", "small-encoder.int8.onnx", "small-decoder.int8.onnx", "small-tokens.txt"] {
            try Data("x".utf8).write(to: dir.appendingPathComponent(n))
        }
        let w = ModelLayout.whisper(dir)
        guard case .whisper(let enc, _)? = w?.kind else { Issue.record("no whisper"); return }
        #expect(enc.hasSuffix("small-encoder.int8.onnx"))
        #expect(ModelLayout.whisperCpp(dir) == nil)
    }
    @Test func whisperCppLayout() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dir = root.appendingPathComponent("whisper")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A ggml model alone makes the whisper slot complete (no ONNX files needed on the Mac).
        try Data("x".utf8).write(to: dir.appendingPathComponent("ggml-small.bin"))
        #expect(ModelLayout.isComplete(root, .whisper))
        try Data("x".utf8).write(to: dir.appendingPathComponent("ggml-large-v3-turbo-q5_0.bin"))
        let m = try #require(ModelLayout.whisperCpp(dir))
        #expect(m.lastPathComponent == "ggml-large-v3-turbo-q5_0.bin") // turbo preferred
        #expect(ModelLayout.whisperCppName(m) == "large-v3-turbo-q5_0")
        #expect(ModelLayout.accepts(.whisper, "ggml-large-v3-turbo-q5_0.bin"))
        #expect(!ModelLayout.accepts(.moonshine, "ggml-small.bin"))
    }
    @Test func whisperCppSkipsTokenBudget() {
        // whisper.cpp has no 6 tok/s cap: Hindi gets plain <= 25 s chunks, no silence padding.
        let chunks = DecodePlan.chunks(samples: [Float](repeating: 0.1, count: 20 * s), segments: nil, whisper: true, language: "hi", tokenBudget: false)
        #expect(chunks.count == 1 && chunks[0].count == 20 * s)
    }
    @Test func knownModelCheck() {
        let ok = KnownModels.recommended
        #expect(KnownModels.problem(fileName: ok.fileName, bytes: ok.bytes) { ok.sha256 } == nil)
        // A half-finished browser download is refused without hashing 548 MB.
        var hashed = false
        #expect(KnownModels.problem(fileName: ok.fileName, bytes: ok.bytes / 2) { hashed = true; return nil }?.contains("incomplete") == true)
        #expect(!hashed)
        #expect(KnownModels.problem(fileName: ok.fileName, bytes: ok.bytes) { "0000" }?.contains("damaged") == true)
        #expect(KnownModels.problem(fileName: "ggml-custom-finetune.bin", bytes: 5) { nil } == nil) // unknown files allowed
    }
    @Test func vocabularyPrompt() {
        #expect(WhisperPrompt.build([]) == nil)
        #expect(WhisperPrompt.build([" Cassie QC agent ", "ChargeBee", "cassie qc agent", ""]) == "Cassie QC agent, ChargeBee.")
        let many = WhisperPrompt.build((1...200).map { "Term number \($0)" })!
        #expect(many.count <= WhisperPrompt.maxCharacters)
    }
    @Test func vocabularyPromptEcho() {
        let prompt = "Cassie QC agent, ChargeBee, Rishabh."
        #expect(WhisperPrompt.isEcho("Cassie QC agent, ChargeBee, Rishabh.", prompt: prompt))
        #expect(WhisperPrompt.isEcho("ChargeBee. Cassie QC agent", prompt: prompt))
        #expect(!WhisperPrompt.isEcho("Cassie QC agent.", prompt: prompt))                    // one term: real dictation
        #expect(!WhisperPrompt.isEcho("Ask Cassie QC agent about ChargeBee", prompt: prompt)) // real sentence
        #expect(!WhisperPrompt.isEcho("", prompt: prompt))
        // Real case: Hinglish clips forced to English came back as the prompt minus "Cassy".
        let mine = "Cassy QC, rex-lien, EC2, ACCELA."
        #expect(WhisperPrompt.isEcho("QC, rex-lien, EC2, ACCELA.", prompt: mine))
        #expect(!WhisperPrompt.isEcho("Cassy QC", prompt: mine))          // one term, even split
        #expect(!WhisperPrompt.isEcho("QC is done for EC2", prompt: mine)) // real words around terms
    }
    /// Meetings in English + Hindi: the Dictionary, then the Hinglish style last. Read-backs of the
    /// style are echoes; a short real "haan bhai" is not.
    @Test func hinglishMeetingPrompt() {
        #expect(WhisperPrompt.meeting(["ChargeBee"], hinglish: false) == "ChargeBee.")
        let p = WhisperPrompt.meeting(["ChargeBee", "Rishabh"], hinglish: true)!
        #expect(p == "ChargeBee, Rishabh. " + WhisperPrompt.hinglish)
        #expect(p.count <= WhisperPrompt.maxCharacters)
        #expect(WhisperPrompt.meeting([], hinglish: true) == WhisperPrompt.hinglish)
        #expect(WhisperPrompt.isEcho("Tu screen share kar de, main check karta hoon.", prompt: p))
        // Read back, then trailing off: not what anybody said.
        #expect(WhisperPrompt.isEcho("Haan bhai, main bol raha tha ki ye issue kal tak ba ba.", prompt: p))
        #expect(WhisperPrompt.isEcho("Haan bhai, main bol raha tha ki ye issue kal tak ba ba ba ba ba ba.", prompt: p))
        // It starts like many a real sentence.
        #expect(!WhisperPrompt.isEcho("Haan bhai, main bol raha tha ki PR merge karo.", prompt: p))
        #expect(!WhisperPrompt.isEcho("Haan bhai, main bol raha tha ki ye deploy karna hai.", prompt: p))
        #expect(!WhisperPrompt.isEcho("Haan bhai, main bol raha tha ki invoice ka kaam ho gaya hai aur report bhi bhej di.", prompt: p))
        // Short everyday lines of the style said for real are not the prompt read back (they would be
        // decoded again without it, and so translated).
        #expect(!WhisperPrompt.isEcho("Theek hai, phir call karte hain.", prompt: p))
        #expect(!WhisperPrompt.isEcho("Main check karta hoon.", prompt: p))
        #expect(!WhisperPrompt.isEcho("Haan bhai.", prompt: p))
        #expect(!WhisperPrompt.isEcho("Haan bhai, ChargeBee ka invoice check kar le.", prompt: p))
        #expect(WhisperPrompt.isEcho("ChargeBee, Rishabh.", prompt: p))
    }

}

struct LanguageSelectionTests {
    @Test func roundTrip() {
        for setting in ["en", "hi", "auto"] {
            #expect(LanguageSelection.setting(for: LanguageSelection.languages(for: setting)) == setting)
        }
    }
    @Test func bothIsAutoDetect() { #expect(LanguageSelection.setting(for: ["hi", "en"]) == "auto") }
    @Test func nothingPickedIsRefused() { #expect(LanguageSelection.setting(for: []) == nil) }
    @Test func unknownCodesAreIgnored() { #expect(LanguageSelection.setting(for: ["fr", "hi"]) == "hi") }
    private func decodeLanguage(_ p: [String: Float]) -> String { LanguageSelection.decodeLanguage { p[$0] ?? 0 } }
    @Test func clearEnglishStaysEnglish() { #expect(decodeLanguage(["en": 0.93, "hi": 0.017]) == "en") }
    @Test func hinglishLeaningEnglishIsHindi() { #expect(decodeLanguage(["en": 0.74, "hi": 0.16, "ur": 0.03]) == "hi") }
    @Test func hindiScoredFairlyEnglishIsStillHindi() { #expect(decodeLanguage(["en": 0.59, "hi": 0.02]) == "hi") }
    @Test func urduCountsAsHindi() { #expect(decodeLanguage(["ur": 0.88, "hi": 0.07, "en": 0.02]) == "hi") }
    @Test func otherLanguagesAreIgnored() { #expect(decodeLanguage(["pl": 0.44, "en": 0.3, "hi": 0.006]) == "en") }
    @Test func unsetMeansEnglish() { #expect(LanguageSelection.languages(for: nil) == ["en"]) }
}

struct SharedModelsTests {
    @Test func folderIsInApplicationSupport() {
        let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)
        // The released app's paths must never move: a nil id (the dev binary) and the release id.
        for id in [nil, "dev.offline.voicetype.mac"] {
            let data = AppIdentity.dataFolder(home: home, bundleID: id)
            #expect(data.path == "/Users/someone/Library/Application Support/VoiceType")
            #expect(SharedModels.folder(in: data).path == "/Users/someone/Library/Application Support/VoiceType/Models")
        }
    }
    @Test func sameFolderIgnoresCaseAndTrailingSlash() {
        #expect(SharedModels.isSameFolder(URL(fileURLWithPath: "/Users/a/Library/Application Support/VoiceType/models"),
                                          URL(fileURLWithPath: "/Users/a/Library/Application Support/VoiceType/Models/")))
        #expect(!SharedModels.isSameFolder(URL(fileURLWithPath: "/Users/a/Library/Containers/x/Data/Library/Application Support/VoiceType/models"),
                                           URL(fileURLWithPath: "/Users/a/Library/Application Support/VoiceType/Models")))
    }
    @Test func cutOffModelIsRejected() {
        #expect(KnownModels.hasExpectedSize(fileName: "ggml-large-v3-turbo-q5_0.bin", bytes: 574_041_195))
        #expect(!KnownModels.hasExpectedSize(fileName: "ggml-large-v3-turbo-q5_0.bin", bytes: 300_000_000))
        #expect(KnownModels.hasExpectedSize(fileName: "ggml-my-own-model.bin", bytes: 12))   // unknown: allowed
    }
    @Test func downloadComesFromTheModelsRelease() {
        #expect(KnownModels.recommended.url.absoluteString.contains("/releases/download/models-v1/"))
        #expect(KnownModels.recommended.url.lastPathComponent == KnownModels.recommended.fileName)
    }
}

struct JoinedCleanupTests {
    func part(_ text: String, polished: Bool = true, ms: Int = 300, why: String? = nil) -> CleanupResult {
        CleanupResult(raw: text.lowercased(), stage1: text, text: text, polished: polished, polishMillis: ms, fallbackReason: why)
    }

    @Test func partsJoinInOrderAndKeepTheLastPolishTime() {
        let r = CleanupResult.joined([part("First part.", ms: 900), part("Second part.", ms: 250)], separator: " ")
        #expect(r.text == "First part. Second part.")
        #expect(r.raw == "first part. second part.")
        #expect(r.polishMillis == 250)
        #expect(r.polished)
    }

    @Test func emptyPartsAreSkippedAndOnePartIsReturnedAsItIs() {
        let one = part("Only this.", polished: false, why: "polish timed out")
        #expect(CleanupResult.joined([part(""), one, part("")], separator: " ") == one)
        #expect(CleanupResult.joined([], separator: " ").text.isEmpty)
    }

    @Test func notesPartsGoOnTheirOwnLinesAndReasonsAreKept() {
        let r = CleanupResult.joined([part("- a", why: "x"), part("- b", polished: false, why: "x"), part("- c", why: "y")], separator: "\n")
        #expect(r.text == "- a\n- b\n- c")
        #expect(r.fallbackReason == "x; y")
    }
}

struct DictationPartsTests {
    @Test func aPartStartsOnceSixSecondsAreWaitingAndCarriesItsSegments() {
        var p = DictationParts()
        #expect(p.segmentFinished(Segment(start: 8_000, length: 48_000)) == nil) // ends at 3.5 s
        let r = p.segmentFinished(Segment(start: 80_000, length: 32_000))       // ends at 7 s
        #expect(r?.range == 0..<(112_000 + AudioChunker.pad))
        #expect(r?.segments == [Segment(start: 8_000, length: 48_000), Segment(start: 80_000, length: 32_000)])
        #expect(p.decodedUpTo == 112_000 + AudioChunker.pad)
        #expect(p.segmentFinished(Segment(start: 120_000, length: 16_000)) == nil) // only 1 s more
    }

    @Test func segmentsAreClippedToThePart() {
        #expect(DictationParts.relative([Segment(start: 0, length: 100), Segment(start: 150, length: 100)], to: 50..<200)
                == [Segment(start: 0, length: 50), Segment(start: 100, length: 50)])
    }

    @Test func textIsCleanedUpToItsLastFullStop() {
        var p = DictationParts()
        #expect(p.decoded("So the plan is that we") == nil)
        #expect(p.decoded("ship it today. Then") == "So the plan is that we ship it today.")
        #expect(p.decoded("we test it.") == "Then we test it.")
        #expect(p.decoded("") == nil)
        #expect(p.decoded("Kal milte hain। Aur") == "Kal milte hain।")
        #expect(p.decoded("he said \"done.\" Version 2.5 is") == "Aur he said \"done.\"")
        #expect(p.finish("out.") == "Version 2.5 is out.")
        #expect(p.finish("") == "")
    }

    @Test func abbreviationsAndInitialsDoNotEndASentence() {
        var p = DictationParts()
        #expect(p.decoded("I met Dr. Smith and J. Doe") == nil)
        #expect(p.decoded("yesterday, e.g. at lunch. Then") == "I met Dr. Smith and J. Doe yesterday, e.g. at lunch.")
    }

    @Test func aBreakSaidAtThePartStartIsKept() {
        #expect(DictationParts.leadingBreak("New paragraph. Second one.") == "\n\n")
        #expect(DictationParts.leadingBreak(", next line then") == "\n")
        #expect(DictationParts.leadingBreak("A new paragraph") == nil)
        // Only the whole command, as the clean-up reads it: "new lines were added" is prose.
        #expect(DictationParts.leadingBreak("New lines were added to the file.") == nil)
        #expect(DictationParts.leadingBreak("Newlines are escaped") == nil)
        #expect(DictationParts.leadingBreak("New paragraphs start here") == nil)
        #expect(DictationParts.leadingBreak("New line") == "\n")
        #expect(DictationParts.leadingBreak("newline, then") == "\n")
        #expect(DictationParts.leadingBreak("Um, new paragraph. Second one.") == "\n\n")
        // "New paragraph." at the end of a part waits for the next part.
        var p = DictationParts()
        #expect(p.decoded("First sentence. New paragraph.") == "First sentence.")
        #expect(p.finish("Second sentence.") == "New paragraph. Second sentence.")
        var only = DictationParts()
        #expect(only.decoded("New paragraph.") == nil)
        let first = CleanupResult(raw: "a", stage1: "First.", text: "First.", polished: false)
        let second = CleanupResult(raw: "b", stage1: "Second.", text: "Second.", polished: false).after("\n\n")
        #expect(CleanupResult.joined([first, second], separator: " ").text == "First.\n\nSecond.")
        // A part that was only the command (cleaned to nothing) still breaks before the next one.
        let onlyBreak = CleanupResult(raw: "New paragraph.", stage1: "", text: "", polished: false).after("\n\n")
        let third = CleanupResult(raw: "c", stage1: "Third.", text: "Third.", polished: false)
        #expect(CleanupResult.joined([first, onlyBreak, third], separator: " ").text == "First.\n\nThird.")
        // The first part cleaned to nothing: no blank lines typed before the text.
        let empty = CleanupResult(raw: "um", stage1: "", text: "", polished: false)
        #expect(CleanupResult.joined([empty, second], separator: " ").text == "Second.")
    }
}
