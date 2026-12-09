import AppKit
import Foundation
import os.log
import SwiftUI

private let logger = Logger(subsystem: "com.vibe.ripcord", category: "UpdateChecker")

struct GitHubRelease: Equatable {
    let tagName: String
    let releaseURL: URL?
    let assetURL: URL?

    static func parse(_ data: Data) throws -> GitHubRelease {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        guard let tag = json["tag_name"] as? String, !tag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NSError(domain: "Update", code: 10, userInfo: [NSLocalizedDescriptionKey: "The release has no tag name."])
        }
        let releaseURL = (json["html_url"] as? String).flatMap(URL.init(string:))
        let assets = json["assets"] as? [[String: Any]] ?? []
        let exactName = "ripcord-\(tag).zip"
        let exact = assets.first { ($0["name"] as? String) == exactName }
        let selected = exact
        let assetURL = (selected?["browser_download_url"] as? String).flatMap(URL.init(string:))
        return GitHubRelease(tagName: tag, releaseURL: releaseURL, assetURL: assetURL)
    }
}

enum InstallState: Equatable {
    case idle
    case downloading(progress: Double?)
    case installing
    case readyToInstall(stagedPath: String)
    case failed(String)
}

extension InstallState {
    var isInstalling: Bool {
        switch self { case .downloading, .installing: true; default: false }
    }
}

enum SelfUpdateEligibility: Equatable {
    case eligible
    case ineligible(String)

    static func check(bundleURL: URL, version: String, fileManager: FileManager = .default) -> SelfUpdateEligibility {
        guard bundleURL.pathExtension == "app" else {
            return .ineligible("Self-update works only when Ripcord is running from an installed .app bundle.")
        }
        guard !version.contains("-") else {
            return .ineligible("Development builds cannot update themselves. Use the install command instead.")
        }
        guard let values = try? bundleURL.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink != true else {
            return .ineligible("Ripcord is installed through a symlink. Use the install command to update it safely.")
        }
        let parent = bundleURL.deletingLastPathComponent()
        guard fileManager.isWritableFile(atPath: parent.path) else {
            return .ineligible("The Ripcord install folder is not writable. Use the install command or move the app to a writable folder.")
        }
        return .eligible
    }
}

enum UpdateBundleValidator {
    static func validate(_ appURL: URL, expectedVersion: String, fileManager: FileManager = .default) -> String? {
        guard appURL.lastPathComponent == "Ripcord.app",
              fileManager.fileExists(atPath: appURL.path) else { return "The release archive does not contain Ripcord.app." }
        guard let rootValues = try? appURL.resourceValues(forKeys: [.isSymbolicLinkKey]) else { return "The downloaded app could not be inspected." }
        guard rootValues.isSymbolicLink != true else { return "Ripcord.app cannot be a symbolic link." }
        let canonicalRoot = appURL.resolvingSymlinksInPath().standardizedFileURL.path
        var traversalFailed = false
        guard let enumerator = fileManager.enumerator(at: appURL, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [], errorHandler: { _, _ in
            traversalFailed = true
            return false
        }) else { return "The downloaded app could not be inspected." }
        for case let item as URL in enumerator {
            guard let values = try? item.resourceValues(forKeys: [.isSymbolicLinkKey]) else { return "The downloaded app could not be inspected." }
            guard values.isSymbolicLink == true else { continue }
            let resolved = item.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolved == canonicalRoot || resolved.hasPrefix(canonicalRoot + "/") else { return "The downloaded app contains a symbolic link that escapes the app bundle." }
            enumerator.skipDescendants()
        }
        guard !traversalFailed else { return "The downloaded app could not be inspected." }
        let infoURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let info = NSDictionary(contentsOf: infoURL),
              info["CFBundleIdentifier"] as? String == "com.vibe.ripcord" else {
            return "The downloaded app has an invalid bundle identifier."
        }
        guard let executableName = info["CFBundleExecutable"] as? String, !executableName.isEmpty,
              let version = info["CFBundleShortVersionString"] as? String,
              VersionComparison.compare(version, expectedVersion) == .orderedSame else { return "The downloaded app version does not match the release." }
        let executable = appURL.appendingPathComponent("Contents/MacOS/Ripcord")
        let declaredExecutable = appURL.appendingPathComponent("Contents/MacOS/\(executableName)")
        guard executableName == "Ripcord", fileManager.isExecutableFile(atPath: executable.path), fileManager.isExecutableFile(atPath: declaredExecutable.path),
              fileManager.isExecutableFile(atPath: appURL.appendingPathComponent("Contents/MacOS/transcribe").path) else {
            return "The downloaded app is missing its executable."
        }
        return nil
    }
}

