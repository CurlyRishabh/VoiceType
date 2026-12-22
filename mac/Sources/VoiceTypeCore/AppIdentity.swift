import Foundation

/// Which VoiceType this is. The First Run test build (`FIRSTRUN_TEST=1 scripts/build-dmg.sh`) has
/// its own bundle id AND its own data folder: that folder is found by name, so a different id alone
/// would still share the owner's models, meetings, voices and log.
public enum AppIdentity {
    /// build-dmg.sh sets the same id and folder name, and fails the build if they differ from these.
    public static let testBundleID = "dev.offline.voicetype.firstrun"
    static let testFolder = "VoiceType First Run"
    public static let bundleID = "dev.offline.voicetype.mac"

    /// Apps that must not run next to this one: a second copy, and the real VoiceType and the test
    /// build next to each other. Both would hear the key, and the practice would land in the owner's History.
    public static func conflicts(_ bundleID: String?) -> [String] {
        let packaged = [Self.bundleID, testBundleID], id = bundleID ?? ""
        return packaged.contains(id) ? packaged : [id]
    }

    public static func isTest(_ bundleID: String?) -> Bool { bundleID == testBundleID }

    /// VoiceType's one folder outside its sandbox container: models, meetings, voices and the
    /// diagnostics log. The sandbox entitlement opens exactly this folder of the real home.
    public static func dataFolder(home: URL, bundleID: String?) -> URL {
        home.appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(isTest(bundleID) ? testFolder : "VoiceType", isDirectory: true)
    }

    /// What `VOICETYPE_FIRSTRUN_RESET=1` deletes: the test build's data folder and the app-support
    /// folder in its container. Empty unless this is the test build running in its own container,
    /// so no other build, and no unsandboxed run, can ever delete the owner's data.
    public static func resetFolders(bundleID: String?, home: URL, sandboxHome: URL) -> [URL] {
        let container = home.appendingPathComponent("Library/Containers/\(testBundleID)/Data", isDirectory: true)
        guard isTest(bundleID), sandboxHome.standardizedFileURL.path == container.standardizedFileURL.path else { return [] }
        return [dataFolder(home: home, bundleID: bundleID),
                sandboxHome.appendingPathComponent("Library/Application Support/VoiceType", isDirectory: true)]
    }
}
