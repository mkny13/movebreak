import Darwin
import Foundation

enum UpdateSelfTests {
    private static func runStagingOrderCases() -> Int {
        let reporter = SelfTestReporter()
        let steps = ["prepare", "download", "archive", "digest", "extract", "tree",
                     "removeArchive", "containment", "metadata", "signature", "continuity", "quarantine"]
        let outcomes: [(String, [String?])] = [
            ("download failure", ["download"]),
            ("archive/digest failure", ["archive", "digest"]),
            ("extraction/tree failure", ["extract", "tree"]),
            ("bundle/signing failure", ["containment", "metadata", "signature", "continuity"]),
            ("quarantine failure", ["quarantine"]),
            ("success", [nil])
        ]
        for (outcome, failures) in outcomes {
            for failure in failures {
                let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-stage-order")
                do {
                    try fixture.create()
                    let directory = fixture.url.appendingPathComponent("stage", isDirectory: true)
                    let result = Updater.runStagingFixture(directory: directory, failingAt: failure)
                    let expected = failure.map { Array(steps.prefix(through: steps.firstIndex(of: $0)!)) }
                        ?? steps
                    let label = "staging \(outcome) at \(failure ?? "completion")"
                    reporter.check("\(label) exact order and stop on failure", result.events == expected)
                    reporter.check("\(label) cleanup exactly once or retain success",
                                   result.cleanupCount == (failure == nil ? 0 : 1))
                    reporter.check("\(label) outcome and content lifetime",
                                   result.appURL == (failure == nil ? directory.appendingPathComponent("MoveBreak.app") : nil)
                                   && FileManager.default.fileExists(atPath: directory.path) == (failure == nil)
                                   && FileManager.default.fileExists(atPath: directory.appendingPathComponent("MoveBreak.app").path) == (failure == nil))
                    try fixture.cleanup()
                } catch {
                    reporter.check("staging fixture setup/cleanup", false, detail: "\(error)")
                }
            }
        }
        return reporter.failureCount
    }

    /// Every replacement and relaunch is injected: no real bundle is touched.
    private static func runInstallRetryCases() -> Int {
        let reporter = SelfTestReporter()
        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-install-retry")
        do {
            try fixture.create()
            var clock = Date(timeIntervalSince1970: 1_800_000_000)
            var attempts = 0
            var failure: Error? = CocoaError(.fileWriteNoPermission)
            var relaunches = 0
            let updater = Updater()
            updater.now = { clock }
            updater.isSafeToInstall = { true }
            updater.replaceBundle = { _, _ in
                attempts += 1
                if let failure { throw failure }
            }
            updater.openInstalledApp = { _, completion in
                relaunches += 1
                completion(CocoaError(.executableLoad))
            }
            updater.startCheckTimer()
            defer { updater.checkTimer?.invalidate() }
            let timer = updater.checkTimer
            let dailyCheck = timer?.fireDate

            updater.setStagedApp(fixture.url, version: "v9.9")
            let polled = try SelfTestSupport.captureOutput {
                for _ in 0..<3 {
                    updater.installStagedUpdateIfPossible()
                    clock.addTimeInterval(2)
                }
            }
            reporter.check("failed install is not retried on every poll", attempts == 1)
            reporter.check("failed install is logged once, not on every poll",
                           polled.stderr.components(separatedBy: "[Updater] install failed:").count == 2)
            reporter.check("failed install keeps the staged app", updater.hasStagedApp)
            clock.addTimeInterval(60 * 60)
            let retried = try SelfTestSupport.captureOutput {
                updater.installStagedUpdateIfPossible()
            }
            reporter.check("failed install is retried after the delay", attempts == 2)
            reporter.check("failed retry is logged", retried.stderr.contains("[Updater] install failed:"))

            updater.setStagedApp(fixture.url.appendingPathComponent("gone.app"), version: "v9.9")
            let missing = try SelfTestSupport.captureOutput {
                updater.installStagedUpdateIfPossible()
            }
            reporter.check("missing staged app is forgotten without an install attempt",
                           attempts == 2 && !updater.hasStagedApp)
            reporter.check("missing staged app is logged",
                           missing.stderr.contains("[Updater] staged update is missing"))

            failure = nil
            updater.setStagedApp(fixture.url, version: "v9.9")
            let relaunched = try SelfTestSupport.captureOutput {
                updater.installStagedUpdateIfPossible()
                updater.installStagedUpdateIfPossible()
            }
            reporter.check("failed relaunch does not reinstall the consumed app",
                           attempts == 3 && relaunches == 1 && !updater.hasStagedApp)
            reporter.check("install and failed relaunch are logged",
                           relaunched.stderr.contains("[Updater] installed v9.9, relaunching")
                           && relaunched.stderr.contains("[Updater] relaunch failed:"))
            reporter.check("installs never stop or postpone the daily check",
                           timer?.isValid == true && updater.checkTimer === timer && timer?.fireDate == dailyCheck)
        } catch {
            reporter.check("install retry fixture", false, detail: "\(error)")
        }
        try? fixture.cleanup()
        return reporter.failureCount
    }

    // MARK: - External Process and Pipe Lifecycle Cases