enum UpdateInstallHelper {
    static func script(pid: Int32, destination: URL, app: URL, staging: URL, backupName: String) -> String {
        func quote(_ value: String) -> String { value.replacingOccurrences(of: "'", with: "'\\''") }
        return """
        PID=\(pid)
        DEST_APP='\(quote(destination.path))'
        NEW_APP='\(quote(app.path))'
        TEMP_DIR='\(quote(staging.path))'
        BACKUP="$(dirname "$DEST_APP")/\(backupName)"
        i=0
        while kill -0 "$PID" 2>/dev/null; do
          [ "$i" -ge 150 ] && { rm -rf "$TEMP_DIR"; exit 1; }
          sleep 0.1
          i=$((i + 1))
        done
        mv "$DEST_APP" "$BACKUP" || { rm -rf "$TEMP_DIR"; exit 1; }
        if ! mv "$NEW_APP" "$DEST_APP"; then
          rm -rf "$DEST_APP"
          if mv "$BACKUP" "$DEST_APP"; then rm -rf "$TEMP_DIR"; exit 1; else exit 2; fi
        fi
        xattr -dr com.apple.quarantine "$DEST_APP" 2>/dev/null || true
        if ! open "$DEST_APP"; then
          rm -rf "$DEST_APP"
          if mv "$BACKUP" "$DEST_APP"; then rm -rf "$TEMP_DIR/payload"; exit 4; else exit 3; fi
        fi
        rm -rf "$TEMP_DIR" "$BACKUP"
        """
    }
}

enum VersionComparison {
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        func components(_ value: String) -> [Int] {
            let core = value.drop(while: { $0 == "v" }).split(separator: "-", maxSplits: 1).first ?? Substring(value)
            return core.split(separator: ".").map { Int($0) ?? 0 }
        }
        let a = components(lhs), b = components(rhs)
        for i in 0..<max(a.count, b.count) {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv { return av < bv ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
}

enum CheckState: Equatable {
    case idle
    case checking
    case upToDate
    case failed(String)
}

@Observable
@MainActor
final class UpdateChecker {
    var latestRelease: GitHubRelease?
    var installState: InstallState = .idle
    private(set) var checkState: CheckState = .idle
    private(set) var dismissedVersion: String?

    private let repo = "unthingable/ripcord"
    private let checkInterval: TimeInterval = 4 * 3600
    private var lastCheck: Date = .distantPast
    private let defaults: UserDefaults
    private let dismissedKey = "dismissedUpdateVersion"
    private let versionOverride: String?
    private var checkResetTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard, currentVersion: String? = nil) {
        self.defaults = defaults
        self.versionOverride = currentVersion
        self.dismissedVersion = defaults.string(forKey: dismissedKey)
    }

    var currentVersion: String { versionOverride ?? Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?" }
    var latestVersion: String? { latestRelease?.tagName }
    var availableUpdate: String? {
        guard let latest = latestVersion, VersionComparison.compare(latest, currentVersion) == .orderedDescending else { return nil }
        return latest
    }
    var shouldShowBadge: Bool { availableUpdate != nil && dismissedVersion != availableUpdate }
    var installCommand: String { "curl -fsSL https://raw.githubusercontent.com/\(repo)/main/install.sh | bash" }

    func dismissCurrentVersion() {
        guard let latest = availableUpdate else { return }
        dismissedVersion = latest
        defaults.set(latest, forKey: dismissedKey)
    }

    func checkIfNeeded() {
        guard Date().timeIntervalSince(lastCheck) > checkInterval else { return }
        Task { await check() }
    }

    func checkManually() {
        guard checkState != .checking else { return }
        checkResetTask?.cancel()
        checkState = .checking
        Task { await check(userInitiated: true) }
    }

    func check(userInitiated: Bool = false) async {
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else {
            if userInitiated { finishManualCheck(error: "Invalid release URL.") }
            return
        }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw NSError(domain: "Update", code: (response as? HTTPURLResponse)?.statusCode ?? -1, userInfo: [NSLocalizedDescriptionKey: "Update check returned an unsuccessful HTTP response."])
            }
            try acceptCheckResponse(data: data, statusCode: http.statusCode, userInitiated: userInitiated)
            if let update = availableUpdate { logger.info("Update available: \(update)") }
        } catch {
            logger.error("Update check failed: \(error.localizedDescription)")
            if userInitiated { finishManualCheck(error: error.localizedDescription) }
        }
    }

    func acceptCheckResponse(data: Data, statusCode: Int, userInitiated: Bool = false) throws {
        guard (200..<300).contains(statusCode) else {
            throw NSError(domain: "Update", code: statusCode, userInfo: [NSLocalizedDescriptionKey: "Update check returned HTTP \(statusCode)."])
        }
        let release = try GitHubRelease.parse(data)
        latestRelease = release
        lastCheck = Date()
        if userInitiated {
            if availableUpdate != nil {
                dismissedVersion = nil
                defaults.removeObject(forKey: dismissedKey)
                checkState = .idle
            } else {
                checkState = .upToDate
                scheduleCheckStateReset(after: 4)
            }
        }
    }

