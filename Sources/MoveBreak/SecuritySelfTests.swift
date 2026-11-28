import Darwin
import Foundation

enum SecuritySelfTests {
    private static func removeDefaultsDomain(
        _ defaults: UserDefaults,
        named suiteName: String,
        reporter: SelfTestReporter
    ) {
        defaults.removePersistentDomain(forName: suiteName)
        reporter.check(
            "isolated UserDefaults domain is removed",
            defaults.persistentDomain(forName: suiteName)?.isEmpty ?? true
        )
    }

    private static func runNumericPreferencesCases() -> Int {
        let reporter = SelfTestReporter()
        let suiteName = "com.mike.movebreak.tests.numeric.\(UUID().uuidString)"
        guard let testDefaults = UserDefaults(suiteName: suiteName) else {
            reporter.check("could not instantiate isolated UserDefaults suite", false)
            return reporter.failureCount
        }
        reporter.check("numeric preferences domain starts absent", testDefaults.persistentDomain(forName: suiteName) == nil)

        Preferences.withDefaults(testDefaults) {
            // Unconfigured values fall back to documented safe defaults
            reporter.check("default pollInterval", expected: Preferences.defaultPollInterval, actual: Preferences.pollInterval)
            reporter.check("default debouncePolls", expected: Preferences.defaultDebouncePolls, actual: Preferences.debouncePolls)
            reporter.check("default sessionEndGrace", expected: Preferences.defaultSessionEndGrace, actual: Preferences.sessionEndGrace)
            reporter.check("default declineCooldown", expected: Preferences.defaultDeclineCooldown, actual: Preferences.declineCooldown)
            reporter.check("default timeoutCooldown", expected: Preferences.defaultTimeoutCooldown, actual: Preferences.timeoutCooldown)
            reporter.check("default promptTimeout", expected: Preferences.defaultPromptTimeout, actual: Preferences.promptTimeout)
            reporter.check("default tabCacheLifetime", expected: Preferences.defaultTabCacheLifetime, actual: Preferences.tabCacheLifetime)

            // pollInterval bounds [0.5 ... 60.0]
            testDefaults.set(-1.0, forKey: "pollInterval")
            reporter.check("pollInterval negative falls back", expected: Preferences.defaultPollInterval, actual: Preferences.pollInterval)
            testDefaults.set(0.0, forKey: "pollInterval")
            reporter.check("pollInterval zero falls back", expected: Preferences.defaultPollInterval, actual: Preferences.pollInterval)
            testDefaults.set(0.1, forKey: "pollInterval")
            reporter.check("pollInterval below min (0.1) falls back", expected: Preferences.defaultPollInterval, actual: Preferences.pollInterval)
            testDefaults.set(100.0, forKey: "pollInterval")
            reporter.check("pollInterval above max (100.0) falls back", expected: Preferences.defaultPollInterval, actual: Preferences.pollInterval)
            testDefaults.set(Double.nan, forKey: "pollInterval")
            reporter.check("pollInterval NaN falls back", expected: Preferences.defaultPollInterval, actual: Preferences.pollInterval)
            testDefaults.set(Double.infinity, forKey: "pollInterval")
            reporter.check("pollInterval +Inf falls back", expected: Preferences.defaultPollInterval, actual: Preferences.pollInterval)
            testDefaults.set(-Double.infinity, forKey: "pollInterval")
            reporter.check("pollInterval -Inf falls back", expected: Preferences.defaultPollInterval, actual: Preferences.pollInterval)
            testDefaults.set("not-a-number", forKey: "pollInterval")
            reporter.check("pollInterval malformed string falls back", expected: Preferences.defaultPollInterval, actual: Preferences.pollInterval)
            testDefaults.set(5.0, forKey: "pollInterval")
            reporter.check("pollInterval valid in-range accepted", expected: 5.0, actual: Preferences.pollInterval)

            // debouncePolls bounds [1 ... 20]
            testDefaults.set(0, forKey: "debouncePolls")
            reporter.check("debouncePolls zero falls back", expected: Preferences.defaultDebouncePolls, actual: Preferences.debouncePolls)
            testDefaults.set(-5, forKey: "debouncePolls")
            reporter.check("debouncePolls negative falls back", expected: Preferences.defaultDebouncePolls, actual: Preferences.debouncePolls)
            testDefaults.set(50, forKey: "debouncePolls")
            reporter.check("debouncePolls above max falls back", expected: Preferences.defaultDebouncePolls, actual: Preferences.debouncePolls)
            testDefaults.set("invalid", forKey: "debouncePolls")
            reporter.check("debouncePolls invalid string falls back", expected: Preferences.defaultDebouncePolls, actual: Preferences.debouncePolls)
            testDefaults.set(4, forKey: "debouncePolls")
            reporter.check("debouncePolls valid accepted", expected: 4, actual: Preferences.debouncePolls)

            // sessionEndGrace bounds [5.0 ... 600.0]
            testDefaults.set(0.0, forKey: "sessionEndGrace")
            reporter.check("sessionEndGrace zero falls back", expected: Preferences.defaultSessionEndGrace, actual: Preferences.sessionEndGrace)
            testDefaults.set(2.0, forKey: "sessionEndGrace")
            reporter.check("sessionEndGrace below min falls back", expected: Preferences.defaultSessionEndGrace, actual: Preferences.sessionEndGrace)
            testDefaults.set(1000.0, forKey: "sessionEndGrace")
            reporter.check("sessionEndGrace above max falls back", expected: Preferences.defaultSessionEndGrace, actual: Preferences.sessionEndGrace)
            testDefaults.set(120.0, forKey: "sessionEndGrace")
            reporter.check("sessionEndGrace valid accepted", expected: 120.0, actual: Preferences.sessionEndGrace)

            // declineCooldown bounds [60.0 ... 86400.0]
            testDefaults.set(10.0, forKey: "declineCooldown")
            reporter.check("declineCooldown below min falls back", expected: Preferences.defaultDeclineCooldown, actual: Preferences.declineCooldown)
            testDefaults.set(200000.0, forKey: "declineCooldown")
            reporter.check("declineCooldown above max falls back", expected: Preferences.defaultDeclineCooldown, actual: Preferences.declineCooldown)
            testDefaults.set(1800.0, forKey: "declineCooldown")
            reporter.check("declineCooldown valid accepted", expected: 1800.0, actual: Preferences.declineCooldown)

            // timeoutCooldown bounds [60.0 ... 86400.0]
            testDefaults.set(-10.0, forKey: "timeoutCooldown")
            reporter.check("timeoutCooldown negative falls back", expected: Preferences.defaultTimeoutCooldown, actual: Preferences.timeoutCooldown)
            testDefaults.set(600.0, forKey: "timeoutCooldown")
            reporter.check("timeoutCooldown valid accepted", expected: 600.0, actual: Preferences.timeoutCooldown)

            // promptTimeout bounds [5.0 ... 300.0]
            testDefaults.set(1.0, forKey: "promptTimeout")
            reporter.check("promptTimeout below min falls back", expected: Preferences.defaultPromptTimeout, actual: Preferences.promptTimeout)
            testDefaults.set(500.0, forKey: "promptTimeout")
            reporter.check("promptTimeout above max falls back", expected: Preferences.defaultPromptTimeout, actual: Preferences.promptTimeout)
            testDefaults.set(45.0, forKey: "promptTimeout")
            reporter.check("promptTimeout valid accepted", expected: 45.0, actual: Preferences.promptTimeout)

            // tabCacheLifetime bounds [1.0 ... 60.0]
            testDefaults.set(0.1, forKey: "tabCacheLifetime")
            reporter.check("tabCacheLifetime below min falls back", expected: Preferences.defaultTabCacheLifetime, actual: Preferences.tabCacheLifetime)
            testDefaults.set(120.0, forKey: "tabCacheLifetime")
            reporter.check("tabCacheLifetime above max falls back", expected: Preferences.defaultTabCacheLifetime, actual: Preferences.tabCacheLifetime)
            testDefaults.set(10.0, forKey: "tabCacheLifetime")
            reporter.check("tabCacheLifetime valid accepted", expected: 10.0, actual: Preferences.tabCacheLifetime)
        }

        removeDefaultsDomain(testDefaults, named: suiteName, reporter: reporter)

        return reporter.failureCount
    }

