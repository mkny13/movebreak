import AppKit
import Foundation

struct UpdateDownloadOperation {
    let resume: () -> Void
    let cancel: () -> Void
}

/// Synchronous staging boundary around URLSession's callback-based download API. The caller
/// runs this off the main thread. Cancellation must eventually invoke the supplied completion,
/// allowing a timeout to drain the callback before staging cleanup begins.
final class UpdateDownloader {
    typealias Completion = (URL?, URLResponse?, Error?) -> Void
    typealias StartOperation = (URLRequest, @escaping Completion) -> UpdateDownloadOperation

    private enum Outcome {
        case success
        case failure(String)
    }

    private final class CompletionState {
        private let lock = NSLock()
        private var outcome: Outcome?
        let callbackFinished = DispatchSemaphore(value: 0)

        func finish(
            tempURL: URL?,
            response: URLResponse?,
            error: Error?,
            destination: URL
        ) {
            defer { callbackFinished.signal() }
            lock.withLock {
                guard outcome == nil else { return }

                if let error {
                    removeDestination(destination)
                    outcome = .failure(error.localizedDescription)
                    return
                }
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode),
                      let tempURL else {
                    removeDestination(destination)
                    outcome = .failure("bad download response")
                    return
                }
                do {
                    try FileManager.default.moveItem(at: tempURL, to: destination)
                    outcome = .success
                } catch {
                    removeDestination(destination)
                    outcome = .failure("couldn't save download: \(error.localizedDescription)")
                }
            }
        }

        func claimTimeout(destination: URL, timeout: TimeInterval) -> Bool {
            lock.withLock {
                guard outcome == nil else { return false }
                removeDestination(destination)
                outcome = .failure("download timed out after \(Self.timeoutDescription(timeout)) seconds")
                return true
            }
        }

        var failure: String? {
            lock.withLock {
                guard case .failure(let message) = outcome else { return nil }
                return message
            }
        }

        private func removeDestination(_ destination: URL) {
            try? FileManager.default.removeItem(at: destination)
        }

        private static func timeoutDescription(_ timeout: TimeInterval) -> String {
            timeout.rounded(.towardZero) == timeout
                ? String(Int(timeout))
                : String(format: "%g", timeout)
        }
    }

    private let timeout: TimeInterval
    private let startOperation: StartOperation

    init(timeout: TimeInterval = 120, startOperation: @escaping StartOperation = UpdateDownloader.urlSessionOperation) {
        self.timeout = timeout
        self.startOperation = startOperation
    }

    func download(from url: URL, to destination: URL) -> String? {
        var request = URLRequest(url: url)
        request.setValue("MoveBreak-Updater", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 60

        let state = CompletionState()
        let operation = startOperation(request) { tempURL, response, error in
            state.finish(tempURL: tempURL, response: response, error: error, destination: destination)
        }
        operation.resume()

        if state.callbackFinished.wait(timeout: .now() + timeout) == .timedOut {
            if state.claimTimeout(destination: destination, timeout: timeout) {
                operation.cancel()
            }
            // If completion won at the deadline, it may still be finishing its destination
            // move. If timeout won, cancellation completion must be observed. Either way,
            // staging cleanup cannot race callback-owned filesystem work after this wait.
            state.callbackFinished.wait()
        }
        return state.failure
    }

    private static func urlSessionOperation(
        request: URLRequest,
        completion: @escaping Completion
    ) -> UpdateDownloadOperation {
        let task = URLSession.shared.downloadTask(with: request, completionHandler: completion)
        return UpdateDownloadOperation(resume: { task.resume() }, cancel: { task.cancel() })
    }
}

/// Checks GitHub Releases for a newer MoveBreak build and installs it in place once the
/// app is idle. No external dependencies — this project can't use SwiftPM (see
/// scripts/build_app.sh), so this is plain URLSession/Process/Security.
///
/// The app has no fixed install location (install_login_item.sh points a LaunchAgent at
/// wherever it was built), so every install replaces the bundle at its own
/// `Bundle.main.bundlePath` rather than assuming /Applications.
final class Updater {
    static let shared = Updater()
    private let downloader: UpdateDownloader

    init(downloader: UpdateDownloader = UpdateDownloader()) {
        self.downloader = downloader
    }

    /// Set by AppDelegate. Installing only proceeds while this returns true, so an update
    /// never interrupts an active prompt or routine.
    var isSafeToInstall: (() -> Bool)?

    static let defaultRepo = "mkny13/movebreak"
    static let defaultAssetName = "MoveBreak.app.zip"
    let repo: String = defaultRepo
    let assetName: String = defaultAssetName
    private let checkInterval: TimeInterval = 24 * 60 * 60

    private let installRetryInterval: TimeInterval = 60 * 60

