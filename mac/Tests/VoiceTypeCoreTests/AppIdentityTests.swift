import Foundation
import Testing
import VoiceTypeCore

struct AppIdentityTests {
    private let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)
    private var container: URL { home.appendingPathComponent("Library/Containers/dev.offline.voicetype.firstrun/Data", isDirectory: true) }

    @Test func testBuildHasItsOwnDataFolder() {
        let data = AppIdentity.dataFolder(home: home, bundleID: AppIdentity.testBundleID)
        #expect(data.path == "/Users/someone/Library/Application Support/VoiceType First Run")
        #expect(SharedModels.folder(in: data).path == "/Users/someone/Library/Application Support/VoiceType First Run/Models")
        #expect(AppIdentity.isTest("dev.offline.voicetype.firstrun"))
        #expect(!AppIdentity.isTest("dev.offline.voicetype.mac"))
        #expect(!AppIdentity.isTest(nil))
    }

    @Test func resetDeletesOnlyTheTestBuildsOwnFolders() {
        #expect(AppIdentity.resetFolders(bundleID: AppIdentity.testBundleID, home: home, sandboxHome: container).map(\.path) == [
            "/Users/someone/Library/Application Support/VoiceType First Run",
            "/Users/someone/Library/Containers/dev.offline.voicetype.firstrun/Data/Library/Application Support/VoiceType",
        ])
    }

    @Test func resetDeletesNothingForAnyOtherBuildOrOutsideTheSandbox() {
        let real = home.appendingPathComponent("Library/Containers/dev.offline.voicetype.mac/Data", isDirectory: true)
        for id in [nil, "dev.offline.voicetype.mac", ""] {
            for sandbox in [container, real, home] {
                #expect(AppIdentity.resetFolders(bundleID: id, home: home, sandboxHome: sandbox).isEmpty)
            }
        }
        // The test build run without its sandbox would see the real home: nothing there is its own.
        #expect(AppIdentity.resetFolders(bundleID: AppIdentity.testBundleID, home: home, sandboxHome: home).isEmpty)
        #expect(AppIdentity.resetFolders(bundleID: AppIdentity.testBundleID, home: home, sandboxHome: real).isEmpty)
    }

    @Test func testBuildDoesNotRunNextToTheRealApp() {
        for id in [AppIdentity.testBundleID, AppIdentity.bundleID] { // whichever starts second
            #expect(Set(AppIdentity.conflicts(id)) == [AppIdentity.testBundleID, AppIdentity.bundleID])
        }
        #expect(AppIdentity.conflicts("dev.other") == ["dev.other"])
    }
}