    private static func runProcessRunnerCases() -> Int {
        let reporter = SelfTestReporter()

        let runner = ProcessRunner(
            terminationGracePeriod: 0.15,
            forceKillGracePeriod: 0.5,
            maximumWaitInterval: 0.02
        )

        let normal = runner.run(
            executable: "/bin/sh",
            arguments: ["-c", "printf 'normal stdout'; printf 'normal stderr' >&2"],
            timeout: 2
        )
        reporter.check(
            "process runner captures normal stdout and stderr",
            normal.isSuccess && normal.stdout == "normal stdout" && normal.stderr == "normal stderr"
        )

        let silentStart = ProcessInfo.processInfo.systemUptime
        let silent = runner.run(executable: "/usr/bin/true", arguments: [], timeout: 2)
        let silentDuration = ProcessInfo.processInfo.systemUptime - silentStart
        reporter.check(
            "silent short-lived process completes promptly",
            silent.isSuccess
                && silent.stdout.isEmpty
                && silent.stderr.isEmpty
                && silentDuration < 0.5,
            detail: String(format: "completed in %.3fs", silentDuration)
        )

        let staggered = runner.run(
            executable: "/bin/sh",
            arguments: [
                "-c",
                "printf 'out-1\\n'; sleep 0.03; printf 'err-1\\n' >&2; "
                    + "sleep 0.03; printf 'out-2\\n'; sleep 0.03; printf 'err-2\\n' >&2"
            ],
            timeout: 2
        )
        reporter.check(
            "staggered stdout and stderr are captured completely",
            staggered.isSuccess
                && staggered.stdout == "out-1\nout-2\n"
                && staggered.stderr == "err-1\nerr-2\n"
        )

        let nonzero = runner.run(
            executable: "/bin/sh",
            arguments: ["-c", "printf 'failure detail' >&2; exit 23"],
            timeout: 2
        )
        reporter.check(
            "process runner preserves nonzero exit and stderr",
            !nonzero.timedOut && nonzero.exitCode == 23 && nonzero.stderr == "failure detail"
        )

        let missing = runner.run(
            executable: "/definitely/missing/movebreak-test-executable",
            arguments: [],
            timeout: 0.1
        )
        reporter.check(
            "missing executable returns structured launch failure",
            !missing.timedOut
                && missing.exitCode == ProcessResult.unavailableExitCode
                && !missing.stderr.isEmpty
        )

        let noisyCommand = """
        i=0
        while [ "$i" -lt 5000 ]; do
          printf 'stdout-%05d-xxxxxxxxxxxxxxxx\n' "$i"
          printf 'stderr-%05d-yyyyyyyyyyyyyyyy\n' "$i" >&2
          i=$((i + 1))
        done
        """
        let noisy = runner.run(
            executable: "/bin/sh",
            arguments: ["-c", noisyCommand],
            timeout: 5
        )
        reporter.check(
            "high-volume stdout and stderr drain without truncation",
            noisy.isSuccess
                && noisy.stdout.contains("stdout-00000-")
                && noisy.stdout.contains("stdout-04999-")
                && noisy.stderr.contains("stderr-00000-")
                && noisy.stderr.contains("stderr-04999-")
                && noisy.stdout.split(separator: "\n").count == 5000
                && noisy.stderr.split(separator: "\n").count == 5000,
            detail: "stdout=\(noisy.stdout.utf8.count) bytes stderr=\(noisy.stderr.utf8.count) bytes"
        )

        let boundedRunner = ProcessRunner(
            terminationGracePeriod: 0.15,
            forceKillGracePeriod: 0.5,
            maximumWaitInterval: 0.02,
            maximumOutputBytesPerStream: 1_024
        )
        let bounded = boundedRunner.run(
            executable: "/bin/sh",
            arguments: ["-c", noisyCommand],
            timeout: 5
        )
        reporter.check(
            "high-volume output is drained while retained stdout and stderr stay bounded",
            bounded.isSuccess
                && bounded.stdout.utf8.count == 1_024
                && bounded.stderr.utf8.count == 1_024
                && bounded.stdoutTruncated
                && bounded.stderrTruncated,
            detail: "stdout=\(bounded.stdout.utf8.count) bytes stderr=\(bounded.stderr.utf8.count) bytes"
        )

        let mixedDescriptorsBefore = SelfTestSupport.openFileDescriptorCount()
        var mixedPassed = true
        for _ in 0..<12 {
            for noisyStdout in [true, false] {
                let command = noisyStdout
                    ? "printf short >&2; i=0; while [ $i -lt 2048 ]; do printf x; i=$((i + 1)); done"
                    : "printf short; i=0; while [ $i -lt 2048 ]; do printf x >&2; i=$((i + 1)); done"
                let mixed = boundedRunner.run(
                    executable: "/bin/sh", arguments: ["-c", command], timeout: 2
                )
                let capped = String(repeating: "x", count: 1_024)
                mixedPassed = mixedPassed && mixed.isSuccess
                    && mixed.stdout == (noisyStdout ? capped : "short")
                    && mixed.stderr == (noisyStdout ? "short" : capped)
                    && mixed.stdoutTruncated == noisyStdout
                    && mixed.stderrTruncated == !noisyStdout
            }
        }
        let mixedDescriptorsAfter = SelfTestSupport.openFileDescriptorCount()
        reporter.check(
            "mixed output truncates each stream independently with stable repeated cleanup",
            mixedPassed && mixedDescriptorsBefore == mixedDescriptorsAfter,
            detail: "before=\(mixedDescriptorsBefore), after=\(mixedDescriptorsAfter)"
        )

        let isolatedEnvironment = runner.run(
            invocation: ProcessInvocation(executable: "/usr/bin/env", arguments: []),
            timeout: 2
        )
        reporter.check(
            "process runner uses the invocation's explicit empty environment",
            isolatedEnvironment.isSuccess && isolatedEnvironment.stdout.isEmpty
        )

        // The background sleep inherits both pipe writers after its direct shell
        // parent exits. Completion must follow the direct child, not descendant EOF.
        let inheritedWriterStart = ProcessInfo.processInfo.systemUptime
        let inheritedWriter = runner.run(
            executable: "/bin/sh",
            arguments: [
                "-c",
                "sleep 10 & descendant=$!; printf '%s' \"$descendant\" >&2; printf inherited"
            ],
            timeout: 2
        )
        let inheritedWriterDuration = ProcessInfo.processInfo.systemUptime - inheritedWriterStart
        let inheritedWriterPID = Int32(inheritedWriter.stderr) ?? -1
        if inheritedWriterPID > 0 {
            _ = Darwin.kill(inheritedWriterPID, SIGKILL)
        }
        reporter.check(
            "inherited pipe writer cannot delay direct-child completion",
            inheritedWriter.isSuccess
                && inheritedWriter.stdout == "inherited"
                && inheritedWriterPID > 0
                && inheritedWriterDuration < 0.5,
            detail: String(format: "completed in %.3fs", inheritedWriterDuration)
        )

        let processFixture = SelfTestTemporaryDirectory(prefix: "movebreak-process-runner")
        let fixtureDir = processFixture.url
        let ignoresTermURL = fixtureDir.appendingPathComponent("ignores-term.sh")
        do {
            try processFixture.create()
            let script = "#!/bin/sh\ntrap '' TERM\nwhile :; do :; done\n"
            try Data(script.utf8).write(to: ignoresTermURL)
            guard chmod(ignoresTermURL.path, 0o700) == 0 else {
                reporter.check("termination-resistant helper fixture is executable", false)
                do { try processFixture.cleanup() } catch {
                    reporter.check("process runner fixture cleanup after setup failure", false, detail: "\(error)")
                }
                return reporter.failureCount
            }
        } catch {
            reporter.check("termination-resistant helper fixture is created", false, detail: "\(error)")
            do { try processFixture.cleanup() } catch {
                reporter.check("process runner fixture cleanup after setup failure", false, detail: "\(error)")
            }
            return reporter.failureCount
        }

        let timeoutStart = ProcessInfo.processInfo.systemUptime
        let timedOut = runner.run(executable: ignoresTermURL.path, arguments: [], timeout: 0.1)
        let timeoutDuration = ProcessInfo.processInfo.systemUptime - timeoutStart
        reporter.check(
            "termination-resistant process is force-killed within the bound",
            timedOut.timedOut
                && timedOut.exitCode == ProcessResult.unavailableExitCode
                && timedOut.stdout.isEmpty && timedOut.stderr.isEmpty
                && !timedOut.stdoutTruncated && !timedOut.stderrTruncated
                && timeoutDuration < 1.25,
            detail: String(format: "completed in %.3fs", timeoutDuration)
        )

        let splitTimeout = boundedRunner.run(
            executable: "/bin/sh",
            arguments: ["-c", "printf out; printf err >&2; /bin/sleep 0.05; "
                + "printf more; printf more >&2; exec /bin/sleep 5"],
            timeout: 0.3
        )
        reporter.check(
            "timeout retains split stdout and stderr without marking them truncated",
            splitTimeout.timedOut && splitTimeout.exitCode == ProcessResult.unavailableExitCode
                && splitTimeout.stdout == "outmore" && splitTimeout.stderr == "errmore"
                && !splitTimeout.stdoutTruncated && !splitTimeout.stderrTruncated
        )
        let boundedTimeout = boundedRunner.run(
            executable: "/bin/sh",
            arguments: ["-c", "i=0; while [ $i -lt 2048 ]; do "
                + "printf x; printf y >&2; i=$((i + 1)); done; exec /bin/sleep 5"],
            timeout: 0.5
        )
        reporter.check(
            "timeout retains bounded prefixes and truncation flags for both streams",
            boundedTimeout.timedOut && boundedTimeout.exitCode == ProcessResult.unavailableExitCode
                && boundedTimeout.stdout == String(repeating: "x", count: 1_024)
                && boundedTimeout.stderr == String(repeating: "y", count: 1_024)
                && boundedTimeout.stdoutTruncated && boundedTimeout.stderrTruncated
        )

        // Repeat every lifecycle class while comparing the current descriptor table.
        // This catches leaked read/write pipe ends on success, failure, and timeout.
        let descriptorsBefore = SelfTestSupport.openFileDescriptorCount()
        var repeatsPassed = true
        for _ in 0..<12 {
            repeatsPassed = repeatsPassed && runner.run(
                executable: "/bin/sh", arguments: ["-c", "printf ok"], timeout: 1
            ).isSuccess
            repeatsPassed = repeatsPassed && runner.run(
                executable: "/bin/sh", arguments: ["-c", "printf bad >&2; exit 7"], timeout: 1
            ).exitCode == 7
            repeatsPassed = repeatsPassed && runner.run(
                executable: "/missing/movebreak-repeat", arguments: [], timeout: 0.1
            ).exitCode == ProcessResult.unavailableExitCode
            let repeatedTimeout = runner.run(
                executable: ignoresTermURL.path, arguments: [], timeout: 0.02
            )
            repeatsPassed = repeatsPassed && repeatedTimeout.timedOut
        }
        let descriptorsAfter = SelfTestSupport.openFileDescriptorCount()
        reporter.check("repeated process runs leave file-descriptor count stable",
              repeatsPassed && descriptorsAfter == descriptorsBefore,
              detail: "before=\(descriptorsBefore), after=\(descriptorsAfter)")

        do {
            try processFixture.cleanup()
            reporter.check("process runner temporary fixture is removed", true)
        } catch {
            reporter.check("process runner temporary fixture is removed", false, detail: "\(error)")
        }

        return reporter.failureCount
    }