    // MARK: - List Normalization Regression Cases

    private static func runListNormalizationCases() -> Int {
        let reporter = SelfTestReporter()
        let suiteName = "com.mike.movebreak.tests.list.\(UUID().uuidString)"
        guard let testDefaults = UserDefaults(suiteName: suiteName) else {
            reporter.check("could not instantiate isolated UserDefaults suite", false)
            return reporter.failureCount
        }
        reporter.check("list preferences domain starts absent", testDefaults.persistentDomain(forName: suiteName) == nil)

        Preferences.withDefaults(testDefaults) {
            // Empty array falls back to default
            testDefaults.set([] as [String], forKey: "videoPatterns")
            reporter.check("empty list falls back", expected: Preferences.defaultVideoPatterns, actual: Preferences.videoPatterns)

            // Array of blanks falls back to default
            testDefaults.set(["", "   ", "\t\n"], forKey: "videoPatterns")
            reporter.check("blanks list falls back", expected: Preferences.defaultVideoPatterns, actual: Preferences.videoPatterns)

            // Oversized entries (> 256 chars) dropped
            let oversized = String(repeating: "a", count: 300)
            testDefaults.set([oversized], forKey: "videoPatterns")
            reporter.check("oversized entries list falls back", expected: Preferences.defaultVideoPatterns, actual: Preferences.videoPatterns)

            // Trimming, scheme stripping, deduplication preserving order
            testDefaults.set([
                "  https://vimeo.com  ",
                "twitch.tv",
                "vimeo.com",
                "   ",
                "http://coursera.org/lecture",
                "twitch.tv",
            ], forKey: "videoPatterns")
            reporter.check(
                "deduplication and trimming of URL patterns",
                expected: ["vimeo.com", "twitch.tv", "coursera.org/lecture"],
                actual: Preferences.videoPatterns
            )

            // Cap at maxListCount (100)
            let many = (1...150).map { "site\($0).org/video" }
            testDefaults.set(many, forKey: "videoPatterns")
            reporter.check("capped at maxListCount (100)", expected: Preferences.maxListCount, actual: Preferences.videoPatterns.count)

            // Bundle ID normalization: trim, drop invalid characters/spaces, deduplicate
            testDefaults.set([
                "",
                "  com.custom.app  ",
                "com.custom.app",
                "invalid bundle with spaces",
                "invalid/bundle",
                oversized,
            ], forKey: "ignoredApps")
            reporter.check(
                "bundle ID normalization and invalid character dropping",
                expected: Set(["com.custom.app"]),
                actual: Preferences.ignoredApps
            )
        }


        removeDefaultsDomain(testDefaults, named: suiteName, reporter: reporter)

        return reporter.failureCount
    }