    private(set) var checkTimer: Timer?
    private var isBusy = false
    private var stagedAppURL: URL?
    private var stagedVersion: String?
    private var nextInstallAttempt = Date.distantPast

    /// Injectable for offline testing.
    var runningSignerInspector: () -> Result<CodeSigningIdentity, Error> = {
        CodeSigningPolicy.inspectRunningApp()
    }
    var now: () -> Date = Date.init
    var replaceBundle: (_ current: URL, _ staged: URL) throws -> Void = { current, staged in
        try FileManager.default.replaceItem(
            at: current, withItemAt: staged, backupItemName: nil, options: [], resultingItemURL: nil
        )
    }
    var openInstalledApp: (URL, @escaping (Error?) -> Void) -> Void = { appURL, completion in
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, error in completion(error) }
    }

    func start() {
        let runningSignerResult = runningSignerInspector()
        if case .success(let identity) = runningSignerResult, identity.isAdHoc || identity.leafCertificateData == nil {
            let reason = identity.isAdHoc ? "running build is ad-hoc signed" : "running build has no signing certificate"
            log("automatic installation is disabled: \(reason) (requires \"MoveBreak Signing\" certificate)")
            return
        }

        checkForUpdate()
        startCheckTimer()
    }

    func startCheckTimer() {
        checkTimer = Timer.scheduledTimer(withTimeInterval: checkInterval, repeats: true) { [weak self] _ in
            self?.checkForUpdate()
        }
        checkTimer?.tolerance = 60
    }

    /// Cheap to call often — a no-op unless a verified update is staged and now is a safe
    /// moment to install it.
    func installStagedUpdateIfPossible() {
        guard !isBusy, let stagedAppURL, now() >= nextInstallAttempt, isSafeToInstall?() == true else { return }
        guard FileManager.default.fileExists(atPath: stagedAppURL.path) else {
            log("staged update is missing — will stage it again at the next check")
            setStagedApp(nil, version: nil)
            return
        }
        performSwapAndRelaunch(from: stagedAppURL)
    }

    /// The one place the staged app changes. A forgotten version can be staged again.
    func setStagedApp(_ appURL: URL?, version: String?) {
        stagedAppURL = appURL
        stagedVersion = version
        nextInstallAttempt = .distantPast
    }

    var hasStagedApp: Bool { stagedAppURL != nil }

    private var onCheckFinished: (() -> Void)?

    // MARK: - Check

    /// Public so a `--check-update-now` debug invocation can trigger it directly instead
    /// of waiting for the timer.
    func checkForUpdate(completion: (() -> Void)? = nil) {
        guard !isBusy else {
            completion?()
            return
        }
        isBusy = true
        onCheckFinished = completion

        let runningSignerResult = runningSignerInspector()
        guard case .success(let identity) = runningSignerResult, !identity.isAdHoc, identity.leafCertificateData != nil else {
            let reason: String
            if case .success(let id) = runningSignerResult, id.isAdHoc {
                reason = "running build is ad-hoc signed"
            } else {
                reason = "running build has no signing certificate"
            }
            finishCheck(log: "automatic installation is disabled: \(reason) (requires \"MoveBreak Signing\" certificate)")
            return
        }

        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        // GitHub's API 403s requests with no User-Agent.
        request.setValue("MoveBreak-Updater", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            onMain {
                guard let self else { return }
                self.handleLatestRelease(data: data, response: response, error: error, runningSigner: identity)
            }
        }.resume()
    }

    private func handleLatestRelease(
        data: Data?,
        response: URLResponse?,
        error: Error?,
        runningSigner: CodeSigningIdentity
    ) {
        if let error {
            finishCheck(log: "check failed: \(error.localizedDescription)")
            return
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), let data else {
            finishCheck(log: "check failed: bad response")
            return
        }
        guard let release = try? JSONDecoder().decode(GitHubRelease.self, from: data) else {
            finishCheck(log: "check failed: couldn't decode release")
            return
        }

        let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        let candidate: ReleaseCandidate
        do {
            candidate = try ReleaseValidation.validateRelease(
                release: release,
                repo: repo,
                assetName: assetName,
                currentVersion: currentVersion
            )
        } catch {
            finishCheck(log: "check failed: \(error.localizedDescription)")
            return
        }

        guard stagedVersion != candidate.tagName else {
            finishCheck(log: nil)
            return
        }

        log("found \(candidate.tagName), currently on \(currentVersion) — staging")
        // Staging wipes the previous workspace, including any older app still waiting there.
        setStagedApp(nil, version: nil)
        stage(candidate: candidate, runningSigner: runningSigner)
    }

    private func finishCheck(log message: String?) {
        if let message { log(message) }
        isBusy = false
        let callback = onCheckFinished
        onCheckFinished = nil
        callback?()
    }

    // MARK: - Stage

    // Only this offline fixture can inject operations; production callers cannot select
    // commands or bypass trust policy. Both paths use the same private orchestration.
    static func runStagingFixture(directory: URL, failingAt: String?)
        -> (events: [String], cleanupCount: Int, appURL: URL?) {
        var events: [String] = []
        var cleanupCount = 0
        func record(_ name: String) throws {
            events.append(name)
            if failingAt == name { throw StagingFailure(message: name) }
        }
        let operations = StageOperations(
            prepare: {
                try record("prepare")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                return directory
            },
            download: { _ in try record("download") },
            archive: { try record("archive"); return $0.appendingPathComponent("canonical.zip") },
            digest: { _ in try record("digest") },
            extract: { _, root in
                try record("extract")
                try FileManager.default.createDirectory(
                    at: root.appendingPathComponent("MoveBreak.app"), withIntermediateDirectories: true)
            },
            tree: { _ in try record("tree") },
            removeArchive: { _ in events.append("removeArchive") },
            containment: { _, _ in try record("containment") },
            metadata: { _ in try record("metadata") },
            signature: { _ in try record("signature") },
            continuity: { _ in try record("continuity") },
            quarantine: { _ in try record("quarantine") },
            cleanup: { root in
                cleanupCount += 1
                try? FileManager.default.removeItem(at: root)
            }
        )
        let outcome = downloadAndVerify(operations: operations)
        if case .success(let appURL) = outcome { return (events, cleanupCount, appURL) }
        return (events, cleanupCount, nil)
    }

    private struct StagingFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct StageOperations {
        let prepare: () throws -> URL
        let download: (URL) throws -> Void
        let archive: (URL) throws -> URL
        let digest: (URL) throws -> Void
        let extract: (URL, URL) throws -> Void
        let tree: (URL) throws -> Void
        let removeArchive: (URL) -> Void
        let containment: (URL, URL) throws -> Void
        let metadata: (URL) throws -> Void
        let signature: (URL) throws -> Void
        let continuity: (URL) throws -> Void
        let quarantine: (URL) throws -> Void
        let cleanup: (URL) -> Void
    }

    private enum StageOutcome {
        case success(URL)
        case failure(String)
    }

    private func stage(candidate: ReleaseCandidate, runningSigner: CodeSigningIdentity) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let outcome = self.downloadAndVerify(candidate: candidate, runningSigner: runningSigner)
            onMain {
                switch outcome {
                case .success(let appURL):
                    self.setStagedApp(appURL, version: candidate.tagName)
                    self.log("staged \(candidate.tagName), will install once idle")
                case .failure(let message):
                    self.log("stage failed: \(message)")
                }
                self.isBusy = false
                let callback = self.onCheckFinished
                self.onCheckFinished = nil
                callback?()
            }
        }
    }

    /// Runs entirely on a background queue with fixed production operations.
    private func downloadAndVerify(candidate: ReleaseCandidate, runningSigner: CodeSigningIdentity) -> StageOutcome {
        Self.downloadAndVerify(operations: productionStageOperations(candidate: candidate, runningSigner: runningSigner))
    }

    private static func downloadAndVerify(operations: StageOperations) -> StageOutcome {
        do {
            let stagingDir = try operations.prepare()
            var retainWorkspace = false
            defer {
                if !retainWorkspace { operations.cleanup(stagingDir) }
            }
            let archive = try downloadAndValidateArchive(in: stagingDir, operations: operations)
            let appURL = try extractAndValidateBundle(archive: archive, in: stagingDir, operations: operations)
            try verifyTrustAndRemoveQuarantine(appURL: appURL, operations: operations)
            retainWorkspace = true
            return .success(appURL)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    private func prepareSecureWorkspace() throws -> URL {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw StagingFailure(message: "no Application Support directory")
        }
        let requestedUpdatesRoot = appSupport.appendingPathComponent("MoveBreak/Updates", isDirectory: true)
        let updatesRoot: URL
        do {
            updatesRoot = try StagingPathValidation.prepareSecureDirectory(
                at: requestedUpdatesRoot, containedIn: appSupport
            )
        } catch {
            throw StagingFailure(message: "could not prepare updates root: \(error.localizedDescription)")
        }
        // Drop staging directories from previous checks so these don't accumulate.
        StagingPathValidation.cleanStagingRoot(at: updatesRoot)
        let requestedStagingDir = updatesRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            return try StagingPathValidation.prepareSecureDirectory(
                at: requestedStagingDir, containedIn: updatesRoot
            )
        } catch {
            throw StagingFailure(message: "could not create staging directory: \(error.localizedDescription)")
        }
    }

    private static func downloadAndValidateArchive(in stagingDir: URL, operations: StageOperations) throws -> URL {
        try operations.download(stagingDir)
        let archive = try operations.archive(stagingDir)
        try operations.digest(archive)
        return archive
    }

    private static func extractAndValidateBundle(
        archive: URL, in stagingDir: URL, operations: StageOperations
    ) throws -> URL {
        try operations.extract(archive, stagingDir)
        try operations.tree(stagingDir)
        operations.removeArchive(archive)
        let appURL = stagingDir.appendingPathComponent("MoveBreak.app")
        try operations.containment(appURL, stagingDir)
        try operations.metadata(appURL)
        return appURL
    }

    private static func verifyTrustAndRemoveQuarantine(appURL: URL, operations: StageOperations) throws {
        try operations.signature(appURL)
        try operations.continuity(appURL)
        // URLSession downloads carry quarantine. Clear it only after all trust checks.
        try operations.quarantine(appURL)
    }

    private func productionStageOperations(
        candidate: ReleaseCandidate, runningSigner: CodeSigningIdentity
    ) -> StageOperations {
        let fm = FileManager.default
        let expectedBundleID = Bundle.main.bundleIdentifier ?? "com.mike.movebreak"
        let expectedExecutable = (Bundle.main.infoDictionary?["CFBundleExecutable"] as? String) ?? "MoveBreak"
        return StageOperations(
            prepare: { try self.prepareSecureWorkspace() },
            download: { stagingDir in
                if let error = self.downloader.download(
                    from: candidate.downloadURL, to: stagingDir.appendingPathComponent(self.assetName)
                ) { throw StagingFailure(message: error) }
            },
            archive: { stagingDir in
                try StagingPathValidation.validateArchive(
                    at: stagingDir.appendingPathComponent(self.assetName), stagingDir: stagingDir)
            },
            digest: { try ArchiveDigestValidation.verifyArchive(at: $0, expectedHexDigest: candidate.expectedDigest) },
            extract: Self.extractArchive,
            tree: { try StagingPathValidation.validateExtractedTree(in: $0) },
            removeArchive: { try? fm.removeItem(at: $0) },
            containment: { appURL, stagingDir in
                try StagingPathValidation.validateContainment(
                    appURL: appURL, stagingDir: stagingDir, expectedExecutable: expectedExecutable)
            },
            metadata: { appURL in
                try BundleMetadataValidation.validateBundleMetadata(
                    appURL: appURL, expectedBundleID: expectedBundleID,
                    expectedExecutable: expectedExecutable, releaseTag: candidate.tagName)
            },
            signature: { try CodeSigningPolicy.verifyStrictCodeSignature(at: $0) },
            continuity: { appURL in
                guard case .success(let candidateSigner) = CodeSigningPolicy.inspect(at: appURL) else {
                    throw SigningTrustError.candidateSignatureInvalid("could not read code signature information")
                }
                try CodeSigningPolicy.verifySignerContinuity(running: runningSigner, candidate: candidateSigner)
            },
            quarantine: { appURL in
                guard UpdateToolCommand.removeQuarantine(bundle: appURL).run().isSuccess else {
                    throw StagingFailure(message: "couldn't clear quarantine flag")
                }
            },
            cleanup: { try? fm.removeItem(at: $0) }
        )
    }

    private static func extractArchive(_ archive: URL, into stagingDir: URL) throws {
        let result = UpdateToolCommand.extractArchive(archive: archive, destination: stagingDir).run()
        guard result.isSuccess else {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw StagingFailure(message: "couldn't unzip download: \(detail.isEmpty ? "exit code \(result.exitCode)" : detail)")
        }
    }

    // MARK: - Install

    private func performSwapAndRelaunch(from stagedURL: URL) {
        isBusy = true // Also keeps the daily check from overlapping the install.

        let currentURL = URL(fileURLWithPath: Bundle.main.bundlePath)
        do {
            try replaceBundle(currentURL, stagedURL)
        } catch {
            log("install failed: \(error.localizedDescription) — will retry in an hour or later, once idle")
            nextInstallAttempt = now().addingTimeInterval(installRetryInterval)
            isBusy = false
            return
        }

        log("installed \(stagedVersion ?? "update"), relaunching")
        setStagedApp(nil, version: nil)
        relaunch(at: currentURL)
    }

    private func relaunch(at appURL: URL) {
        openInstalledApp(appURL) { [weak self] error in
            onMain {
                guard let self else { return }
                if let error {
                    self.log("relaunch failed: \(error.localizedDescription)")
                    self.isBusy = false
                    return
                }
                // Give the new instance a moment to fully start — claim the status item,
                // register its RemoteControl listener — before this one exits.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    NSApplication.shared.terminate(nil)
                }
            }
        }
    }

    // MARK: - Helpers

    private func log(_ message: String) {
        FileHandle.standardError.write(Data("[Updater] \(message)\n".utf8))
    }
}