    // MARK: - Download Completion & Timeout Ownership Cases

    private static func runDownloadLifecycleCases() -> Int {
        let reporter = SelfTestReporter()
        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-download-test")
        do {
            try fixture.create()
        } catch {
            reporter.check("download fixture directory is created", false, detail: "\(error)")
            return reporter.failureCount
        }

        let sourceURL = URL(string: "https://github.com/mkny13/movebreak/releases/download/v1.2.0/MoveBreak.app.zip")!
        func response(_ statusCode: Int) -> HTTPURLResponse {
            HTTPURLResponse(url: sourceURL, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
        }
        func writeTemp(_ name: String, _ contents: String) -> URL {
            let url = fixture.url.appendingPathComponent(name)
            try? Data(contents.utf8).write(to: url)
            return url
        }
        func contents(at url: URL) -> String? {
            (try? Data(contentsOf: url)).flatMap { String(data: $0, encoding: .utf8) }
        }

        let successTemp = writeTemp("success.tmp", "archive-success")
        let successDestination = fixture.url.appendingPathComponent("success.zip")
        var observedRequest: URLRequest?
        let successDownloader = UpdateDownloader(timeout: 1) { request, completion in
            observedRequest = request
            return UpdateDownloadOperation(
                resume: { completion(successTemp, response(200), nil) },
                cancel: {}
            )
        }
        let successFailure = successDownloader.download(from: sourceURL, to: successDestination)
        reporter.check(
            "download success moves the temporary archive exactly once",
            successFailure == nil && contents(at: successDestination) == "archive-success"
        )
        reporter.check(
            "download request retains updater headers and transport timeout",
            observedRequest?.value(forHTTPHeaderField: "User-Agent") == "MoveBreak-Updater"
                && observedRequest?.timeoutInterval == 60
        )

        let httpTemp = writeTemp("http-failure.tmp", "server-error")
        let httpDestination = writeTemp("http-failure.zip", "partial")
        let httpDownloader = UpdateDownloader(timeout: 1) { _, completion in
            UpdateDownloadOperation(
                resume: { completion(httpTemp, response(503), nil) },
                cancel: {}
            )
        }
        let httpFailure = httpDownloader.download(from: sourceURL, to: httpDestination)
        reporter.check(
            "HTTP failure rejects the archive and removes destination artifacts",
            httpFailure == "bad download response"
                && !FileManager.default.fileExists(atPath: httpDestination.path)
        )

        let errorDestination = writeTemp("transport-failure.zip", "partial")
        let transportError = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        let errorDownloader = UpdateDownloader(timeout: 1) { _, completion in
            UpdateDownloadOperation(
                resume: { completion(nil, nil, transportError) },
                cancel: {}
            )
        }
        let transportFailure = errorDownloader.download(from: sourceURL, to: errorDestination)
        reporter.check(
            "transport failure is returned and removes destination artifacts",
            transportFailure == transportError.localizedDescription
                && !FileManager.default.fileExists(atPath: errorDestination.path)
        )

        let lateTemp = writeTemp("late-success.tmp", "too-late")
        let lateDestination = fixture.url.appendingPathComponent("late-success.zip")
        let callbackEntered = DispatchSemaphore(value: 0)
        let allowCallback = DispatchSemaphore(value: 0)
        let timeoutReturned = DispatchSemaphore(value: 0)
        let timeoutResultLock = NSLock()
        var timeoutResult: String?
        let lateDownloader = UpdateDownloader(timeout: 0.01) { _, completion in
            UpdateDownloadOperation(
                resume: {},
                cancel: {
                    DispatchQueue.global().async {
                        callbackEntered.signal()
                        allowCallback.wait()
                        completion(lateTemp, response(200), nil)
                    }
                }
            )
        }
        DispatchQueue.global().async {
            let result = lateDownloader.download(from: sourceURL, to: lateDestination)
            timeoutResultLock.withLock { timeoutResult = result }
            timeoutReturned.signal()
        }
        let cancellationStarted = callbackEntered.wait(timeout: .now() + 1) == .success
        let waitedForCallback = timeoutReturned.wait(timeout: .now() + 0.05) == .timedOut
        allowCallback.signal()
        let drainedCallback = timeoutReturned.wait(timeout: .now() + 1) == .success
        reporter.check(
            "timeout cancellation drains a late success callback before returning",
            cancellationStarted && waitedForCallback && drainedCallback
                && timeoutResultLock.withLock { timeoutResult == "download timed out after 0.01 seconds" }
                && !FileManager.default.fileExists(atPath: lateDestination.path)
        )

        let raceTemp = writeTemp("cancel-race.tmp", "cancel-race")
        let raceDestination = fixture.url.appendingPathComponent("cancel-race.zip")
        var cancellationCount = 0
        let raceDownloader = UpdateDownloader(timeout: 0) { _, completion in
            UpdateDownloadOperation(
                resume: {},
                cancel: {
                    cancellationCount += 1
                    completion(raceTemp, response(200), nil)
                }
            )
        }
        var repeatedRacesPassed = true
        for _ in 0..<32 {
            let raceFailure = raceDownloader.download(from: sourceURL, to: raceDestination)
            repeatedRacesPassed = repeatedRacesPassed
                && raceFailure == "download timed out after 0 seconds"
                && !FileManager.default.fileExists(atPath: raceDestination.path)
        }
        reporter.check(
            "repeated timeout callback-cancel races cannot move the destination",
            repeatedRacesPassed && cancellationCount == 32
        )

        let firstTemp = writeTemp("first-completion.tmp", "first")
        let secondTemp = writeTemp("second-completion.tmp", "second")
        let repeatedDestination = fixture.url.appendingPathComponent("repeated.zip")
        let repeatedDownloader = UpdateDownloader(timeout: 1) { _, completion in
            UpdateDownloadOperation(
                resume: {
                    completion(firstTemp, response(200), nil)
                    completion(secondTemp, response(200), nil)
                },
                cancel: {}
            )
        }
        let repeatedFailure = repeatedDownloader.download(from: sourceURL, to: repeatedDestination)
        reporter.check(
            "repeated completion attempts preserve the first terminal result",
            repeatedFailure == nil && contents(at: repeatedDestination) == "first"
        )

        let postReturnTemp = writeTemp("post-return.tmp", "post-return")
        let postReturnDestination = fixture.url.appendingPathComponent("post-return.zip")
        let allowRepeatedCompletion = DispatchSemaphore(value: 0)
        let repeatedCompletionFinished = DispatchSemaphore(value: 0)
        let postReturnDownloader = UpdateDownloader(timeout: 0) { _, completion in
            UpdateDownloadOperation(
                resume: {},
                cancel: {
                    completion(nil, nil, URLError(.cancelled))
                    DispatchQueue.global().async {
                        allowRepeatedCompletion.wait()
                        completion(postReturnTemp, response(200), nil)
                        repeatedCompletionFinished.signal()
                    }
                }
            )
        }
        let postReturnFailure = postReturnDownloader.download(from: sourceURL, to: postReturnDestination)
        allowRepeatedCompletion.signal()
        let repeatedCompletionObserved = repeatedCompletionFinished.wait(timeout: .now() + 1) == .success
        reporter.check(
            "repeated late callback cannot create a destination after timeout returns",
            postReturnFailure == "download timed out after 0 seconds"
                && repeatedCompletionObserved
                && !FileManager.default.fileExists(atPath: postReturnDestination.path)
        )

        let terminalTemp = writeTemp("terminal-success.tmp", "winner")
        let terminalDestination = fixture.url.appendingPathComponent("terminal-success.zip")
        var lateCompletion: UpdateDownloader.Completion?
        var terminalCancels = 0
        let terminalDownloader = UpdateDownloader(timeout: 1) { _, completion in
            lateCompletion = completion
            return UpdateDownloadOperation(
                resume: { completion(terminalTemp, response(200), nil) },
                cancel: { terminalCancels += 1 }
            )
        }
        let terminalFailure = terminalDownloader.download(from: sourceURL, to: terminalDestination)
        lateCompletion?(nil, nil, transportError)
        lateCompletion?(nil, response(503), nil)
        reporter.check(
            "success wins over repeated failures after download returns",
            terminalFailure == nil && terminalCancels == 0 && contents(at: terminalDestination) == "winner"
        )

        let failedDestination = writeTemp("terminal-failure.zip", "partial")
        let rejectedTemp = writeTemp("terminal-rejected.tmp", "late")
        var failureCompletion: UpdateDownloader.Completion?
        let failureDownloader = UpdateDownloader(timeout: 1) { _, completion in
            failureCompletion = completion
            return UpdateDownloadOperation(
                resume: { completion(nil, nil, transportError) },
                cancel: {}
            )
        }
        let firstFailure = failureDownloader.download(from: sourceURL, to: failedDestination)
        failureCompletion?(rejectedTemp, response(200), nil)
        failureCompletion?(rejectedTemp, response(200), nil)
        reporter.check(
            "failure wins over repeated successes after download returns",
            firstFailure == transportError.localizedDescription
                && !FileManager.default.fileExists(atPath: failedDestination.path)
                && contents(at: rejectedTemp) == "late"
        )

        let stagingRoot = fixture.url.appendingPathComponent("staging-root", isDirectory: true)
        let beforeRename = stagingRoot.appendingPathComponent("before", isDirectory: true)
        let afterRename = stagingRoot.appendingPathComponent("after", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: beforeRename, withIntermediateDirectories: true)
            let beforeDestination = beforeRename.appendingPathComponent("archive.zip")
            try Data("existing".utf8).write(to: beforeDestination)
            let beforeTemp = writeTemp("before-rename.tmp", "download")
            let beforeDownloader = UpdateDownloader(timeout: 1) { _, completion in
                UpdateDownloadOperation(resume: { completion(beforeTemp, response(200), nil) }, cancel: {})
            }
            let beforeFailure = beforeDownloader.download(from: sourceURL, to: beforeDestination)
            reporter.check(
                "failed archive rename removes destination and preserves source",
                beforeFailure?.hasPrefix("couldn't save download:") == true
                    && !FileManager.default.fileExists(atPath: beforeDestination.path)
                    && contents(at: beforeTemp) == "download"
            )
            StagingPathValidation.cleanStagingRoot(at: stagingRoot)
            reporter.check("staging cleanup removes workspace after failed rename",
                           !FileManager.default.fileExists(atPath: beforeRename.path))

            try FileManager.default.createDirectory(at: afterRename, withIntermediateDirectories: true)
            let afterDestination = afterRename.appendingPathComponent("archive.zip")
            let afterTemp = writeTemp("after-rename.tmp", "download")
            let afterDownloader = UpdateDownloader(timeout: 1) { _, completion in
                UpdateDownloadOperation(resume: { completion(afterTemp, response(200), nil) }, cancel: {})
            }
            let afterFailure = afterDownloader.download(from: sourceURL, to: afterDestination)
            let renamed = afterFailure == nil && contents(at: afterDestination) == "download"
                && !FileManager.default.fileExists(atPath: afterTemp.path)
            StagingPathValidation.cleanStagingRoot(at: stagingRoot)
            reporter.check("staging cleanup removes workspace and archive after successful rename",
                           renamed && !FileManager.default.fileExists(atPath: afterRename.path))
        } catch {
            reporter.check("rename cleanup fixtures", false, detail: "\(error)")
        }

        do {
            try fixture.cleanup()
            reporter.check("download lifecycle temporary fixture is removed", true)
        } catch {
            reporter.check("download lifecycle temporary fixture is removed", false, detail: "\(error)")
        }
        return reporter.failureCount
    }