    // MARK: - URL Host Boundary Regression Cases

    private static func runHostBoundaryCases() -> Int {
        let reporter = SelfTestReporter()

        func checkMatch(_ url: String, pattern: String, expected: Bool, name: String) {
            let actual = BrowserTabInspector.matches(url, [pattern])
            let passed = actual == expected
            reporter.check(
                name,
                passed,
                detail: "URL: \(url), pattern: \(pattern), expected \(expected), got \(actual)"
            )
        }

        // Bare domain: vimeo.com
        checkMatch("https://vimeo.com/12345", pattern: "vimeo.com", expected: true, name: "exact host match")
        checkMatch("https://www.vimeo.com/12345", pattern: "vimeo.com", expected: true, name: "subdomain matches bare domain")
        checkMatch("https://player.vimeo.com/video/1", pattern: "vimeo.com", expected: true, name: "deep subdomain matches bare domain")
        checkMatch("https://evilvimeo.com/12345", pattern: "vimeo.com", expected: false, name: "deceptive prefix evilvimeo.com rejected")
        checkMatch("https://notvimeo.com/12345", pattern: "vimeo.com", expected: false, name: "notvimeo.com rejected")
        checkMatch("https://vimeo.com.attacker.com/12345", pattern: "vimeo.com", expected: false, name: "deceptive suffix attacker.com rejected")

        // Bare domain: twitch.tv
        checkMatch("https://twitch.tv/streamer", pattern: "twitch.tv", expected: true, name: "twitch.tv matches")
        checkMatch("https://www.twitch.tv/streamer", pattern: "twitch.tv", expected: true, name: "www.twitch.tv matches")
        checkMatch("https://faketwitch.tv/streamer", pattern: "twitch.tv", expected: false, name: "faketwitch.tv rejected")

        // Host + path: youtube.com/watch
        checkMatch("https://www.youtube.com/watch?v=123", pattern: "youtube.com/watch", expected: true, name: "youtube.com/watch matches")
        checkMatch("https://youtube.com/watch?v=123", pattern: "youtube.com/watch", expected: true, name: "bare youtube.com/watch matches")
        checkMatch("https://evilyoutube.com/watch?v=123", pattern: "youtube.com/watch", expected: false, name: "evilyoutube.com/watch rejected")
        checkMatch("https://youtube.com.attacker.com/watch", pattern: "youtube.com/watch", expected: false, name: "youtube.com.attacker.com/watch rejected")
        checkMatch("https://www.youtube.com/watchlist", pattern: "youtube.com/watch", expected: false, name: "watchlist does not match watch segment")
        checkMatch("https://www.youtube.com/watch_video", pattern: "youtube.com/watch", expected: false, name: "watch_video does not match watch")
        checkMatch("https://www.youtube.com/", pattern: "youtube.com/watch", expected: false, name: "youtube homepage does not match watch")

        // Host + path: zoom.us/wc
        checkMatch("https://us02web.zoom.us/wc/join/123", pattern: "zoom.us/wc", expected: true, name: "zoom.us/wc subpath matches")
        checkMatch("https://evilzoom.us/wc/join/123", pattern: "zoom.us/wc", expected: false, name: "evilzoom.us rejected")
        checkMatch("https://us02web.zoom.us/wcfake", pattern: "zoom.us/wc", expected: false, name: "wcfake path rejected")

        // Bare domain with slash: meet.google.com/
        checkMatch("https://meet.google.com/abc-defg-hij", pattern: "meet.google.com/", expected: true, name: "meet.google.com/ matches meet call")
        checkMatch("https://evilmeet.google.com/abc", pattern: "meet.google.com/", expected: false, name: "evilmeet.google.com rejected")
        checkMatch("https://mail.google.com/", pattern: "meet.google.com/", expected: false, name: "mail.google.com rejected")

        return reporter.failureCount
    }

    // MARK: - Ignored Apps Precedence Regression Cases

