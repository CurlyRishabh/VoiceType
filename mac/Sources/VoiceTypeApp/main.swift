import AppKit
import Foundation
import VoiceTypeCore

// Headless modes of the dev binary, for testing the speech stack on real audio:
//   VoiceType --selftest <modelsDir> <audio> [en|hi|auto] [whisper|moonshine] [--translate] [--devanagari]
//   VoiceType --bench <manifest.tsv> <modelsDir> <lang> <engine> <out.tsv> [--translate]  (scripts/bench-asr.sh)
//   scripts/test-audio.sh runs a clip through every language/translate mode.
//   VoiceType --meeting <mic.wav> <system.wav> [modelsDir] [en|hi|auto]  (scripts/test-meeting.sh)
//   VoiceType --corrections <text> [seconds]  (scripts/test-corrections.sh: learning from your edits)
//   VoiceType --mute-call [seconds] [times]  (mutes the call app's mic as a dictation would, then unmutes;
//     VOICETYPE_TEST_CALL="us.zoom.xos 0 999" names the call app without a real call)
//   VoiceType --call-screen [seconds]  (prints what a recording would read off the call app's window)
// Set VOICETYPE_PROMPT="Term one, Term two" to test the whisper.cpp vocabulary prompt.
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--corrections" {
    Headless.corrections(CommandLine.arguments)
}
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--meeting" {
    Headless.meeting(CommandLine.arguments)
}
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--bench" {
    Headless.bench(CommandLine.arguments)
}
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--dictate-bench" {
    DictationBench.run(CommandLine.arguments)
}
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--mute-call" {
    Headless.muteCall(CommandLine.arguments)
}
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--call-screen" {
    Headless.callScreen(CommandLine.arguments)
}
if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "--selftest" {
    Headless.selftest(CommandLine.arguments)
}
if CommandLine.arguments.count >= 2, CommandLine.arguments[1].hasPrefix("--") { // a mistyped mode must not start a second app
    print("unknown mode \(CommandLine.arguments[1])")
    exit(2)
}

// First Run test build only (`AppIdentity.resetFolders` is empty for every other build): start from
// nothing, because a shell cannot delete another app's sandbox container. Before any store loads.
if ProcessInfo.processInfo.environment["VOICETYPE_FIRSTRUN_RESET"] == "1" {
    let folders = AppIdentity.resetFolders(bundleID: Bundle.main.bundleIdentifier, home: ModelStore.realHome,
                                           sandboxHome: FileManager.default.homeDirectoryForCurrentUser)
    if !folders.isEmpty { UserDefaults.standard.removePersistentDomain(forName: AppIdentity.testBundleID) }
    for folder in folders { try? FileManager.default.removeItem(at: folder) }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory) // menu-bar only, no Dock icon
app.run()