    // MARK: - Automatic Update Trust Boundary & Verification Cases

    private static func runUpdateTrustCases() -> Int {
        let reporter = SelfTestReporter()

        let versionCases: [(String, String, Bool, Bool)] = [
            ("v1.2", "1.2.0", false, true),
            ("1.2.1", "1.2", true, false),
            ("1.2", "1.2.1", false, false),
            ("2.0", "1.999.999", true, false),
            ("1.10", "1.9", true, false),
            ("1.2.0-test", "v1.2", false, true),
            ("1..2", "1.2", false, false),
            ("", "0", false, false),
            ("999999999999999999999999999999", "1", false, false)
        ]
        for (candidate, current, newer, equal) in versionCases {
            reporter.check(
                "version boundary \(candidate.debugDescription) vs \(current.debugDescription)",
                SemVer.isNewer(candidate, than: current) == newer
                    && SemVer.areEqual(candidate, current) == equal
                    && SemVer.areEqual(current, candidate) == equal
            )
        }

        func fixtureStep(_ name: String, _ operation: () throws -> Void) -> Bool {
            do {
                try operation()
                return true
            } catch {
                reporter.check(name, false, detail: "\(error)")
                return false
            }
        }

        // 1. Release Tag Validation
        let validTags = ["v1.1", "v1.2.0", "v2.0", "v10.12.3", "v0.1"]
        for tag in validTags {
            reporter.check("valid release tag '\(tag)' accepted", passed: ReleaseValidation.validateTag(tag))
        }

        let maliciousTags = [
            "../../evil",
            "v1.1/../../etc",
            "v1.1/escape",
            "../v1.2",
            "v1.1\\traversal",
            "v1.1\0null",
            "v1.1 ",
            " v1.1",
            "1.1",
            "v1",
            "v1.2.3.4",
            "v",
            "",
            "v1.1-beta",
            "v1.2.0?query=1",
            "v1.2.0#fragment"
        ]
        for tag in maliciousTags {
            reporter.check("malicious/invalid tag '\(tag)' rejected", passed: !ReleaseValidation.validateTag(tag))
        }

        // 2. Download URL Validation
        let expectedRepo = "mkny13/movebreak"
        let expectedTag = "v1.2.0"
        let expectedAsset = "MoveBreak.app.zip"

        let validURL = URL(string: "https://github.com/mkny13/movebreak/releases/download/v1.2.0/MoveBreak.app.zip")!
        reporter.check(
            "valid release asset HTTPS URL accepted",
            passed: ReleaseValidation.validateDownloadURL(url: validURL, repo: expectedRepo, tag: expectedTag, assetName: expectedAsset)
        )

        let invalidURLs: [(String, String)] = [
            ("http://github.com/mkny13/movebreak/releases/download/v1.2.0/MoveBreak.app.zip", "insecure HTTP scheme rejected"),
            ("https://evilgithub.com/mkny13/movebreak/releases/download/v1.2.0/MoveBreak.app.zip", "deceptive host evilgithub.com rejected"),
            ("https://github.com.attacker.com/mkny13/movebreak/releases/download/v1.2.0/MoveBreak.app.zip", "subdomain spoof rejected"),
            ("https://attacker.com/mkny13/movebreak/releases/download/v1.2.0/MoveBreak.app.zip", "external host rejected"),
            ("https://github.com/otheruser/movebreak/releases/download/v1.2.0/MoveBreak.app.zip", "wrong repository owner rejected"),
            ("https://github.com/mkny13/otherrepo/releases/download/v1.2.0/MoveBreak.app.zip", "wrong repository name rejected"),
            ("https://github.com/mkny13/movebreak/releases/download/v1.3.0/MoveBreak.app.zip", "tag mismatch in download URL rejected"),
            ("https://github.com/mkny13/movebreak/releases/download/v1.2.0/Other.zip", "asset name mismatch rejected"),
            ("https://github.com:8443/mkny13/movebreak/releases/download/v1.2.0/MoveBreak.app.zip", "non-standard port rejected"),
            ("https://user" + ":" + "pass" + "@github.com/mkny13/movebreak/releases/download/v1.2.0/MoveBreak.app.zip", "credentials in URL rejected"),
            ("https://github.com/mkny13/movebreak/releases/download/v1.2.0/MoveBreak.app.zip?extra=1", "query parameters rejected"),
            ("https://github.com/mkny13/movebreak/releases/download/v1.2.0/MoveBreak.app.zip#frag", "URL fragment rejected")
        ]
        for (rawURL, label) in invalidURLs {
            let url = URL(string: rawURL)!
            reporter.check(label, passed: !ReleaseValidation.validateDownloadURL(url: url, repo: expectedRepo, tag: expectedTag, assetName: expectedAsset))
        }

        // 3. Digest Parsing
        let validHex = "f8cbaae40ff571b5cf019035e90a601ea90efa3f3c6643a10b0726277dbd19a9"
        reporter.check(
            "valid sha256: digest parsed and lowercased",
            passed: ReleaseValidation.parseDigest("sha256:\(validHex.uppercased())") == validHex
        )

        reporter.check(
            "valid ASCII lowercase sha256 digest preserved",
            passed: ReleaseValidation.parseDigest("sha256:\(validHex)") == validHex
        )
        for (character, label) in [("ａ", "letters"), ("１", "digits")] {
            reporter.check(
                "fullwidth hexadecimal \(label) rejected",
                passed: ReleaseValidation.parseDigest("sha256:" + String(repeating: character, count: 64)) == nil
            )
        }

        let invalidDigests = [
            nil,
            "",
            "   ",
            "md5:f8cbaae40ff571b5cf019035e90a601e",
            "sha256:tooshort",
            "sha256:\(String(repeating: "a", count: 63))",
            "sha256:\(String(repeating: "a", count: 65))",
            "sha256:\(String(repeating: "g", count: 64))",
            validHex
        ]
        for (idx, raw) in invalidDigests.enumerated() {
            reporter.check("invalid digest format [\(idx)] rejected", passed: ReleaseValidation.parseDigest(raw) == nil)
        }

        let goodAsset = GitHubAsset(name: expectedAsset, browserDownloadURL: validURL, digest: "sha256:\(validHex)")
        let badAsset = GitHubAsset(name: expectedAsset, browserDownloadURL: validURL, digest: nil)
        func candidateResult(_ assets: [GitHubAsset]) -> Result<ReleaseCandidate, Error> {
            Result {
                try ReleaseValidation.validateRelease(
                    release: GitHubRelease(tagName: expectedTag, assets: assets),
                    repo: expectedRepo, assetName: expectedAsset, currentVersion: "1.1"
                )
            }
        }
        if case .failure(let error) = candidateResult([]) {
            reporter.check("empty release assets report the missing asset",
                           error as? ReleaseValidationError == .missingAsset(expectedAsset))
        } else {
            reporter.check("empty release assets report the missing asset", false)
        }
        if case .failure(let error) = candidateResult([badAsset, goodAsset]) {
            reporter.check("first duplicate asset with missing digest is rejected",
                           error as? ReleaseValidationError == .invalidDigest("none"))
        } else {
            reporter.check("first duplicate asset with missing digest is rejected", false)
        }
        if case .success(let candidate) = candidateResult([goodAsset, badAsset]) {
            reporter.check("first valid duplicate asset determines the candidate",
                           candidate.downloadURL == validURL && candidate.expectedDigest == validHex)
        } else {
            reporter.check("first valid duplicate asset determines the candidate", false)
        }
        let badDigestAsset = GitHubAsset(name: expectedAsset, browserDownloadURL: validURL, digest: "sha256:xyz")
        if case .failure(let error) = candidateResult([badDigestAsset]) {
            reporter.check("malformed asset digest reports invalid digest",
                           error as? ReleaseValidationError == .invalidDigest("sha256:xyz"))
        } else {
            reporter.check("malformed asset digest reports invalid digest", false)
        }
        let nonStringDigest = """
        {"tag_name":"v1.2.0","assets":[{"name":"MoveBreak.app.zip",
        "browser_download_url":"https://github.com/mkny13/movebreak/releases/download/v1.2.0/MoveBreak.app.zip",
        "digest":42}]}
        """
        reporter.check("non-string digest is rejected while decoding release metadata",
                       (try? JSONDecoder().decode(GitHubRelease.self, from: Data(nonStringDigest.utf8))) == nil)

        // 4. Release Validation Helper (End-to-end Release JSON)
        let validReleaseJSON = """
        {
            "tag_name": "v1.2.0",
            "assets": [
                {
                    "name": "MoveBreak.app.zip",
                    "browser_download_url": "https://github.com/mkny13/movebreak/releases/download/v1.2.0/MoveBreak.app.zip",
                    "digest": "sha256:\(validHex)"
                }
            ]
        }
        """
        if let data = validReleaseJSON.data(using: .utf8),
           let rel = try? JSONDecoder().decode(GitHubRelease.self, from: data) {
            let candidate = try? ReleaseValidation.validateRelease(
                release: rel,
                repo: expectedRepo,
                assetName: expectedAsset,
                currentVersion: "1.1.0"
            )
            reporter.check("valid release metadata produces ReleaseCandidate", passed: candidate != nil && candidate?.tagName == "v1.2.0")

            var notNewerThrew = false
            do {
                _ = try ReleaseValidation.validateRelease(
                    release: rel,
                    repo: expectedRepo,
                    assetName: expectedAsset,
                    currentVersion: "1.2.0"
                )
            } catch let err as ReleaseValidationError {
                if case .notNewer = err { notNewerThrew = true }
            } catch {}
            reporter.check("older or equal release version rejected", passed: notNewerThrew)
        } else {
            reporter.check("validReleaseJSON decode", passed: false)
        }

        let malformedReleaseJSON = """
        {
            "tag_name": 120,
            "assets": "MoveBreak.app.zip"
        }
        """
        let malformedReleaseData = malformedReleaseJSON.data(using: .utf8)!
        reporter.check(
            "malformed release metadata is rejected during decoding",
            passed: (try? JSONDecoder().decode(GitHubRelease.self, from: malformedReleaseData)) == nil
        )

        let missingAssetJSON = """
        {
            "tag_name": "v1.2.0",
            "assets": [
                {
                    "name": "other.zip",
                    "browser_download_url": "https://github.com/mkny13/movebreak/releases/download/v1.2.0/other.zip",
                    "digest": "sha256:\(validHex)"
                }
            ]
        }
        """
        if let data = missingAssetJSON.data(using: .utf8),
           let rel = try? JSONDecoder().decode(GitHubRelease.self, from: data) {
            var missingAssetThrew = false
            do {
                _ = try ReleaseValidation.validateRelease(
                    release: rel,
                    repo: expectedRepo,
                    assetName: expectedAsset,
                    currentVersion: "1.1.0"
                )
            } catch let err as ReleaseValidationError {
                if case .missingAsset = err { missingAssetThrew = true }
            } catch {}
            reporter.check("missing MoveBreak.app.zip asset rejected", passed: missingAssetThrew)
        }

        // 5. Archive SHA-256 Digest Verification & Tampering
        let updateFixture = SelfTestTemporaryDirectory(prefix: "movebreak-update-test")
        let tempFixtureDir = updateFixture.url
        do {
            try updateFixture.create()
        } catch {
            reporter.check("update fixture directory is created", false, detail: "\(error)")
            return reporter.failureCount
        }

        let sampleArchiveURL = tempFixtureDir.appendingPathComponent("test.zip")
        let missingArchiveURL = tempFixtureDir.appendingPathComponent("missing.zip")
        do {
            _ = try StagingPathValidation.validateArchive(at: missingArchiveURL, stagingDir: tempFixtureDir)
            reporter.check("missing archive is rejected", false)
        } catch let error as StagingPathError {
            if case .invalidArchive = error {
                reporter.check("missing archive is rejected", true)
            } else {
                reporter.check("missing archive is rejected", false, detail: "\(error)")
            }
        } catch {
            reporter.check("missing archive is rejected", false, detail: "\(error)")
        }
        let testPayload = Data("MoveBreakSecurePayloadData123456789".utf8)
        do {
            try testPayload.write(to: sampleArchiveURL)
        } catch {
            reporter.check("sample update archive is written", false, detail: "\(error)")
        }

        if let computedHex = try? ArchiveDigestValidation.computeSHA256(at: sampleArchiveURL) {
            var verifyPassed = false
            do {
                try ArchiveDigestValidation.verifyArchive(at: sampleArchiveURL, expectedHexDigest: computedHex)
                verifyPassed = true
            } catch {}
            reporter.check("archive SHA-256 computation and matching verification succeed", passed: verifyPassed)

            var mismatchThrew = false
            let wrongHex = "0000000000000000000000000000000000000000000000000000000000000000"
            do {
                try ArchiveDigestValidation.verifyArchive(at: sampleArchiveURL, expectedHexDigest: wrongHex)
            } catch let err as ArchiveDigestError {
                if case .digestMismatch = err { mismatchThrew = true }
            } catch {}
            reporter.check("tampered archive / mismatched SHA-256 digest rejected before swap", passed: mismatchThrew)
        } else {
            reporter.check("computeSHA256 succeeded", passed: false)
        }

        let canonicalArchive = try? StagingPathValidation.validateArchive(
            at: sampleArchiveURL,
            stagingDir: tempFixtureDir
        )
        reporter.check(
            "regular archive path is canonical and contained before digest or extraction",
            canonicalArchive?.path == sampleArchiveURL.resolvingSymlinksInPath().path
        )
        let symlinkArchiveURL = tempFixtureDir.appendingPathComponent("symlink-archive.zip")
        _ = fixtureStep("archive symlink fixture is created") {
            try FileManager.default.createSymbolicLink(
                at: symlinkArchiveURL,
                withDestinationURL: URL(fileURLWithPath: "/etc/passwd")
            )
        }
        var symlinkArchiveThrew = false
        do {
            _ = try StagingPathValidation.validateArchive(
                at: symlinkArchiveURL,
                stagingDir: tempFixtureDir
            )
        } catch let error as StagingPathError {
            if case .invalidArchive = error { symlinkArchiveThrew = true }
        } catch {}
        reporter.check("symlinked archive is rejected before digest or extraction", passed: symlinkArchiveThrew)

        // 6. Closed System-Tool Invocation Surface
        let hostileArchiveURL = tempFixtureDir.appendingPathComponent("-archive;$(touch injected).zip")
        let hostileStagingURL = tempFixtureDir.appendingPathComponent("-staging && open attacker")
        let hostileBundleURL = hostileStagingURL.appendingPathComponent("-MoveBreak.app")
        let extractionInvocation = UpdateToolCommand.extractArchive(
            archive: hostileArchiveURL,
            destination: hostileStagingURL
        ).invocation
        let signatureInvocation = UpdateToolCommand.verifyCodeSignature(
            bundle: hostileBundleURL
        ).invocation
        let quarantineInvocation = UpdateToolCommand.removeQuarantine(
            bundle: hostileBundleURL
        ).invocation
        reporter.check(
            "updater command surface is limited to reviewed absolute system tools and empty environments",
            [extractionInvocation.executable, signatureInvocation.executable, quarantineInvocation.executable]
                == ["/usr/bin/ditto", "/usr/bin/codesign", "/usr/bin/xattr"]
                && extractionInvocation.environment.isEmpty
                && signatureInvocation.environment.isEmpty
                && quarantineInvocation.environment.isEmpty
        )
        reporter.check(
            "archive paths remain data after ditto option parsing is terminated",
            extractionInvocation.arguments
                == ["-x", "-k", "--", hostileArchiveURL.path, hostileStagingURL.path]
        )
        reporter.check(
            "bundle path remains data after codesign option parsing is terminated",
            signatureInvocation.arguments
                == ["--verify", "--deep", "--strict", "--", hostileBundleURL.path]
        )
        reporter.check(
            "bundle path remains data and symlinks are not followed during quarantine removal",
            quarantineInvocation.arguments
                == ["-d", "-r", "-s", "com.apple.quarantine", "--", hostileBundleURL.path]
        )

        // 6b. Hostile-path matrix: every command case keeps the fixed executable, a single
        // argument per path after "--", and an empty environment. Nothing is executed.
        let hostileNames = [
            "with space", "-leading-hyphen", "--version", "quote'\"name", "new\nline",
            "semi;colon", "$(touch injected)", "`touch injected`", "a|b&c>d<e*?[x]", "tilde~$HOME",
        ]
        for name in hostileNames {
            let archive = tempFixtureDir.appendingPathComponent(name + ".zip")
            let destination = tempFixtureDir.appendingPathComponent("dest " + name, isDirectory: true)
            let bundle = tempFixtureDir.appendingPathComponent(name + ".app", isDirectory: true)
            let matrix: [(UpdateToolCommand, String, [String])] = [
                (.extractArchive(archive: archive, destination: destination), "/usr/bin/ditto",
                 ["-x", "-k", "--", archive.path, destination.path]),
                (.verifyCodeSignature(bundle: bundle), "/usr/bin/codesign",
                 ["--verify", "--deep", "--strict", "--", bundle.path]),
                (.removeQuarantine(bundle: bundle), "/usr/bin/xattr",
                 ["-d", "-r", "-s", "com.apple.quarantine", "--", bundle.path]),
            ]
            for (command, executable, arguments) in matrix {
                let invocation = command.invocation
                let separator = invocation.arguments.firstIndex(of: "--")
                let pathArguments = separator.map { Array(invocation.arguments[($0 + 1)...]) } ?? []
                let pathsAreOpaque = !pathArguments.isEmpty && pathArguments.allSatisfy { $0.hasPrefix("/") }
                reporter.check(
                    "hostile path \(name.debugDescription) stays one argument for \(executable)",
                    passed: invocation.executable == executable
                        && invocation.arguments == arguments
                        && invocation.environment.isEmpty
                        && pathsAreOpaque,
                    detail: "\(invocation.arguments)"
                )
            }
        }

        // 7. Staging Directory Permissions (0700)
        let stagingDir = tempFixtureDir.appendingPathComponent("staging", isDirectory: true)
        do {
            try StagingPathValidation.ensureSecureDirectory(at: stagingDir)
            let mode = SelfTestSupport.posixMode(at: stagingDir.path)
            reporter.check("staging directory enforced with mode 0700", passed: mode == 0o700, detail: "got \(String(format: "%o", mode ?? 0))")
        } catch {
            reporter.check("ensureSecureDirectory threw", passed: false, detail: "\(error)")
        }

        let pathRoot = tempFixtureDir.appendingPathComponent("path-root", isDirectory: true)
        let pathOutside = tempFixtureDir.appendingPathComponent("path-outside", isDirectory: true)
        let pathOutsideChild = pathOutside.appendingPathComponent("child", isDirectory: true)
        let linkedDirectory = pathRoot.appendingPathComponent("linked", isDirectory: true)
        _ = fixtureStep("staging path-component fixtures are created") {
            try FileManager.default.createDirectory(at: pathRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: pathOutsideChild, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: linkedDirectory, withDestinationURL: pathOutside)
        }
        var linkedComponentThrew = false
        do {
            _ = try StagingPathValidation.prepareSecureDirectory(
                at: linkedDirectory.appendingPathComponent("child", isDirectory: true),
                containedIn: pathRoot
            )
        } catch let error as StagingPathError {
            if case .stagingDirectoryEscaped = error { linkedComponentThrew = true }
        } catch {}
        reporter.check("symlinked staging path component escaping its root is rejected", passed: linkedComponentThrew)

        // 8. Staging Containment & Symlink Defense
        let appBundleDir = stagingDir.appendingPathComponent("MoveBreak.app", isDirectory: true)
        let macosDir = appBundleDir.appendingPathComponent("Contents/MacOS", isDirectory: true)
        _ = fixtureStep("sample app executable directory is created") {
            try FileManager.default.createDirectory(at: macosDir, withIntermediateDirectories: true)
        }
        let execURL = macosDir.appendingPathComponent("MoveBreak")
        reporter.check(
            "sample app executable is created",
            FileManager.default.createFile(atPath: execURL.path, contents: Data([0xCF, 0xFA, 0xED, 0xFE]), attributes: [.posixPermissions: 0o755])
        )

        var validContainment = false
        do {
            try StagingPathValidation.validateContainment(appURL: appBundleDir, stagingDir: stagingDir)
            validContainment = true
        } catch {}
        reporter.check("valid app bundle inside staging directory passes containment", passed: validContainment)

        let symlinkAppURL = stagingDir.appendingPathComponent("SymlinkEscape.app")
        _ = fixtureStep("escaping app symlink fixture is created") {
            try FileManager.default.createSymbolicLink(at: symlinkAppURL, withDestinationURL: URL(fileURLWithPath: "/Applications"))
        }
        var symlinkAppThrew = false
        do {
            try StagingPathValidation.validateContainment(appURL: symlinkAppURL, stagingDir: stagingDir)
        } catch let err as StagingPathError {
            if case .appIsSymlink = err { symlinkAppThrew = true }
        } catch {}
        reporter.check("symlinked app bundle pointing outside staging rejected", passed: symlinkAppThrew)

        let escapeSymlink = appBundleDir.appendingPathComponent("Contents/Resources/escape_link")
        let resourcesDir = appBundleDir.appendingPathComponent("Contents/Resources", isDirectory: true)
        _ = fixtureStep("sample app resources directory is created") {
            try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)
        }
        _ = fixtureStep("internal escaping symlink fixture is created") {
            try FileManager.default.createSymbolicLink(at: escapeSymlink, withDestinationURL: URL(fileURLWithPath: "/etc"))
        }
        var internalSymlinkThrew = false
        do {
            try StagingPathValidation.validateContainment(appURL: appBundleDir, stagingDir: stagingDir)
        } catch let err as StagingPathError {
            if case .internalSymlinkEscapes = err { internalSymlinkThrew = true }
        } catch {}
        reporter.check("bundle with internal symlink escaping staging directory rejected", passed: internalSymlinkThrew)
        var extractedTreeThrew = false
        do {
            try StagingPathValidation.validateExtractedTree(in: stagingDir)
        } catch let err as StagingPathError {
            if case .internalSymlinkEscapes = err { extractedTreeThrew = true }
        } catch {}
        reporter.check("archive-created symlink escaping staging rejected before bundle trust", passed: extractedTreeThrew)
        _ = fixtureStep("internal escaping symlink fixture is removed") {
            try FileManager.default.removeItem(at: escapeSymlink)
        }