    private static func runIgnoredAppsPrecedenceCases() -> Int {
        let reporter = SelfTestReporter()

        func checkIgnored(
            name: String,
            processes: [AudioProcess],
            ignoredApps: Set<String>,
            meetingApps: Set<String> = Preferences.defaultMeetingApps,
            nativePlayers: Set<String> = Preferences.defaultNativePlayers,
            browsers: Set<String> = Preferences.defaultBrowsers,
            expectedState: SessionState,
            expectInspectorCalled: Bool = false
        ) {
            var inspectorCalled = false
            let classification = SessionDetector.classify(
                processes: processes,
                ignoredApps: ignoredApps,
                meetingApps: meetingApps,
                nativePlayers: nativePlayers,
                browsers: browsers,
                tabInspector: { bundleID in
                    inspectorCalled = true
                    return TabInspection(
                        bundleID: bundleID,
                        activeTabURL: "https://www.youtube.com/watch?v=123",
                        allTabURLs: [],
                        verdict: .video("https://www.youtube.com/watch?v=123"),
                        reason: "test video",
                        scriptError: nil
                    )
                }
            )

            let statePassed = classification.state == expectedState
            let inspectorPassed = inspectorCalled == expectInspectorCalled
            let passed = statePassed && inspectorPassed
            var details: [String] = []
            if !statePassed {
                details.append("expected state \(expectedState), got \(classification.state) (\(classification.reason))")
            }
            if !inspectorPassed {
                details.append("expected tabInspector called: \(expectInspectorCalled), actual: \(inspectorCalled)")
            }
            reporter.record(name, passed: passed, details: details)
        }

        // Stage 1 (Mic): Ignored app with live mic is NOT a meeting
        checkIgnored(
            name: "ignored app holding mic is idle",
            processes: [AudioProcess(bundleID: "com.spotify.client", isRunningInput: true)],
            ignoredApps: ["com.spotify.client"],
            meetingApps: ["com.spotify.client", "us.zoom.xos"],
            expectedState: .idle
        )

        // Stage 1 (Mic): Ignored app helper holding mic is NOT a meeting
        checkIgnored(
            name: "ignored app helper holding mic is idle",
            processes: [AudioProcess(bundleID: "com.spotify.client.helper", isRunningInput: true)],
            ignoredApps: ["com.spotify.client"],
            meetingApps: ["com.spotify.client", "us.zoom.xos"],
            expectedState: .idle
        )

        // Stage 2 (Player): Ignored native player holding output is NOT video
        checkIgnored(
            name: "ignored native player holding output is idle",
            processes: [AudioProcess(bundleID: "org.videolan.vlc", isRunningOutput: true)],
            ignoredApps: ["org.videolan.vlc"],
            nativePlayers: ["org.videolan.vlc"],
            expectedState: .idle
        )

        // Stage 2 (Player): Ignored native player helper holding output is NOT video
        checkIgnored(
            name: "ignored native player helper holding output is idle",
            processes: [AudioProcess(bundleID: "org.videolan.vlc.helper", isRunningOutput: true)],
            ignoredApps: ["org.videolan.vlc"],
            nativePlayers: ["org.videolan.vlc"],
            expectedState: .idle
        )

        // Stage 3 (Browser): Ignored browser holding output does NOT trigger AppleScript or video
        checkIgnored(
            name: "ignored browser holding output is idle and tab inspection never runs",
            processes: [AudioProcess(bundleID: "com.google.Chrome", isRunningOutput: true)],
            ignoredApps: ["com.google.Chrome"],
            browsers: ["com.google.Chrome"],
            expectedState: .idle,
            expectInspectorCalled: false
        )

        // Stage 3 (Browser): Ignored browser helper holding output does NOT trigger AppleScript
        checkIgnored(
            name: "ignored browser helper holding output is idle and tab inspection never runs",
            processes: [AudioProcess(bundleID: "com.google.Chrome.helper", isRunningOutput: true)],
            ignoredApps: ["com.google.Chrome"],
            browsers: ["com.google.Chrome"],
            expectedState: .idle,
            expectInspectorCalled: false
        )

        // Stage 3 (Safari GPU helper): Safari in ignoredApps suppresses com.apple.WebKit.GPU
        checkIgnored(
            name: "Safari in ignoredApps suppresses WebKit GPU process",
            processes: [AudioProcess(bundleID: "com.apple.WebKit.GPU", isRunningOutput: true)],
            ignoredApps: ["com.apple.Safari"],
            browsers: ["com.apple.Safari"],
            expectedState: .idle,
            expectInspectorCalled: false
        )

        // Contrast: Non-ignored browser holding output DOES trigger inspection
        checkIgnored(
            name: "non-ignored browser holding output triggers inspection",
            processes: [AudioProcess(bundleID: "com.google.Chrome.helper", isRunningOutput: true)],
            ignoredApps: ["com.spotify.client"],
            browsers: ["com.google.Chrome"],
            expectedState: .video,
            expectInspectorCalled: true
        )

        return reporter.failureCount
    }

    // MARK: - Unsupported Browser Security Regression Cases

