import Foundation
import XCTest
@testable import Ripcord

final class UpdateCheckerTests: XCTestCase {
    private final class UnwritableFileManager: FileManager {
        override func isWritableFile(atPath path: String) -> Bool { false }
    }
    func testSemverComparison() {
        XCTAssertEqual(VersionComparison.compare("v1.2.3", "1.2.3"), .orderedSame)
        XCTAssertEqual(VersionComparison.compare("0.16.0-abc1234", "0.16.0"), .orderedSame)
        XCTAssertEqual(VersionComparison.compare("1.2", "1.2.0"), .orderedSame)
        XCTAssertEqual(VersionComparison.compare("1.2.1", "1.2"), .orderedDescending)
        XCTAssertEqual(VersionComparison.compare("v1.1.9", "1.2.0"), .orderedAscending)
    }

    func testReleaseParsingRequiresExactAssetAndValidTag() throws {
        let exactJSON = #"{"tag_name":"v0.17.0","html_url":"https://github.com/x/y/releases/tag/v0.17.0","assets":[{"name":"ripcord-old.zip","browser_download_url":"https://x/old.zip"},{"name":"ripcord-v0.17.0.zip","browser_download_url":"https://x/exact.zip"}]}"#.data(using: .utf8)!
        let exact = try GitHubRelease.parse(exactJSON)
        XCTAssertEqual(exact.tagName, "v0.17.0")
        XCTAssertEqual(exact.releaseURL?.absoluteString, "https://github.com/x/y/releases/tag/v0.17.0")
        XCTAssertEqual(exact.assetURL?.absoluteString, "https://x/exact.zip")

        let fallbackJSON = #"{"tag_name":"v0.17.0","assets":[{"name":"ripcord-nightly.zip","browser_download_url":"https://x/fallback.zip"}]}"#.data(using: .utf8)!
        XCTAssertNil(try GitHubRelease.parse(fallbackJSON).assetURL)
        let missingJSON = #"{"tag_name":"v0.17.0","assets":[{"name":"other.zip","browser_download_url":"https://x/no.zip"}]}"#.data(using: .utf8)!
        XCTAssertNil(try GitHubRelease.parse(missingJSON).assetURL)
        XCTAssertThrowsError(try GitHubRelease.parse(#"{"assets":[]}"#.data(using: .utf8)!))
        XCTAssertThrowsError(try GitHubRelease.parse(#"{"tag_name":"  ","assets":[]}"#.data(using: .utf8)!))
    }

    func testSelfUpdateEligibility() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Ripcord.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        XCTAssertEqual(SelfUpdateEligibility.check(bundleURL: root.appendingPathComponent("Ripcord"), version: "1.0"), .ineligible("Self-update works only when Ripcord is running from an installed .app bundle."))
        if case .ineligible(let reason) = SelfUpdateEligibility.check(bundleURL: app, version: "1.0-dev") { XCTAssertTrue(reason.contains("Development")) } else { XCTFail("Expected dev build rejection") }

        let link = root.appendingPathComponent("Linked.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: app)
        if case .ineligible(let reason) = SelfUpdateEligibility.check(bundleURL: link, version: "1.0") { XCTAssertTrue(reason.contains("symlink")) } else { XCTFail("Expected symlink rejection") }

        if case .ineligible(let reason) = SelfUpdateEligibility.check(bundleURL: app, version: "1.0", fileManager: UnwritableFileManager()) { XCTAssertTrue(reason.contains("not writable")) } else { XCTFail("Expected unwritable rejection") }

        XCTAssertEqual(SelfUpdateEligibility.check(bundleURL: app, version: "1.0"), .eligible)
    }

    func testExtractedBundleValidationAndRejectsUnsafeBundles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("Ripcord.app")
        let contents = app.appendingPathComponent("Contents")
        let macOS = contents.appendingPathComponent("MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": "com.vibe.ripcord", "CFBundleExecutable": "Ripcord", "CFBundleShortVersionString": "1.2.3"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        let executable = macOS.appendingPathComponent("Ripcord")
        try Data("#!/bin/sh\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let transcribe = macOS.appendingPathComponent("transcribe")
        try Data("#!/bin/sh\n".utf8).write(to: transcribe)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: transcribe.path)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertNil(UpdateBundleValidator.validate(app, expectedVersion: "v1.2.3"))

        let wrong = root.appendingPathComponent("Wrong.app")
        try FileManager.default.copyItem(at: app, to: wrong)
        XCTAssertNotNil(UpdateBundleValidator.validate(wrong, expectedVersion: "1.2.3"))
        XCTAssertNotNil(UpdateBundleValidator.validate(app, expectedVersion: "1.2.4"))
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.vibe.ripcord", "CFBundleShortVersionString": "1.2.3"], format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        XCTAssertNotNil(UpdateBundleValidator.validate(app, expectedVersion: "1.2.3"))
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        try FileManager.default.removeItem(at: transcribe)
        XCTAssertNotNil(UpdateBundleValidator.validate(app, expectedVersion: "1.2.3"))
        try Data("#!/bin/sh\n".utf8).write(to: transcribe)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: transcribe.path)
        let escaping = contents.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(at: escaping, withDestinationURL: root)
        XCTAssertNotNil(UpdateBundleValidator.validate(app, expectedVersion: "1.2.3"))
        try FileManager.default.removeItem(at: escaping)
        let linkParent = root.appendingPathComponent("linked-root", isDirectory: true)
        try FileManager.default.createDirectory(at: linkParent, withIntermediateDirectories: true)
        let rootLink = linkParent.appendingPathComponent("Ripcord.app")
        try FileManager.default.createSymbolicLink(at: rootLink, withDestinationURL: app)
        XCTAssertNotNil(UpdateBundleValidator.validate(rootLink, expectedVersion: "1.2.3"))
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "wrong.id"], format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        XCTAssertTrue(UpdateBundleValidator.validate(app, expectedVersion: "1.2.3")?.contains("bundle identifier") == true)
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        try FileManager.default.removeItem(at: executable)
        XCTAssertTrue(UpdateBundleValidator.validate(app, expectedVersion: "1.2.3")?.contains("executable") == true)
    }

    @MainActor
    func testBusyStagedUpdateWaitsUntilIdleAndDoesNotShutdown() {
        let checker = UpdateChecker(currentVersion: "1.0")
        let token = checker.beginInstallAttempt()
        // A stale attempt cannot overwrite the current attempt's UI state.
        checker.installState = .downloading(progress: 0.7)
        checker.finishStaging(stagedPath: "/staged", token: UUID(), busy: true)
        XCTAssertEqual(checker.installState, .downloading(progress: 0.7))
        checker.finishStaging(stagedPath: "/staged", token: token, busy: true)
        XCTAssertEqual(checker.installState, .readyToInstall(stagedPath: "/staged"))
        var shutdownCalls = 0
        let busyReason: String? = "Recording"
        checker.installState = .readyToInstall(stagedPath: "/staged")
        // A busy staged update stays ready and never calls shutdown.
        checker.install(busyReasonProvider: { busyReason }, shutdown: { shutdownCalls += 1 })
        XCTAssertEqual(shutdownCalls, 0)
        XCTAssertEqual(checker.installState, .readyToInstall(stagedPath: "/staged"))
        checker.install(busyReasonProvider: { nil }, shutdown: { shutdownCalls += 1 })
        XCTAssertEqual(checker.installState, .installing)
    }

    @MainActor
    func testFailedHTTPCheckPreservesPreviouslyDiscoveredRelease() {
        let checker = UpdateChecker(currentVersion: "1.0")
        let prior = GitHubRelease(tagName: "2.0", releaseURL: nil, assetURL: URL(string: "https://example.test/r.zip"))
        checker.latestRelease = prior
        XCTAssertThrowsError(try checker.acceptCheckResponse(data: Data("{}".utf8), statusCode: 429))
        XCTAssertEqual(checker.latestRelease, prior)
    }

    func testHelperScriptUsesSiblingPathsAndRollsBackSafely() {
        let destination = URL(fileURLWithPath: "/Applications/Ripcord.app")
        let staging = URL(fileURLWithPath: "/Applications/.Ripcord-update-abc")
        let app = staging.appendingPathComponent("payload/Ripcord.app")
        let script = UpdateInstallHelper.script(pid: 42, destination: destination, app: app, staging: staging, backupName: ".Ripcord-backup-abc.app")
        XCTAssertTrue(script.contains("BACKUP=\"$(dirname \"$DEST_APP\")/.Ripcord-backup-abc.app\""))
        XCTAssertTrue(script.contains("TEMP_DIR='/Applications/.Ripcord-update-abc'"))
        XCTAssertTrue(script.contains("rm -rf \"$DEST_APP\"\n  if mv \"$BACKUP\" \"$DEST_APP\""))
        XCTAssertTrue(script.contains("if ! open \"$DEST_APP\""))
    }

    @MainActor
    func testDismissedVersionHidesOnlyMatchingBadge() {
        let suite = "UpdateCheckerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let checker = UpdateChecker(defaults: defaults, currentVersion: "v0.16.0")
        checker.latestRelease = GitHubRelease(tagName: "v0.17.0", releaseURL: nil, assetURL: nil)
        XCTAssertTrue(checker.shouldShowBadge)
        checker.dismissCurrentVersion()
        XCTAssertFalse(checker.shouldShowBadge)
        XCTAssertEqual(defaults.string(forKey: "dismissedUpdateVersion"), "v0.17.0")
        let reloaded = UpdateChecker(defaults: defaults, currentVersion: "v0.16.0")
        reloaded.latestRelease = GitHubRelease(tagName: "v0.17.0", releaseURL: nil, assetURL: nil)
        XCTAssertFalse(reloaded.shouldShowBadge)
        checker.latestRelease = GitHubRelease(tagName: "v0.18.0", releaseURL: nil, assetURL: nil)
        XCTAssertTrue(checker.shouldShowBadge)
    }

    @MainActor
    func testManualCheckClearsDismissalAndReportsUpToDate() throws {
        let suite = "UpdateCheckerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let checker = UpdateChecker(defaults: defaults, currentVersion: "0.17.0")
        let sameVersionJSON = #"{"tag_name":"v0.17.0","assets":[]}"#.data(using: .utf8)!
        try checker.acceptCheckResponse(data: sameVersionJSON, statusCode: 200, userInitiated: true)
        XCTAssertEqual(checker.checkState, .upToDate)

        let newerJSON = #"{"tag_name":"v0.18.0","assets":[{"name":"ripcord-v0.18.0.zip","browser_download_url":"https://x/ripcord-v0.18.0.zip"}]}"#.data(using: .utf8)!
        try checker.acceptCheckResponse(data: newerJSON, statusCode: 200, userInitiated: false)
        checker.dismissCurrentVersion()
        XCTAssertFalse(checker.shouldShowBadge)

        try checker.acceptCheckResponse(data: newerJSON, statusCode: 200, userInitiated: true)
        XCTAssertTrue(checker.shouldShowBadge)
        XCTAssertEqual(checker.checkState, .idle)
    }
}