    private func finishManualCheck(error: String) {
        checkState = .failed(error)
        scheduleCheckStateReset(after: 5)
    }

    private func scheduleCheckStateReset(after seconds: UInt64) {
        checkResetTask?.cancel()
        checkResetTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard !Task.isCancelled, let self, self.checkState != .checking else { return }
            self.checkState = .idle
        }
    }

    func eligibility(bundleURL: URL = Bundle.main.bundleURL, version: String? = nil, fileManager: FileManager = .default) -> SelfUpdateEligibility {
        SelfUpdateEligibility.check(bundleURL: bundleURL, version: version ?? currentVersion, fileManager: fileManager)
    }

    func install(busyReasonProvider: @escaping @MainActor () -> String? = { nil }, shutdown: @escaping () -> Void) {
        guard !installState.isInstalling else { return }
        if case .readyToInstall(let path) = installState {
            guard busyReasonProvider() == nil else { return }
            let token = beginInstallAttempt()
            installState = .installing
            Task { await commitInstall(stagedPath: URL(fileURLWithPath: path), token: token, busyReasonProvider: busyReasonProvider, shutdown: shutdown) }
            return
        }
        guard installState == .idle || isFailed,
              let release = latestRelease, let url = release.assetURL else { return }
        guard case .eligible = eligibility() else { return }
        let token = beginInstallAttempt()
        installState = .downloading(progress: nil)
        Task { await downloadAndInstall(url: url, tag: release.tagName, token: token, busyReasonProvider: busyReasonProvider, shutdown: shutdown) }
    }

    private var activeInstallToken: UUID?
    func beginInstallAttempt() -> UUID {
        let token = UUID()
        activeInstallToken = token
        return token
    }

    private var isFailed: Bool { if case .failed = installState { return true }; return false }

    private func downloadAndInstall(url: URL, tag: String, token: UUID, busyReasonProvider: @escaping @MainActor () -> String?, shutdown: @escaping () -> Void) async {
        let delegate = UpdateDownloadDelegate { [weak self] progress in
            Task { @MainActor in
                guard let self, self.activeInstallToken == token, case .downloading = self.installState else { return }
                self.installState = .downloading(progress: progress)
            }
        }
        var staging: URL?
        do {
            let (downloadURL, response) = try await URLSession.shared.download(from: url, delegate: delegate)
            guard activeInstallToken == token else { return }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw NSError(domain: "Update", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Download failed (HTTP \(http.statusCode))."])
            }
            installState = .installing
            let fm = FileManager.default
            let destination = Bundle.main.bundleURL
            let temp = destination.deletingLastPathComponent().appendingPathComponent(".Ripcord-update-\(UUID().uuidString)", isDirectory: true)
            staging = temp
            try fm.createDirectory(at: temp, withIntermediateDirectories: false)
            let payload = temp.appendingPathComponent("payload", isDirectory: true)
            try fm.createDirectory(at: payload, withIntermediateDirectories: false)
            let archive = temp.appendingPathComponent("release.zip")
            try FileManager.default.moveItem(at: downloadURL, to: archive)
            let extract = Process()
            extract.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            extract.arguments = ["-xk", archive.path, payload.path]
            try extract.run(); extract.waitUntilExit()
            guard extract.terminationStatus == 0 else { throw NSError(domain: "Update", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not extract the release archive."]) }
            let app = payload.appendingPathComponent("Ripcord.app")
            if let error = UpdateBundleValidator.validate(app, expectedVersion: tag) { throw NSError(domain: "Update", code: 2, userInfo: [NSLocalizedDescriptionKey: error]) }
            guard case .eligible = eligibility(bundleURL: destination) else { throw NSError(domain: "Update", code: 3, userInfo: [NSLocalizedDescriptionKey: "The app is no longer eligible for self-update."]) }
            if busyReasonProvider() != nil {
                finishStaging(stagedPath: temp.path, token: token, busy: true)
                return
            }
            try prepareAndLaunch(stagedPath: temp, destination: destination, app: app, token: token, busyReasonProvider: busyReasonProvider, shutdown: shutdown)
            staging = nil
        } catch {
            if activeInstallToken == token { installState = .failed(error.localizedDescription) }
        }
        if let staging { try? FileManager.default.removeItem(at: staging) }
    }

    func finishStaging(stagedPath: String, token: UUID? = nil, busy: Bool) {
        guard token == nil || activeInstallToken == token else { return }
        installState = busy ? .readyToInstall(stagedPath: stagedPath) : .installing
    }

    private func commitInstall(stagedPath: URL, token: UUID, busyReasonProvider: @escaping @MainActor () -> String?, shutdown: @escaping () -> Void) async {
        do {
            guard activeInstallToken == token else { return }
            guard busyReasonProvider() == nil else { installState = .readyToInstall(stagedPath: stagedPath.path); return }
            let destination = Bundle.main.bundleURL
            try prepareAndLaunch(stagedPath: stagedPath, destination: destination, app: stagedPath.appendingPathComponent("payload/Ripcord.app"), token: token, busyReasonProvider: busyReasonProvider, shutdown: shutdown)
        } catch {
            try? FileManager.default.removeItem(at: stagedPath)
            if activeInstallToken == token { installState = .failed(error.localizedDescription) }
        }
    }

    private func prepareAndLaunch(stagedPath temp: URL, destination: URL, app: URL, token: UUID, busyReasonProvider: @escaping @MainActor () -> String?, shutdown: @escaping () -> Void) throws {
            let helper = UpdateInstallHelper.script(pid: ProcessInfo.processInfo.processIdentifier, destination: destination, app: app, staging: temp, backupName: ".Ripcord-backup-\(UUID().uuidString).app")
            let script = temp.appendingPathComponent("install.sh")
            try helper.write(to: script, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [script.path]
            process.standardInput = FileHandle.nullDevice
            let log = temp.appendingPathComponent("install.log")
            try Data().write(to: log)
            process.standardOutput = try FileHandle(forWritingTo: log)
            process.standardError = try FileHandle(forWritingTo: log)
            guard activeInstallToken == token, busyReasonProvider() == nil else { throw NSError(domain: "Update", code: 4, userInfo: [NSLocalizedDescriptionKey: "Update paused because Ripcord became busy."]) }
            try process.run()
            shutdown()
            NSApplication.shared.terminate(nil)
    }
}

private final class UpdateDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let onProgress: (Double?) -> Void
    init(onProgress: @escaping (Double?) -> Void) { self.onProgress = onProgress }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        onProgress(totalBytesExpectedToWrite > 0 ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : nil)
    }
}