    private static func runUnsupportedBrowserCases() -> Int {
        let reporter = SelfTestReporter()
        let suiteName = "com.mike.movebreak.tests.browser.\(UUID().uuidString)"
        guard let testDefaults = UserDefaults(suiteName: suiteName) else {
            reporter.check("could not instantiate isolated UserDefaults suite", false)
            return reporter.failureCount
        }
        reporter.check("browser preferences domain starts absent", testDefaults.persistentDomain(forName: suiteName) == nil)

        Preferences.withDefaults(testDefaults) {
            // Attempting to configure an unsupported browser is rejected
            testDefaults.set(["com.unsupported.browser", "com.malicious.app"], forKey: "browsers")
            reporter.check(
                "unsupported browsers rejected; falls back to default supported browsers",
                expected: Preferences.defaultBrowsers,
                actual: Preferences.browsers
            )

            // Configuring a mix of supported and unsupported keeps only supported
            testDefaults.set(["com.google.Chrome", "com.malicious.app"], forKey: "browsers")
            reporter.check(
                "mix of supported and unsupported keeps only supported",
                expected: Set(["com.google.Chrome"]),
                actual: Preferences.browsers
            )
        }

        // BrowserTabInspector support verification
        reporter.check(
            "Chrome is supported",
            expected: true,
            actual: BrowserTabInspector.isBrowserSupported(bundleID: "com.google.Chrome")
        )
        reporter.check(
            "Safari is supported",
            expected: true,
            actual: BrowserTabInspector.isBrowserSupported(bundleID: "com.apple.Safari")
        )
        reporter.check(
            "Arbitrary app is NOT supported",
            expected: false,
            actual: BrowserTabInspector.isBrowserSupported(bundleID: "com.malicious.app")
        )
        reporter.check(
            "Firefox is NOT supported (no AppleScript tab dictionary)",
            expected: false,
            actual: BrowserTabInspector.isBrowserSupported(bundleID: "org.mozilla.firefox")
        )

        // Inspecting an unsupported browser returns unknown and never runs AppleScript
        let inspector = BrowserTabInspector()
        let inspection = inspector.inspectFresh(bundleID: "com.malicious.app")
        reporter.check(
            "inspecting unsupported browser returns unknown verdict",
            expected: TabVerdict.unknown,
            actual: inspection.verdict
        )
        reporter.check(
            "inspecting unsupported browser gives unsupported reason",
            expected: "no AppleScript tab support for this browser",
            actual: inspection.reason
        )
        reporter.check(
            "inspecting unsupported browser has no scriptError",
            expected: nil,
            actual: inspection.scriptError
        )

        // SessionDetector with an unsupported browser process remains idle
        var inspectorInvoked = false
        let classification = SessionDetector.classify(
            processes: [AudioProcess(bundleID: "com.malicious.app", isRunningOutput: true)],
            ignoredApps: [],
            meetingApps: [],
            nativePlayers: [],
            browsers: ["com.malicious.app"],
            tabInspector: { bundleID in
                inspectorInvoked = true
                return inspector.inspectFresh(bundleID: bundleID)
            }
        )
        reporter.check(
            "unsupported browser stream results in idle state",
            expected: SessionState.idle,
            actual: classification.state
        )
        reporter.check(
            "inspector was called safely without error",
            expected: true,
            actual: inspectorInvoked
        )

        removeDefaultsDomain(testDefaults, named: suiteName, reporter: reporter)

        return reporter.failureCount
    }

    // MARK: - Video vs Music Tab Classification Cases

    // MARK: - Secret Input, Terminal Echo Suppression & Redaction Cases

    private static func runSecretRedactionCases() -> Int {
        let reporter = SelfTestReporter()

        let sentinelCredential = "SENTINEL_TOKEN_SECRET_987654321"

        // 1. KeychainError descriptions never contain secrets or sentinel material
        let errorCases: [KeychainError] = [
            .itemNotFound(account: "testAccount", service: "testService"),
            .addFailed(status: errSecDuplicateItem),
            .updateFailed(status: errSecItemNotFound),
            .readFailed(status: errSecAuthFailed),
            .deleteFailed(status: -1),
            .decodingFailed,
        ]
        for err in errorCases {
            let desc = err.description
            reporter.check("KeychainError does not leak secret in description", passed: !desc.contains(sentinelCredential))
        }

        // 2. Interactive PTY terminal echo suppression
        var master: Int32 = 0
        var slave: Int32 = 0
        if openpty(&master, &slave, nil, nil, nil) == 0 {
            let secretPayload = "sentinel_pty_secret_pass\n"
            let bytesWritten = secretPayload.withCString {
                write(master, $0, secretPayload.utf8.count)
            }
            reporter.check("PTY secret fixture is written completely", bytesWritten == secretPayload.utf8.count)
            let result: (Bool, String?, Bool)?
            do {
                result = try SelfTestSupport.withStandardInput(from: slave) {
                    var before = termios()
                    let readBefore = tcgetattr(STDIN_FILENO, &before) == 0
                    let echoEnabledInitially = readBefore && (before.c_lflag & tcflag_t(ECHO)) != 0
                    let readValue = SecretInput.readSecret(prompt: nil)
                    var after = termios()
                    let readAfter = tcgetattr(STDIN_FILENO, &after) == 0
                    let echoRestoredAfterwards = readAfter && (after.c_lflag & tcflag_t(ECHO)) != 0
                    return (echoEnabledInitially, readValue, echoRestoredAfterwards)
                }
            } catch {
                result = nil
                reporter.check("PTY stdin redirection infrastructure succeeds", false, detail: "\(error)")
            }
            close(slave)

            var echoedBytes = [UInt8](repeating: 0, count: 512)
            let flags = fcntl(master, F_GETFL, 0)
            _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)
            let n = read(master, &echoedBytes, echoedBytes.count)
            close(master)

            let echoedString = n > 0 ? (String(bytes: echoedBytes[0..<n], encoding: .utf8) ?? "") : ""

            reporter.check("PTY slave has echo initially", passed: result?.0 == true)
            reporter.check("readSecret accurately reads secret from terminal", passed: result?.1 == "sentinel_pty_secret_pass")
            reporter.check("readSecret does NOT echo secret back to terminal", passed: !echoedString.contains("sentinel_pty_secret_pass"))
            reporter.check("readSecret restores terminal echo after reading", passed: result?.2 == true)
        } else {
            reporter.check("openpty available for echo testing", passed: false, detail: "openpty failed")
        }