        let outsideAppURL = tempFixtureDir.appendingPathComponent("Outside.app", isDirectory: true)
        let outsideMacOSURL = outsideAppURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        _ = fixtureStep("outside app executable directory is created") {
            try FileManager.default.createDirectory(at: outsideMacOSURL, withIntermediateDirectories: true)
        }
        reporter.check(
            "outside app executable is created",
            FileManager.default.createFile(
                atPath: outsideMacOSURL.appendingPathComponent("MoveBreak").path,
                contents: Data([0xCF, 0xFA, 0xED, 0xFE]),
                attributes: [.posixPermissions: 0o755]
            )
        )
        var outsideAppThrew = false
        do {
            try StagingPathValidation.validateContainment(appURL: outsideAppURL, stagingDir: stagingDir)
        } catch let error as StagingPathError {
            if case .appEscapesStaging = error { outsideAppThrew = true }
        } catch {}
        reporter.check("app bundle outside staging directory rejected", passed: outsideAppThrew)

        _ = fixtureStep("sample executable is removed for missing-file case") {
            try FileManager.default.removeItem(at: execURL)
        }
        var missingExecutableThrew = false
        do {
            try StagingPathValidation.validateContainment(appURL: appBundleDir, stagingDir: stagingDir)
        } catch let error as StagingPathError {
            if case .invalidAppStructure = error { missingExecutableThrew = true }
        } catch {}
        reporter.check("bundle with missing executable rejected as invalid structure", passed: missingExecutableThrew)
        reporter.check(
            "sample executable is recreated",
            FileManager.default.createFile(
                atPath: execURL.path,
                contents: Data([0xCF, 0xFA, 0xED, 0xFE]),
                attributes: [.posixPermissions: 0o755]
            )
        )