@MainActor
struct UpdatePopover: View {
    var checker: UpdateChecker
    @Bindable var manager: RecordingManager
    var onDismiss: () -> Void = {}

    private var busyReason: String? {
        if manager.state == .recording || manager.state == .paused { return "Finish recording to update." }
        if manager.isFinalizingRecording { return "Wait for recording to finish saving." }
        if manager.isApplyingLatestRecordingEdit { return "Wait for the recording edit to finish." }
        if manager.isEditingLatestRecording { return "Finish or cancel the recording edit to update." }
        if manager.transcriptionService.isTranscribing { return "Wait for transcription to finish." }
        if manager.liveTranscriptIsActive { return "Stop Live Transcript to update." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("v\(checker.currentVersion) → \(checker.availableUpdate ?? checker.latestVersion ?? "")")
                .font(.headline)
            if let url = checker.latestRelease?.releaseURL {
                Link("Release Notes", destination: url)
            }
            switch checker.installState {
            case .downloading(let progress):
                if let progress {
                    HStack {
                        ProgressView(value: progress)
                        Text("\(Int(progress * 100))%")
                            .font(.caption)
                            .monospacedDigit()
                    }
                } else {
                    Text("Downloading…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case .installing:
                Text("Installing update…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .failed(let message):
                Text(message).font(.caption).foregroundStyle(.red)
                Button("Retry") { checker.install(busyReasonProvider: { busyReason }, shutdown: { manager.shutdown() }) }
                    .disabled(busyReason != nil)
            case .readyToInstall:
                Text("Update Ready — Restart when idle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Restart to Update") { checker.install(busyReasonProvider: { busyReason }, shutdown: { manager.shutdown() }) }
                    .disabled(busyReason != nil)
            case .idle:
                if case .ineligible(let reason) = checker.eligibility() {
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                    Button("Copy Install Command") { copyCommand() }
                } else {
                    Button("Update & Restart") { checker.install(busyReasonProvider: { busyReason }, shutdown: { manager.shutdown() }) }
                        .disabled(busyReason != nil || checker.latestRelease?.assetURL == nil)
                }
            }
            if let busyReason { Text(busyReason).font(.caption).foregroundStyle(.secondary) }
            Button("Later") {
                checker.dismissCurrentVersion()
                onDismiss()
            }
            .disabled(checker.availableUpdate == nil)
        }
        .padding(12)
        .frame(width: 260, alignment: .leading)
        .transaction { $0.animation = nil; $0.disablesAnimations = true }
    }

    private func copyCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(checker.installCommand, forType: .string)
    }
}