        // 3. SecretInput non-interactive pipe reader
        var pipeFds: [Int32] = [0, 0]
        if pipe(&pipeFds) == 0 {
            let testInput = "noninteractive_secret_123\n"
            let bytesWritten = testInput.withCString {
                write(pipeFds[1], $0, testInput.utf8.count)
            }
            reporter.check("pipe secret fixture is written completely", bytesWritten == testInput.utf8.count)
            close(pipeFds[1])
            let pipeRead: String?
            do {
                pipeRead = try SelfTestSupport.withStandardInput(from: pipeFds[0]) {
                    SecretInput.readSecret(prompt: nil)
                }
            } catch {
                pipeRead = nil
                reporter.check("pipe stdin redirection infrastructure succeeds", false, detail: "\(error)")
            }
            close(pipeFds[0])

            reporter.check("non-interactive pipe input reads accurately", passed: pipeRead == "noninteractive_secret_123")
        } else {
            reporter.check("pipe available for non-interactive input testing", passed: false)
        }

        // A redirection failure must throw, skip the body, restore stdin, and close its saved copy.
        let descriptorsBeforeFailure = SelfTestSupport.openFileDescriptorCount()
        var invalidRedirectionThrew = false
        var invalidBodyRan = false
        do {
            _ = try SelfTestSupport.withStandardInput(from: -1) {
                invalidBodyRan = true
            }
        } catch {
            invalidRedirectionThrew = true
        }
        let descriptorsAfterFailure = SelfTestSupport.openFileDescriptorCount()
        reporter.check(
            "stdin redirection failure is observable and leak-free",
            invalidRedirectionThrew && !invalidBodyRan && descriptorsAfterFailure == descriptorsBeforeFailure,
            detail: "before=\(descriptorsBeforeFailure), after=\(descriptorsAfterFailure)"
        )

        let descriptorsBeforeBodyFailure = SelfTestSupport.openFileDescriptorCount()
        var throwingPipe: [Int32] = [-1, -1]
        if pipe(&throwingPipe) == 0 {
            close(throwingPipe[1])
            var bodyFailureObserved = false
            do {
                _ = try SelfTestSupport.withStandardInput(from: throwingPipe[0]) {
                    throw NSError(domain: "SelfTestExpectedInputBodyFailure", code: 1)
                }
            } catch {
                bodyFailureObserved = true
            }
            close(throwingPipe[0])
            let descriptorsAfterBodyFailure = SelfTestSupport.openFileDescriptorCount()
            reporter.check(
                "stdin body failure restores input and descriptor baseline",
                bodyFailureObserved && descriptorsAfterBodyFailure == descriptorsBeforeBodyFailure,
                detail: "before=\(descriptorsBeforeBodyFailure), after=\(descriptorsAfterBodyFailure)"
            )
        } else {
            reporter.check("pipe available for stdin body-failure testing", false)
        }

        // 4. CLI Argument check: verify rejection of secret argument flags
        let forbiddenFlags = ["--token", "--token=example", "--secret", "--notion-token", "--groundwork-token", "--api-key"]
        for flag in forbiddenFlags {
            let isRejected = !validateNoSecretArguments(["--help", flag])
            reporter.check("CLI argument '\(flag)' rejected from process arguments", passed: isRejected)
        }

        reporter.check("benign CLI arguments accepted by production validator", passed: validateNoSecretArguments(["--help", "--diagnose", "--verbose", "--self-test"]))