        // 9. Bundle Metadata & Version Verification
        let plistURL = appBundleDir.appendingPathComponent("Contents/Info.plist")
        func writePlist(bundleID: String, executable: String, version: String) throws {
            let dict: [String: Any] = [
                "CFBundleIdentifier": bundleID,
                "CFBundleExecutable": executable,
                "CFBundleShortVersionString": version
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
            try data.write(to: plistURL)
        }

        _ = fixtureStep("valid bundle plist fixture is written") {
            try writePlist(bundleID: "com.mike.movebreak", executable: "MoveBreak", version: "1.2.0")
        }
        var metadataValid = false
        do {
            try BundleMetadataValidation.validateBundleMetadata(
                appURL: appBundleDir,
                expectedBundleID: "com.mike.movebreak",
                expectedExecutable: "MoveBreak",
                releaseTag: "v1.2.0"
            )
            metadataValid = true
        } catch {}
        reporter.check("matching bundle metadata (identifier, executable, version) passes", passed: metadataValid)

        _ = fixtureStep("malformed bundle plist fixture is written") {
            try Data("not a property list".utf8).write(to: plistURL)
        }
        var malformedPlistThrew = false
        do {
            try BundleMetadataValidation.validateBundleMetadata(
                appURL: appBundleDir,
                expectedBundleID: "com.mike.movebreak",
                expectedExecutable: "MoveBreak",
                releaseTag: "v1.2.0"
            )
        } catch let error as BundleMetadataError {
            if case .unreadableInfoPlist = error { malformedPlistThrew = true }
        } catch {}
        reporter.check("malformed bundle Info.plist rejected", passed: malformedPlistThrew)

        _ = fixtureStep("bundle identifier mismatch fixture is written") {
            try writePlist(bundleID: "com.attacker.fakeapp", executable: "MoveBreak", version: "1.2.0")
        }
        var bundleIDMismatchThrew = false
        do {
            try BundleMetadataValidation.validateBundleMetadata(
                appURL: appBundleDir,
                expectedBundleID: "com.mike.movebreak",
                expectedExecutable: "MoveBreak",
                releaseTag: "v1.2.0"
            )
        } catch let err as BundleMetadataError {
            if case .bundleIdentifierMismatch = err { bundleIDMismatchThrew = true }
        } catch {}
        reporter.check("mismatched bundle identifier rejected", passed: bundleIDMismatchThrew)

        _ = fixtureStep("bundle executable mismatch fixture is written") {
            try writePlist(bundleID: "com.mike.movebreak", executable: "WrongExecutable", version: "1.2.0")
        }
        var executableMismatchThrew = false
        do {
            try BundleMetadataValidation.validateBundleMetadata(
                appURL: appBundleDir,
                expectedBundleID: "com.mike.movebreak",
                expectedExecutable: "MoveBreak",
                releaseTag: "v1.2.0"
            )
        } catch let err as BundleMetadataError {
            if case .executableNameMismatch = err { executableMismatchThrew = true }
        } catch {}
        reporter.check("mismatched executable name rejected", passed: executableMismatchThrew)

        _ = fixtureStep("bundle version mismatch fixture is written") {
            try writePlist(bundleID: "com.mike.movebreak", executable: "MoveBreak", version: "1.1.0")
        }
        var versionMismatchThrew = false
        do {
            try BundleMetadataValidation.validateBundleMetadata(
                appURL: appBundleDir,
                expectedBundleID: "com.mike.movebreak",
                expectedExecutable: "MoveBreak",
                releaseTag: "v1.2.0"
            )
        } catch let err as BundleMetadataError {
            if case .versionMismatch = err { versionMismatchThrew = true }
        } catch {}
        reporter.check("mismatched bundle version against release tag rejected", passed: versionMismatchThrew)

        // 10. Code Signing Policy & Leaf Certificate Verification
        let certBytesA = Data([0x30, 0x82, 0x01, 0x0A, 0x02, 0x01, 0x01])
        let certBytesB = Data([0x30, 0x82, 0x01, 0x0A, 0x02, 0x01, 0x02])

        let validRunningIdentity = CodeSigningIdentity(
            isAdHoc: false,
            bundleID: "com.mike.movebreak",
            leafCertificateData: certBytesA,
            leafCertificateSubject: "MoveBreak Signing"
        )
        let matchingCandidateIdentity = CodeSigningIdentity(
            isAdHoc: false,
            bundleID: "com.mike.movebreak",
            leafCertificateData: certBytesA,
            leafCertificateSubject: "MoveBreak Signing"
        )
        let differentCertCandidateIdentity = CodeSigningIdentity(
            isAdHoc: false,
            bundleID: "com.mike.movebreak",
            leafCertificateData: certBytesB,
            leafCertificateSubject: "Untrusted Developer Signing"
        )
        let adhocCandidateIdentity = CodeSigningIdentity(
            isAdHoc: true,
            bundleID: "com.mike.movebreak",
            leafCertificateData: nil,
            leafCertificateSubject: nil
        )
        let adhocRunningIdentity = CodeSigningIdentity(
            isAdHoc: true,
            bundleID: "com.mike.movebreak",
            leafCertificateData: nil,
            leafCertificateSubject: nil
        )

        var certMatchPassed = false
        do {
            try CodeSigningPolicy.verifySignerContinuity(running: validRunningIdentity, candidate: matchingCandidateIdentity)
            certMatchPassed = true
        } catch {}
        reporter.check("matching leaf signing certificate accepted", passed: certMatchPassed)

        var differentCertThrew = false
        do {
            try CodeSigningPolicy.verifySignerContinuity(running: validRunningIdentity, candidate: differentCertCandidateIdentity)
        } catch let err as SigningTrustError {
            if case .certificateMismatch = err { differentCertThrew = true }
        } catch {}
        reporter.check("differently signed candidate bundle rejected before swap", passed: differentCertThrew)

        var adhocCandidateThrew = false
        do {
            try CodeSigningPolicy.verifySignerContinuity(running: validRunningIdentity, candidate: adhocCandidateIdentity)
        } catch let err as SigningTrustError {
            if case .candidateAdHoc = err { adhocCandidateThrew = true }
        } catch {}
        reporter.check("ad-hoc candidate bundle rejected before swap", passed: adhocCandidateThrew)

        var adhocRunningThrew = false
        do {
            try CodeSigningPolicy.verifySignerContinuity(running: adhocRunningIdentity, candidate: matchingCandidateIdentity)
        } catch let err as SigningTrustError {
            if case .runningAppAdHoc = err { adhocRunningThrew = true }
        } catch {}
        reporter.check("ad-hoc running app disables automatic updates and fails closed", passed: adhocRunningThrew)

        // 11. Strict Code Signature Verification on Real Bundles
        var strictInvocation: (ProcessInvocation, TimeInterval)?
        var invalidSignatureThrew = false
        do {
            try CodeSigningPolicy.verifyStrictCodeSignature(at: appBundleDir) { invocation, timeout in
                strictInvocation = (invocation, timeout)
                return ProcessResult(exitCode: 1, timedOut: false, stdout: "", stderr: "invalid signature")
            }
        } catch let error as SigningTrustError {
            if case .candidateSignatureInvalid("invalid signature") = error {
                invalidSignatureThrew = true
            }
        } catch {}
        reporter.check(
            "strict code-signature failure rejects candidate",
            passed: invalidSignatureThrew
                && strictInvocation?.0.executable == "/usr/bin/codesign"
                && strictInvocation?.0.arguments == ["--verify", "--deep", "--strict", "--", appBundleDir.path]
                && strictInvocation?.0.environment.isEmpty == true
                && strictInvocation?.1 == 30.0
        )

        var signatureTimeoutThrew = false
        do {
            try CodeSigningPolicy.verifyStrictCodeSignature(at: appBundleDir) { _, _ in
                ProcessResult(exitCode: ProcessResult.unavailableExitCode, timedOut: true, stdout: "", stderr: "")
            }
        } catch let error as SigningTrustError {
            if case .candidateSignatureInvalid(let message) = error,
               message == "codesign verification timed out after 30 seconds" {
                signatureTimeoutThrew = true
            }
        } catch {}
        reporter.check("strict code-signature timeout rejects candidate", passed: signatureTimeoutThrew)

        let workspaceAppURL = URL(fileURLWithPath: "MoveBreak.app")
        if FileManager.default.fileExists(atPath: workspaceAppURL.path) {
            let inspected = CodeSigningPolicy.inspect(at: workspaceAppURL)
            if case .success(let identity) = inspected {
                reporter.check("workspace MoveBreak.app inspected accurately as ad-hoc signed", passed: identity.isAdHoc)
            } else {
                reporter.check("workspace MoveBreak.app inspected", passed: false)
            }

            var strictVerifyPassed = false
            do {
                try CodeSigningPolicy.verifyStrictCodeSignature(at: workspaceAppURL)
                strictVerifyPassed = true
            } catch {}
            reporter.check("strict code signature verification succeeds on un-tampered bundle", passed: strictVerifyPassed)
        }

        do {
            try updateFixture.cleanup()
            reporter.check("update trust temporary fixture is removed", true)
        } catch {
            reporter.check("update trust temporary fixture is removed", false, detail: "\(error)")
        }

        return reporter.failureCount
    }


    static func run() -> Int {
        var failures = 0
        print("External command output, timeout, and pipe lifecycle")
        failures += runProcessRunnerCases()
        print("")
        print("Updater download completion and timeout ownership")
        failures += runDownloadLifecycleCases()
        failures += runStagingOrderCases()
        failures += runInstallRetryCases()
        print("")
        print("Automatic update trust boundary, staging containment & code signature verification")
        failures += runUpdateTrustCases()
        return failures
    }
}