        // 5. Diagnostic URL redaction: synthetic credentials, query, fragment and deep-path
        // sentinels must never reach default (non-verbose) diagnostics. Output is host-only.
        let redactionFixtures: [(name: String, url: String, expected: String, forbidden: [String])] = [
            ("userinfo, query and fragment", "https://SENTINEL_USER:SENTINEL_PASS@example.test:8443/watch/SENTINEL_PATH?token=SENTINEL_QUERY#SENTINEL_FRAGMENT",
             "example.test", ["SENTINEL_USER", "SENTINEL_PASS", "SENTINEL_PATH", "SENTINEL_QUERY", "SENTINEL_FRAGMENT", "8443"]),
            ("schemeless userinfo", "SENTINEL_USER:SENTINEL_PASS@example.test/a/SENTINEL_PATH?k=SENTINEL_QUERY#SENTINEL_FRAGMENT",
             "example.test", ["SENTINEL_USER", "SENTINEL_PASS", "SENTINEL_PATH", "SENTINEL_QUERY", "SENTINEL_FRAGMENT"]),
            ("query only", "https://example.test?access_token=SENTINEL_QUERY", "example.test",
             ["SENTINEL_QUERY", "access_token"]),
            ("fragment only", "https://example.test/#access_token=SENTINEL_FRAGMENT", "example.test",
             ["SENTINEL_FRAGMENT", "access_token"]),
            ("single segment with query", "https://example.test/room?key=SENTINEL_QUERY", "example.test",
             ["SENTINEL_QUERY", "key=", "room"]),
            ("percent-encoded deep path", "https://example.test/a/%53ENTINEL_PATH/b?x=SENTINEL_QUERY", "example.test",
             ["SENTINEL_QUERY", "%53ENTINEL_PATH"]),
            ("first-segment sentinel", "https://example.test/SENTINEL_ROOM/x", "example.test", ["SENTINEL_ROOM"]),
            ("capability token first segment", "https://example.test/sk_live_ABC123def456/x", "example.test", ["sk_live_ABC123def456"]),
        ]
        for fixture in redactionFixtures {
            let shown = URLDisplay.sanitize(fixture.url, verbose: false)
            let leaked = fixture.forbidden.filter { shown.contains($0) }
            reporter.check(
                "diagnostic URL redaction (\(fixture.name)) emits only the bare host",
                passed: shown == fixture.expected && leaked.isEmpty,
                detail: "got \(shown), leaked \(leaked)"
            )
        }
        reporter.check(
            "verbose URL display is the only path that preserves the full URL",
            passed: URLDisplay.sanitize("https://example.test/a?q=SENTINEL_QUERY", verbose: true) == "https://example.test/a?q=SENTINEL_QUERY"
        )
        reporter.check(
            "URLDisplay.sanitize(nil) emits the none marker",
            expected: "‹none›",
            actual: URLDisplay.sanitize(nil, verbose: false)
        )
        reporter.check(
            "URLDisplay.sanitize(\"\") emits the none marker",
            expected: "‹none›",
            actual: URLDisplay.sanitize("", verbose: false)
        )
        reporter.check(
            "URLDisplay.sanitize(\"%%%\") emits the unparseable marker",
            expected: "‹unparseable›",
            actual: URLDisplay.sanitize("%%%", verbose: false)
        )

        return reporter.failureCount
    }

    private struct InjectedCaptureFailure: Error, Equatable {
        let marker: Int
    }

    private enum CaptureScenario: String, CaseIterable {
        case success = "successful capture"
        case stderrPipe = "stderr pipe creation failure"
        case duplicate = "standard descriptor duplication failure"
        case redirect = "stdout/stderr redirect failure"
        case throwingBody = "throwing body"
        case read = "captured stream read failure"

        var redirectsStandardStreams: Bool {
            switch self {
            case .success, .redirect, .throwingBody, .read: return true
            case .stderrPipe, .duplicate: return false
            }
        }
    }

    private struct DescriptorIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let specialDevice: dev_t
    }

    private static func descriptorIdentity(_ descriptor: Int32) -> DescriptorIdentity? {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return nil }
        return DescriptorIdentity(device: info.st_dev, inode: info.st_ino, specialDevice: info.st_rdev)
    }

    private static func standardStreamIdentities() -> [DescriptorIdentity?] {
        [descriptorIdentity(STDOUT_FILENO), descriptorIdentity(STDERR_FILENO)]
    }

    /// Fails the `occurrence`th `dup2` aimed at `target`; when `performFirst` is set the real
    /// call still runs so an injected restore failure cannot leave a stream redirected.
    private static func failingDuplicate2(
        target: Int32,
        occurrence: Int,
        performFirst: Bool = false
    ) -> (Int32, Int32) -> Int32 {
        var calls = 0
        return { source, destination in
            guard destination == target else { return Darwin.dup2(source, destination) }
            calls += 1
            guard calls == occurrence else { return Darwin.dup2(source, destination) }
            if performFirst { _ = Darwin.dup2(source, destination) }
            errno = EIO
            return -1
        }
    }

    private static func failedOperation(_ error: Error) -> String? {
        guard case SelfTestInfrastructureError.posix(let operation, _)? = error as? SelfTestInfrastructureError else {
            return nil
        }
        return operation
    }

    /// Runs one capture attempt for `scenario` and reports whether its observable outcome matched.
    private static func exerciseCapture(_ scenario: CaptureScenario) -> [String] {
        var operations = SelfTestCaptureOperations.system
        let bodyFailure = InjectedCaptureFailure(marker: 146)
        var body: () throws -> Void = {
            print("captured-out", terminator: "")
            fputs("captured-err", stderr)
        }
        var expectedOperations: [String] = []
        switch scenario {
        case .success:
            break
        case .stderrPipe:
            var pipeCalls = 0
            operations.makePipe = { descriptors in
                pipeCalls += 1
                guard pipeCalls == 2 else { return Darwin.pipe(descriptors) }
                errno = EMFILE
                return -1
            }
            expectedOperations = ["create stderr capture pipe"]
        case .duplicate:
            operations.duplicate = { descriptor in
                guard descriptor == STDERR_FILENO else { return Darwin.dup(descriptor) }
                errno = EMFILE
                return -1
            }
            expectedOperations = ["duplicate stderr"]
        case .redirect:
            expectedOperations = ["redirect stdout", "redirect stderr"]
        case .throwingBody:
            body = { throw bodyFailure }
        case .read:
            operations.read = { _, _, _ in
                errno = EIO
                return -1
            }
            expectedOperations = ["read captured stdout"]
        }

        var problems: [String] = []
        let attempts: [SelfTestCaptureOperations]
        if scenario == .redirect {
            var stdoutFailure = operations
            stdoutFailure.duplicate2 = failingDuplicate2(target: STDOUT_FILENO, occurrence: 1)
            var stderrFailure = operations
            stderrFailure.duplicate2 = failingDuplicate2(target: STDERR_FILENO, occurrence: 1)
            attempts = [stdoutFailure, stderrFailure]
        } else {
            attempts = [operations]
        }
        for (index, attemptOperations) in attempts.enumerated() {
            let streamsBefore = standardStreamIdentities()
            do {
                let captured = try SelfTestSupport.captureOutput(operations: attemptOperations, block: body)
                if scenario != .success {
                    problems.append("capture unexpectedly succeeded")
                } else if captured.stdout != "captured-out" || captured.stderr != "captured-err" {
                    problems.append("captured stdout=\(captured.stdout), stderr=\(captured.stderr)")
                }
            } catch {
                switch scenario {
                case .success:
                    problems.append("unexpected error: \(error)")
                case .throwingBody:
                    if (error as? InjectedCaptureFailure) != bodyFailure {
                        problems.append("body error was replaced by \(error)")
                    }
                default:
                    if failedOperation(error) != expectedOperations[index] {
                        problems.append("expected \(expectedOperations[index]), got \(error)")
                    }
                }
            }
            if scenario.redirectsStandardStreams && standardStreamIdentities() != streamsBefore {
                problems.append("standard output/error were not restored")
            }
        }
        return problems
    }

    private static func runOutputCaptureOwnershipCases() -> Int {
        let reporter = SelfTestReporter()
        for scenario in CaptureScenario.allCases {
            var problems = autoreleasepool { exerciseCapture(scenario) }
            let before = SelfTestSupport.openFileDescriptorCount()
            for _ in 0..<20 {
                problems += autoreleasepool { exerciseCapture(scenario) }
            }
            let after = SelfTestSupport.openFileDescriptorCount()
            reporter.check(
                "capture \(scenario.rawValue): outcome and stream restoration hold for every iteration",
                problems.isEmpty,
                detail: problems.first ?? ""
            )
            reporter.check(
                "capture \(scenario.rawValue): 20 iterations restore warmed descriptor baseline",
                before == after,
                detail: "before=\(before), after=\(after)"
            )
        }

        // An injected restore failure performs the real restore first, so the stream is safe while
        // the typed error and body-error precedence are observed.
        let bodyFailure = InjectedCaptureFailure(marker: 147)
        for bodyThrows in [false, true] {
            var operations = SelfTestCaptureOperations.system
            operations.duplicate2 = failingDuplicate2(target: STDOUT_FILENO, occurrence: 2, performFirst: true)
            let streamsBefore = standardStreamIdentities()
            let before = SelfTestSupport.openFileDescriptorCount()
            var observed: Error?
            do {
                _ = try SelfTestSupport.captureOutput(operations: operations) {
                    if bodyThrows { throw bodyFailure }
                }
            } catch {
                observed = error
            }
            let after = SelfTestSupport.openFileDescriptorCount()
            let outcomeMatches = bodyThrows
                ? (observed as? InjectedCaptureFailure) == bodyFailure
                : observed.map(failedOperation) == "restore stdout"
            reporter.check(
                bodyThrows
                    ? "capture restore failure preserves the original body error"
                    : "capture restore failure is a typed restore stdout error",
                outcomeMatches && before == after && standardStreamIdentities() == streamsBefore,
                detail: "error=\(observed.map { "\($0)" } ?? "none"), before=\(before), after=\(after)"
            )
        }
        return reporter.failureCount
    }

    static func run() -> Int {
        var failures = 0
        print("Runtime configuration: numeric bounds and safety")
        failures += runNumericPreferencesCases()
        print("")
        print("Runtime configuration: list normalization and limits")
        failures += runListNormalizationCases()
        print("")
        print("URL pattern matching and host boundary enforcement")
        failures += runHostBoundaryCases()
        print("")
        print("Ignored apps precedence across all detection stages")
        failures += runIgnoredAppsPrecedenceCases()
        print("")
        print("Unsupported browser security and AppleScript allowlist")
        failures += runUnsupportedBrowserCases()
        print("")
        print("Secret input, terminal echo suppression & redaction")
        failures += runSecretRedactionCases()
        print("")
        print("Self-test output capture descriptor ownership")
        failures += runOutputCaptureOwnershipCases()
        return failures
    }
}
