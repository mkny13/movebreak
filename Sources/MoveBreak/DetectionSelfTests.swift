import AppKit
import Darwin
import Foundation

enum DetectionSelfTests {
    private final class TestClock {
        var current = Date(timeIntervalSince1970: 1_000)

        func advance(_ interval: TimeInterval) {
            current = current.addingTimeInterval(interval)
        }
    }

    private static func runAudioReadOptimizationCases() -> Int {
        let reporter = SelfTestReporter()
        var pidReads = 0, bundleReads = 0, fallbackReads = 0
        let monitor = AudioActivityMonitor(reader: AudioPropertyReader(
            objectIDs: { [1, 2, 3] },
            pid: { id in pidReads += 1; return pid_t(100 + id) },
            bundleID: { id in bundleReads += 1; return id == 2 ? "com.zoom.us" : nil },
            runningInput: { $0 == 2 },
            runningOutput: { $0 == 3 }
        ), fallbackBundleID: { _, _ in fallbackReads += 1; return "com.apple.Music" })
        let active = monitor.activeSnapshot()
        reporter.check("inactive objects skip identity reads", pidReads == 2 && bundleReads == 2)
        reporter.check("active input and output retain complete identity", active.count == 2 && active[0].isRunningInput && active[1].isRunningOutput)
        reporter.check("missing active bundle uses fallback only once", fallbackReads == 1 && active[1].bundleID == "com.apple.Music")

        var instant = Date(timeIntervalSince1970: 1_000), resolutions = 0
        let lookup = RunningAppLookup(lifetime: 5, now: { instant }) { pid in resolutions += 1; return "app.\(pid).\(resolutions)" }
        _ = lookup.bundleID(forPID: 7, objectID: 70)
        _ = lookup.bundleID(forPID: 7, objectID: 70)
        reporter.check("fallback identity is reused across polls", resolutions == 1)
        lookup.retain(objectIDs: [])
        _ = lookup.bundleID(forPID: 7, objectID: 70)
        reporter.check("disappeared object invalidates cached identity", resolutions == 2)
        instant = instant.addingTimeInterval(6)
        _ = lookup.bundleID(forPID: 7, objectID: 70)
        reporter.check("fallback identity expires", resolutions == 3)
        _ = lookup.bundleID(forPID: 7, objectID: 71)
        reporter.check("reused PID on another object cannot inherit identity", resolutions == 4)
        return reporter.failureCount
    }

    // MARK: - Serialized Polling and Lifecycle Cases

    private static func runSerializedPollingCases() -> Int {
        let reporter = SelfTestReporter()

        let callbackQueue = DispatchQueue(label: "com.mike.movebreak.tests.poll-callback")
        let workerQueue = DispatchQueue(label: "com.mike.movebreak.tests.poll-worker")
        let scheduler = SerialPollScheduler(
            queue: workerQueue,
            completionQueue: callbackQueue
        )
        let countsLock = NSLock()
        var invocationCount = 0
        var activeCount = 0
        var maximumActiveCount = 0
        var acceptedCount = 0
        var firstReleaseSucceeded = false
        var pausedReleaseSucceeded = false
        var ordering: [String] = []

        let firstStarted = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        let firstCompleted = DispatchSemaphore(value: 0)
        let releasePaused = DispatchSemaphore(value: 0)
        defer {
            // A failed assertion must never leave either synthetic inspector blocked.
            releaseFirst.signal()
            releasePaused.signal()
            scheduler.shutdown()
            workerQueue.sync {}
            callbackQueue.sync {}
        }

        scheduler.resume()
        let firstScheduled = scheduler.request(
            inspect: {
                countsLock.withLock {
                    invocationCount += 1
                    activeCount += 1
                    maximumActiveCount = max(maximumActiveCount, activeCount)
                }
                firstStarted.signal()
                let releaseResult = releaseFirst.wait(timeout: .now() + 5)
                countsLock.withLock {
                    firstReleaseSucceeded = releaseResult == .success
                    activeCount -= 1
                }
                return 1
            },
            accept: { value in
                countsLock.withLock {
                    acceptedCount += 1
                    ordering.append("accepted")
                }
                return value
            },
            completion: { _ in firstCompleted.signal() }
        )
        reporter.check("first poll is scheduled", firstScheduled)
        let firstStartResult = firstStarted.wait(timeout: .now() + 5)
        reporter.check(
            "slow synthetic inspector starts",
            firstStartResult == .success,
            detail: "inspector start wait timed out"
        )

        let skipped = (0..<100).filter { _ in
            !scheduler.request(inspect: { 99 }, accept: { $0 }, completion: { _ in })
        }.count
        reporter.check("ticks are skipped while a poll is in flight", skipped == 100)
        reporter.check("slow ticks never overlap", countsLock.withLock { invocationCount == 1 && maximumActiveCount == 1 })

        let mutationRan = DispatchSemaphore(value: 0)
        scheduler.perform {
            countsLock.withLock { ordering.append("mutation") }
            mutationRan.signal()
        }
        releaseFirst.signal()
        let firstCompletionResult = firstCompleted.wait(timeout: .now() + 5)
        reporter.check(
            "accepted poll completes",
            firstCompletionResult == .success,
            detail: "completion wait timed out"
        )
        let mutationResult = mutationRan.wait(timeout: .now() + 5)
        reporter.check(
            "queued detector mutation runs",
            mutationResult == .success,
            detail: "worker queue did not drain"
        )
        reporter.check(
            "synthetic inspector is released",
            countsLock.withLock { firstReleaseSucceeded },
            detail: "inspector release wait timed out"
        )
        reporter.check(
            "detector mutations wait behind an in-flight poll",
            countsLock.withLock { ordering == ["accepted", "mutation"] },
            detail: "observed order: \(countsLock.withLock { ordering })"
        )

        let secondCompleted = DispatchSemaphore(value: 0)
        reporter.check(
            "polling re-arms after completion",
            scheduler.request(
                inspect: {
                    countsLock.withLock {
                        invocationCount += 1
                        activeCount += 1
                        maximumActiveCount = max(maximumActiveCount, activeCount)
                        activeCount -= 1
                    }
                    return 2
                },
                accept: { value in
                    countsLock.withLock { acceptedCount += 1 }
                    return value
                },
                completion: { _ in secondCompleted.signal() }
            )
        )
        let secondCompletionResult = secondCompleted.wait(timeout: .now() + 5)
        reporter.check(
            "second poll completes",
            secondCompletionResult == .success,
            detail: "completion wait timed out"
        )

        let pausedStarted = DispatchSemaphore(value: 0)
        var pausedCompletionCount = 0
        let pausedScheduled = scheduler.request(
            inspect: {
                pausedStarted.signal()
                let releaseResult = releasePaused.wait(timeout: .now() + 5)
                countsLock.withLock { pausedReleaseSucceeded = releaseResult == .success }
                return 3
            },
            accept: { value in
                countsLock.withLock { acceptedCount += 1 }
                return value
            },
            completion: { _ in countsLock.withLock { pausedCompletionCount += 1 } }
        )
        reporter.check("pre-pause poll is scheduled", pausedScheduled)
        let pausedStartResult = pausedStarted.wait(timeout: .now() + 5)
        reporter.check(
            "pre-pause poll starts",
            pausedStartResult == .success,
            detail: "inspector start wait timed out"
        )
        scheduler.pause()
        releasePaused.signal()
        let workerDrained = DispatchSemaphore(value: 0)
        scheduler.perform { workerDrained.signal() }
        let workerDrainResult = workerDrained.wait(timeout: .now() + 5)
        reporter.check(
            "pre-pause poll drains after release",
            workerDrainResult == .success,
            detail: "worker queue barrier timed out"
        )
        let callbackDrained = DispatchSemaphore(value: 0)
        callbackQueue.async { callbackDrained.signal() }
        let callbackDrainResult = callbackDrained.wait(timeout: .now() + 5)
        reporter.check(
            "pre-pause callback queue drains",
            callbackDrainResult == .success,
            detail: "callback queue barrier timed out"
        )
        reporter.check(
            "pre-pause synthetic inspector is released",
            countsLock.withLock { pausedReleaseSucceeded },
            detail: "inspector release wait timed out"
        )
        reporter.check(
            "pause invalidates an in-flight result",
            countsLock.withLock { pausedCompletionCount == 0 },
            detail: "completion count: \(countsLock.withLock { pausedCompletionCount })"
        )
        reporter.check("pause prevents stale lifecycle acceptance", countsLock.withLock { acceptedCount == 2 })
        reporter.check("paused scheduler rejects ticks", !scheduler.request(inspect: { 4 }, accept: { $0 }, completion: { _ in }))

        scheduler.resume()
        let resumed = DispatchSemaphore(value: 0)
        reporter.check(
            "resume accepts new ticks",
            scheduler.request(inspect: { 5 }, accept: { $0 }, completion: { _ in resumed.signal() })
        )
        let resumedResult = resumed.wait(timeout: .now() + 5)
        reporter.check(
            "resumed poll completes",
            resumedResult == .success,
            detail: "completion wait timed out"
        )

        scheduler.shutdown()
        reporter.check("shutdown permanently rejects ticks", !scheduler.request(inspect: { 6 }, accept: { $0 }, completion: { _ in }))
        return reporter.failureCount
    }

    private static func runSessionLifecycleCases() -> Int {
        let reporter = SelfTestReporter()

        let configuration = SessionLifecycle.Configuration(
            debouncePolls: 2,
            sessionEndGrace: 10,
            declineCooldown: 30,
            timeoutCooldown: 15
        )
        let clock = TestClock()
        var lifecycle = SessionLifecycle(configuration: configuration) { clock.current }

        reporter.check("first active sample is debounced", lifecycle.observe(.meeting) == nil && lifecycle.state == .idle)
        reporter.check("second active sample starts and prompts session", lifecycle.observe(.meeting) == .meeting && lifecycle.sessionID == 1)
        reporter.check("stable active state does not prompt twice", lifecycle.observe(.meeting) == nil)
        reporter.check("meeting-to-video candidate is debounced", lifecycle.observe(.video) == nil && lifecycle.state == .meeting)
        reporter.check("meeting-to-video stays one continuous session", lifecycle.observe(.video) == nil && lifecycle.state == .video && lifecycle.sessionID == 1)

        _ = lifecycle.observe(.idle)
        _ = lifecycle.observe(.idle)
        clock.advance(5)
        _ = lifecycle.observe(.meeting)
        reporter.check("activity returning inside idle grace does not re-prompt", lifecycle.observe(.meeting) == nil && lifecycle.sessionID == 1)

        _ = lifecycle.observe(.idle)
        _ = lifecycle.observe(.idle)
        clock.advance(11)
        _ = lifecycle.observe(.idle)
        _ = lifecycle.observe(.meeting)
        reporter.check("activity after idle grace starts a new session", lifecycle.observe(.meeting) == .meeting && lifecycle.sessionID == 2)

        lifecycle.recordDecline()
        _ = lifecycle.observe(.idle)
        _ = lifecycle.observe(.idle)
        clock.advance(11)
        _ = lifecycle.observe(.idle)
        _ = lifecycle.observe(.meeting)
        reporter.check("decline cooldown suppresses a new session", lifecycle.observe(.meeting) == nil && lifecycle.sessionID == 3)
        clock.advance(20)
        reporter.check("active session prompts when decline cooldown expires", lifecycle.observe(.meeting) == .meeting)

        let timeoutClock = TestClock()
        var timeoutLifecycle = SessionLifecycle(configuration: configuration) { timeoutClock.current }
        _ = timeoutLifecycle.observe(.video)
        reporter.check("video session initially prompts", timeoutLifecycle.observe(.video) == .video)
        timeoutLifecycle.recordTimeout()
        _ = timeoutLifecycle.observe(.idle)
        _ = timeoutLifecycle.observe(.idle)
        timeoutClock.advance(11)
        _ = timeoutLifecycle.observe(.idle)
        _ = timeoutLifecycle.observe(.video)
        reporter.check("timeout cooldown suppresses a new session", timeoutLifecycle.observe(.video) == nil)
        timeoutClock.advance(5)
        reporter.check("active session prompts when timeout cooldown expires", timeoutLifecycle.observe(.video) == .video)

        return reporter.failureCount
    }

    private static func runPauseCases() -> Int {
        let reporter = SelfTestReporter()
        let configuration = SessionLifecycle.Configuration(
            debouncePolls: 2, sessionEndGrace: 60, declineCooldown: 45 * 60, timeoutCooldown: 15 * 60
        )
        /// Prompts in one meeting, pauses, then resumes into activity. Returns prompts after resuming.
        func promptsAfterPause(_ pause: TimeInterval, declined: Bool = false, timedOut: Bool = false)
            -> (prompts: Int, sessionID: Int) {
            let clock = TestClock()
            let detector = SessionDetector(lifecycleConfiguration: configuration, now: { clock.current })
            var prompts = 0
            detector.onPromptDue = { _ in prompts += 1 }
            func poll(_ times: Int) {
                for _ in 0..<times {
                    detector.accept(Classification(state: .meeting, reason: "", activeProcesses: [], inspections: []))
                    clock.advance(2)
                }
            }
            poll(3)
            if declined { detector.recordDecline() }
            if timedOut { detector.recordTimeout() }
            prompts = 0
            detector.recordPause()
            clock.advance(pause)
            detector.recordResume()
            poll(1)
            reporter.check("pause of \(Int(pause))s: one poll after resuming never prompts", prompts == 0)
            poll(4)
            return (prompts, detector.sessionID)
        }

        reporter.check("long pause is ten minutes", SessionLifecycle.longPause == 600)
        let short = promptsAfterPause(599)
        reporter.check("pause under ten minutes keeps the session", short.prompts == 0 && short.sessionID == 1)
        let long = promptsAfterPause(600)
        reporter.check("ten-minute pause starts a new session that prompts once", long.prompts == 1 && long.sessionID == 2)
        let declined = promptsAfterPause(20 * 60, declined: true)
        reporter.check("decline cooldown still applies across a long pause", declined.prompts == 0 && declined.sessionID == 2)
        let timedOut = promptsAfterPause(11 * 60, timedOut: true)
        reporter.check("timeout cooldown still applies across a long pause", timedOut.prompts == 0 && timedOut.sessionID == 2)
        let expired = promptsAfterPause(46 * 60, declined: true)
        reporter.check("expired cooldown does not hold back the new session", expired.prompts == 1)
        return reporter.failureCount
    }

    /// Uses the real checklist window, never put on screen.
    private static func runHeldPromptCases() -> Int {
        let reporter = SelfTestReporter()
        let checklist = RoutineWindowController()
        var window: FloatingPanel?
        checklist.presentPanel = { window = $0 }
        var state = SessionState.meeting
        var prompts: [SessionState] = []
        let gate = RoutineOfferGate(checklist: checklist, currentState: { state }, present: { prompts.append($0) })
        let routine = Routines.demoGenerated

        gate.request(for: .video)
        reporter.check("prompt appears at once with no checklist open", prompts == [.video])

        prompts = []
        checklist.show(routine)
        gate.request(for: .meeting)
        reporter.check("prompt is held while a checklist is open", prompts.isEmpty && checklist.isVisible)
        gate.request(for: .meeting)
        gate.request(for: .video)
        state = .video
        checklist.close()
        reporter.check("finished checklist releases one prompt for the current state",
                       prompts == [.video] && !checklist.isVisible)
        checklist.show(routine)
        checklist.close()
        reporter.check("released prompt does not return after the next checklist", prompts == [.video])

        prompts = []
        checklist.show(routine)
        gate.request(for: .meeting)
        window?.performClose(nil)
        reporter.check("title-bar close releases the held prompt once", prompts == [.video] && !checklist.isVisible)

        prompts = []
        checklist.show(routine)
        gate.request(for: .meeting)
        checklist.show(routine)
        reporter.check("replacing the checklist keeps the prompt held", prompts.isEmpty && checklist.isVisible)
        gate.discard()
        checklist.close()
        reporter.check("discarded prompt never appears", prompts.isEmpty && !checklist.isVisible)

        prompts = []
        state = .idle
        checklist.show(routine)
        gate.request(for: .meeting)
        checklist.close()
        reporter.check("prompt held past the end of its meeting appears without claiming one", prompts == [.idle])
        gate.request(for: .meeting)
        reporter.check("prompts appear at once again afterwards", prompts == [.idle, .meeting])
        return reporter.failureCount
    }

    /// Guards the bug that made stage 3 silently dead: audio is reported against helper
    /// processes, not the app itself, so `com.google.Chrome.helper` must resolve to
    /// `com.google.Chrome`. Observed live on a real machine — Chrome playback never
    /// reports as `com.google.Chrome`.
    private static func runIdentityCases() -> Int {
        let browsers = Preferences.browsers
        let meetings = Preferences.meetingApps

        let cases: [(process: String, set: Set<String>, expected: String?)] = [
            ("com.google.Chrome.helper",           browsers, "com.google.Chrome"),
            ("com.google.Chrome.helper.Renderer",  browsers, "com.google.Chrome"),
            ("com.google.Chrome",                  browsers, "com.google.Chrome"),
            ("com.apple.WebKit.GPU",               browsers, "com.apple.Safari"),
            ("com.apple.WebKit.WebContent",        browsers, "com.apple.Safari"),
            ("com.brave.Browser.helper",           browsers, "com.brave.Browser"),
            ("com.tinyspeck.slackmacgap.helper",   meetings, "com.tinyspeck.slackmacgap"),
            ("us.zoom.xos",                        meetings, "us.zoom.xos"),
            ("com.apple.Music",                    browsers, nil),
            ("com.google.ChromeSomethingElse",     browsers, nil),  // must not prefix-match
        ]

        let reporter = SelfTestReporter()
        for testCase in cases {
            let actual = BundleIdentity.owner(of: testCase.process, in: testCase.set)
            let passed = actual == testCase.expected
            reporter.check(
                testCase.process,
                passed,
                detail: "expected \(testCase.expected ?? "no match"), got \(actual ?? "no match")"
            )
        }
        return reporter.failureCount
    }

    private struct Case {
        let name: String
        let activeURL: String?
        let allURLs: [String]
        let expectVideo: Bool
        let expectMeeting: Bool

        init(name: String, activeURL: String?, allURLs: [String],
             expectVideo: Bool = false, expectMeeting: Bool = false) {
            self.name = name
            self.activeURL = activeURL
            self.allURLs = allURLs
            self.expectVideo = expectVideo
            self.expectMeeting = expectMeeting
        }
    }

    /// Catches two ways the catalog/seed split could silently break: two exercises
    /// slugging to the same id (the picker couldn't tell them apart), or a default seed
    /// referencing a name that doesn't match anything in the catalog (it would just
    /// vanish from "Do PT" etc. with no error).
    private static func runCatalogCases() -> Int {
        let reporter = SelfTestReporter()

        var seen: Set<String> = []
        for exercise in ExerciseCatalog.all {
            if seen.contains(exercise.id) {
                reporter.check("duplicate catalog id \"\(exercise.id)\" (from \"\(exercise.name)\")", false)
            }
            seen.insert(exercise.id)
        }
        if reporter.failureCount == 0 {
            reporter.check("\(ExerciseCatalog.all.count) catalog exercises, all ids unique", true)
        }

        for seed in RoutineStore.defaultSeeds {
            let missing = seed.exerciseIDs.filter { ExerciseCatalog.exercise(id: $0) == nil }
            reporter.check(
                "seed \"\(seed.name)\" resolves all \(seed.exerciseIDs.count) picks",
                missing.isEmpty,
                detail: "missing catalog ids: \(missing)"
            )
        }

        return reporter.failureCount
    }

    private static func runRoutineBoundaryCases() -> Int {
        let reporter = SelfTestReporter()
        let suiteName = "com.mike.movebreak.tests.routines.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            reporter.check("routine defaults fixture", false)
            return reporter.failureCount
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.removePersistentDomain(forName: suiteName)

        reporter.check("absent routines use seeds", RoutineStore(defaults: defaults).routines == RoutineStore.defaultSeeds)
        let corrupt = Data("{not json".utf8)
        defaults.set(corrupt, forKey: "savedRoutines")
        reporter.check(
            "undecodable routines use seeds without overwriting stored data",
            RoutineStore(defaults: defaults).routines == RoutineStore.defaultSeeds
                && defaults.data(forKey: "savedRoutines") == corrupt
        )
        defaults.set(Data("[]".utf8), forKey: "savedRoutines")
        let store = RoutineStore(defaults: defaults)
        reporter.check("saved empty list stays empty after reload", store.routines.isEmpty && RoutineStore(defaults: defaults).routines.isEmpty)

        let empty = store.addRoutine(named: "Empty")
        reporter.check("empty routine persists but is not offered", RoutineStore(defaults: defaults).routines == [empty] && store.resolvedRoutines.isEmpty)
        let first = ExerciseCatalog.jawAndTMJ[0]
        let second = ExerciseCatalog.sciatic[0]
        let saved = SavedRoutine(id: "mixed", name: "Mixed", exerciseIDs: [second.id, "missing-id", first.id])
        let resolved = store.routine(for: saved)
        reporter.check(
            "resolution skips missing IDs and retains pick and first-seen area order",
            resolved?.exercises.map(\.id) == [second.id, first.id]
                && resolved?.subtitle == "\(second.area) · \(first.area)"
                && resolved?.estimatedMinutes == RoutineStore.estimatedMinutes(forExerciseCount: 2)
                && store.routine(for: SavedRoutine(id: "missing", name: "Missing", exerciseIDs: ["missing-id"])) == nil
        )
        let duplicates = Routine(key: "duplicates", title: "Duplicates", subtitle: "", estimatedMinutes: 1, exercises: [first, first])
        let duplicateCompletion = RoutineSessionTracker(routine: duplicates).finish(
            checkedIDs: [first.id], actualDoses: [:], warningReasons: [:]
        )
        do {
            try duplicateCompletion?.request.validate()
            reporter.check("duplicate snapshot IDs are rejected by completion validation", false)
        } catch {
            reporter.check("duplicate snapshot IDs are rejected by completion validation", duplicateCompletion != nil)
        }
        store.setExercise(first.id, included: true, in: empty.id)
        store.setExercise(first.id, included: true, in: empty.id)
        reporter.check("repeated picker inclusion does not duplicate IDs", store.routines[0].exerciseIDs == [first.id])
        store.setExercise(first.id, included: false, in: empty.id)
        reporter.check("picker removal restores empty routine", store.routines[0].exerciseIDs.isEmpty && store.resolvedRoutines.isEmpty)

        let catalog = ExerciseCatalog.all
        let grouped = ExerciseCatalog.groupedByArea
        var firstAreas: [String] = []
        for exercise in catalog where !firstAreas.contains(exercise.area) { firstAreas.append(exercise.area) }
        reporter.check(
            "catalog grouping preserves area and within-area first appearance",
            grouped.map(\.area) == firstAreas
                && grouped.allSatisfy { group in
                    group.exercises.map(\.id) == catalog.filter { $0.area == group.area }.map(\.id)
                }
        )

        let walk = ExerciseCatalog.shoulders[0]
        let pause = ExerciseCatalog.shoulders[4]
        for exercises in [[], [walk], [pause], [pause, walk, first, pause]] {
            let routine = Routine(key: "order", title: "Order", subtitle: "", estimatedMinutes: 1, exercises: exercises)
            let shuffled = routine.shuffledForSession().exercises
            let tags = shuffled.map(\.treadmill)
            let walkCount = exercises.filter { $0.treadmill == .walkSafe }.count
            reporter.check(
                "local shuffle partitions \(exercises.count) picks without loss",
                shuffled.map(\.id).sorted() == exercises.map(\.id).sorted()
                    && tags.prefix(walkCount).allSatisfy { $0 == .walkSafe }
                    && tags.dropFirst(walkCount).allSatisfy { $0 == .pauseTreadmill }
            )
        }
        return reporter.failureCount
    }

    // MARK: - Cross-Browser Precedence Cases

    private static func runCrossBrowserPrecedenceCases() -> Int {
        let reporter = SelfTestReporter()
        let safari = "com.apple.Safari"
        let chrome = "com.google.Chrome"
        let videoURL = "https://www.youtube.com/watch?v=cross-browser"
        let meetingURL = "https://meet.google.com/abc-defg-hij"

        func inspection(bundleID: String, verdict: TabVerdict, reason: String) -> TabInspection {
            TabInspection(
                bundleID: bundleID,
                activeTabURL: nil,
                allTabURLs: [],
                verdict: verdict,
                reason: reason,
                scriptError: nil
            )
        }

        func check(
            _ name: String,
            verdicts: [String: TabInspection],
            expectedState: SessionState,
            expectedInspections: [String],
            expectedReason: String
        ) {
            // Multiple output streams for each owner model browser helper processes and
            // guard both deterministic sorting and one inspection per owning browser.
            let processes = [
                AudioProcess(bundleID: "com.google.Chrome.helper.Renderer", isRunningOutput: true),
                AudioProcess(bundleID: "com.apple.WebKit.WebContent", isRunningOutput: true),
                AudioProcess(bundleID: "com.google.Chrome.helper", isRunningOutput: true),
                AudioProcess(bundleID: "com.apple.WebKit.GPU", isRunningOutput: true),
            ]
            var callCounts: [String: Int] = [:]
            var callOrder: [String] = []
            let classification = SessionDetector.classify(
                processes: processes,
                ignoredApps: [],
                meetingApps: [],
                nativePlayers: [],
                browsers: [safari, chrome],
                tabInspector: { bundleID in
                    callCounts[bundleID, default: 0] += 1
                    callOrder.append(bundleID)
                    return verdicts[bundleID]!
                }
            )
            let inspectionOrder = classification.inspections.map(\.bundleID)
            let noDuplicates = callCounts.values.allSatisfy { $0 == 1 }
            reporter.record(
                name,
                passed: classification.state == expectedState
                    && classification.reason == expectedReason
                    && callOrder == expectedInspections
                    && inspectionOrder == expectedInspections
                    && noDuplicates,
                details: [
                    "expected \(expectedState) / \(expectedInspections) / \(expectedReason)",
                    "got \(classification.state) / \(inspectionOrder) / \(classification.reason); calls \(callCounts)",
                ]
            )
        }

        check(
            "later-sorted browser meeting outranks earlier video",
            verdicts: [
                safari: inspection(bundleID: safari, verdict: .video(videoURL), reason: "active tab is video"),
                chrome: inspection(bundleID: chrome, verdict: .meeting(meetingURL), reason: "active tab is a call"),
            ],
            expectedState: .meeting,
            expectedInspections: [safari, chrome],
            expectedReason: "\(chrome): active tab is a call — meet.google.com"
        )

        check(
            "earlier-sorted browser meeting wins without duplicate inspection",
            verdicts: [
                safari: inspection(bundleID: safari, verdict: .meeting(meetingURL), reason: "active tab is a call"),
                chrome: inspection(bundleID: chrome, verdict: .video(videoURL), reason: "active tab is video"),
            ],
            expectedState: .meeting,
            expectedInspections: [safari],
            expectedReason: "\(safari): active tab is a call — meet.google.com"
        )

        check(
            "video survives non-actionable verdict from another browser",
            verdicts: [
                safari: inspection(bundleID: safari, verdict: .video(videoURL), reason: "active tab is video"),
                chrome: inspection(bundleID: chrome, verdict: .unknown, reason: "tabs are ambiguous"),
            ],
            expectedState: .video,
            expectedInspections: [safari, chrome],
            expectedReason: "\(safari): active tab is video — www.youtube.com"
        )

        check(
            "music and unknown browsers remain idle",
            verdicts: [
                safari: inspection(
                    bundleID: safari,
                    verdict: .music("https://relisten.net/phish/1997/11/17"),
                    reason: "active tab is music"
                ),
                chrome: inspection(bundleID: chrome, verdict: .unknown, reason: "tabs are ambiguous"),
            ],
            expectedState: .idle,
            expectedInspections: [safari, chrome],
            expectedReason: "browser audio ignored — active tab is music"
        )

        return reporter.failureCount
    }

    // MARK: - Numeric Preferences Regression Cases

    private static func runClassificationCases() -> Int {
        let cases: [Case] = [
            // The original distinction: a paused tab never reaches this code at all
            // (no output stream), so anything here is already "something is playing".
            Case(name: "YouTube video in the active tab",
                 activeURL: "https://www.youtube.com/watch?v=abc123",
                 allURLs: [], expectVideo: true),

            Case(name: "YouTube Shorts in the active tab",
                 activeURL: "https://www.youtube.com/shorts/xyz",
                 allURLs: [], expectVideo: true),

            // Music must never fire.
            Case(name: "Relisten in the active tab",
                 activeURL: "https://relisten.net/phish/1997/11/17",
                 allURLs: [], expectVideo: false),

            Case(name: "SiriusXM in the active tab",
                 activeURL: "https://player.siriusxm.com/home",
                 allURLs: [], expectVideo: false),

            Case(name: "YouTube Music is music, not video",
                 activeURL: "https://music.youtube.com/watch?v=abc123",
                 allURLs: [], expectVideo: false),

            Case(name: "archive.org details page (Relisten's source)",
                 activeURL: "https://archive.org/details/ph1997-11-17",
                 allURLs: [], expectVideo: false),

            // The ambiguity case that motivated this whole design.
            Case(name: "Relisten playing, working in a docs tab → no prompt",
                 activeURL: "https://docs.google.com/document/d/1",
                 allURLs: ["https://relisten.net/phish/1997/11/17",
                           "https://docs.google.com/document/d/1"],
                 expectVideo: false),

            Case(name: "Relisten + YouTube both open, YouTube active → video",
                 activeURL: "https://www.youtube.com/watch?v=abc123",
                 allURLs: ["https://relisten.net/phish/1997/11/17",
                           "https://www.youtube.com/watch?v=abc123"],
                 expectVideo: true),

            Case(name: "Relisten + YouTube both open, Relisten active → no prompt",
                 activeURL: "https://relisten.net/phish/1997/11/17",
                 allURLs: ["https://relisten.net/phish/1997/11/17",
                           "https://www.youtube.com/watch?v=abc123"],
                 expectVideo: false),

            Case(name: "Relisten + YouTube open, neither active → ambiguous, no prompt",
                 activeURL: "https://mail.google.com/",
                 allURLs: ["https://relisten.net/phish/1997/11/17",
                           "https://www.youtube.com/watch?v=abc123",
                           "https://mail.google.com/"],
                 expectVideo: false),

            // Fallback scan: video in a background window, nothing musical open.
            Case(name: "Video in a background window, no music → video",
                 activeURL: "https://mail.google.com/",
                 allURLs: ["https://www.youtube.com/watch?v=abc123",
                           "https://mail.google.com/"],
                 expectVideo: true),

            Case(name: "Two video tabs, neither active → ambiguous, no prompt",
                 activeURL: "https://mail.google.com/",
                 allURLs: ["https://www.youtube.com/watch?v=a",
                           "https://vimeo.com/12345",
                           "https://mail.google.com/"],
                 expectVideo: false),

            // Host matching details.
            Case(name: "www. prefix still matches a bare-domain pattern",
                 activeURL: "https://www.vimeo.com/12345",
                 allURLs: [], expectVideo: true),

            Case(name: "YouTube home page is not a video",
                 activeURL: "https://www.youtube.com/",
                 allURLs: [], expectVideo: false),

            Case(name: "Unrelated site → no prompt",
                 activeURL: "https://news.ycombinator.com/",
                 allURLs: ["https://news.ycombinator.com/"], expectVideo: false),

            Case(name: "No tabs at all → no prompt",
                 activeURL: nil, allURLs: [], expectVideo: false),

            // Browser calls. Chrome releases the mic stream when a Meet call is muted, so
            // the stage-1 mic signal disappears and only the URL identifies the call.
            Case(name: "Google Meet in the active tab → meeting",
                 activeURL: "https://meet.google.com/abc-defg-hij",
                 allURLs: [], expectMeeting: true),

            Case(name: "Meet in a background window → meeting",
                 activeURL: "https://mail.google.com/",
                 allURLs: ["https://meet.google.com/abc-defg-hij",
                           "https://mail.google.com/"],
                 expectMeeting: true),

            Case(name: "Meet call outranks a music tab (muted Meet + phish.in)",
                 activeURL: "https://mail.google.com/",
                 allURLs: ["https://relisten.net/phish/1997/11/17",
                           "https://meet.google.com/abc-defg-hij",
                           "https://mail.google.com/"],
                 expectMeeting: true),

            Case(name: "Teams web call → meeting",
                 activeURL: "https://teams.microsoft.com/v2/#/conversations/x",
                 allURLs: [], expectMeeting: true),

            Case(name: "Zoom web client → meeting",
                 activeURL: "https://us02web.zoom.us/wc/join/123456",
                 allURLs: [], expectMeeting: true),

            Case(name: "Gmail alone is not a meeting",
                 activeURL: "https://mail.google.com/",
                 allURLs: ["https://mail.google.com/"]),
        ]

        let reporter = SelfTestReporter()
        for testCase in cases {
            let (verdict, reason) = BrowserTabInspector.classify(
                activeURL: testCase.activeURL, allURLs: testCase.allURLs
            )
            let passed = verdict.isVideo == testCase.expectVideo
                && verdict.isMeeting == testCase.expectMeeting
            func label(video: Bool, meeting: Bool) -> String {
                if meeting { return "MEETING" }
                if video { return "VIDEO" }
                return "no prompt"
            }

            reporter.record(
                testCase.name,
                passed: passed,
                details: [
                    "expected \(label(video: testCase.expectVideo, meeting: testCase.expectMeeting)), "
                        + "got \(label(video: verdict.isVideo, meeting: verdict.isMeeting)) — \(reason)"
                ],
                alwaysShowDetails: true
            )
        }
        return reporter.failureCount
    }


    private static func runLaunchModeCases() -> Int {
        let cases: [(name: String, arguments: [String], expected: LaunchMode)] = [
            ("empty arguments launch normally", [], .normal),
            ("demo flag shows prompt", ["--demo"], .demo),
            ("PT demo flag shows routine", ["--demo-pt"], .demoPT),
            ("builder demo flag shows editor", ["--demo-builder"], .demoBuilder),
            ("PT outranks prompt demo", ["--demo", "--demo-pt"], .demoPT),
            ("PT outranks builder demo", ["--demo-builder", "--demo-pt"], .demoPT),
            ("prompt outranks builder demo", ["--demo-builder", "--demo"], .demo),
        ]
        let reporter = SelfTestReporter()
        for testCase in cases {
            // Precedence is fixed, independent of the order of command-line flags.
            for arguments in [testCase.arguments, Array(testCase.arguments.reversed())] {
                let actual = LaunchMode(arguments: arguments)
                reporter.check(
                    "\(testCase.name): \(arguments)",
                    actual == testCase.expected,
                    detail: "expected \(testCase.expected), got \(actual)"
                )
            }
        }
        return reporter.failureCount
    }

    // MARK: - Scan Boundary Matrix (#159)

    // Scan result (#159): no product defects were verified in the reviewed detection
    // pipeline and session boundaries.
    private static func runBoundaryMatrixCases() -> Int {
        let reporter = SelfTestReporter()

        // Debounce: one observation below the threshold changes nothing; exactly at it commits.
        let debounceConfig = SessionLifecycle.Configuration(
            debouncePolls: 3, sessionEndGrace: 10, declineCooldown: 30, timeoutCooldown: 15)
        let debounceClock = TestClock()
        var debounce = SessionLifecycle(configuration: debounceConfig) { debounceClock.current }
        let belowFirst = debounce.observe(.meeting), belowSecond = debounce.observe(.meeting)
        reporter.check("debounce: threshold-1 observations stay idle and silent",
                       belowFirst == nil && belowSecond == nil && debounce.state == .idle && debounce.sessionID == 0)
        reporter.check("debounce: exactly threshold observations commit and prompt once",
                       debounce.observe(.meeting) == .meeting && debounce.state == .meeting && debounce.sessionID == 1)
        var flapping = SessionLifecycle(configuration: debounceConfig) { debounceClock.current }
        _ = flapping.observe(.meeting); _ = flapping.observe(.meeting)
        _ = flapping.observe(.idle)
        _ = flapping.observe(.meeting); _ = flapping.observe(.meeting)
        reporter.check("debounce: an interrupting sample resets the streak", flapping.state == .idle && flapping.sessionID == 0)
        var immediate = SessionLifecycle(
            configuration: .init(debouncePolls: 1, sessionEndGrace: 10, declineCooldown: 30, timeoutCooldown: 15)
        ) { debounceClock.current }
        reporter.check("debounce: threshold 1 commits on the first sample", immediate.observe(.video) == .video)

        // Idle grace: strictly greater than the grace expires the session; at the boundary it continues.
        func graceOutcome(advancing interval: TimeInterval) -> (SessionState?, Int) {
            let clock = TestClock()
            var lifecycle = SessionLifecycle(
                configuration: .init(debouncePolls: 2, sessionEndGrace: 10, declineCooldown: 30, timeoutCooldown: 15)
            ) { clock.current }
            _ = lifecycle.observe(.meeting); _ = lifecycle.observe(.meeting)
            _ = lifecycle.observe(.idle); _ = lifecycle.observe(.idle)
            clock.advance(interval)
            _ = lifecycle.observe(.meeting)
            let prompt = lifecycle.observe(.meeting)
            return (prompt, lifecycle.sessionID)
        }
        let below = graceOutcome(advancing: 9.999)
        reporter.check("idle grace: just below expiry resumes the same session", below.0 == nil && below.1 == 1)
        let boundary = graceOutcome(advancing: 10)
        reporter.check("idle grace: exactly at expiry still resumes the same session", boundary.0 == nil && boundary.1 == 1)
        let past = graceOutcome(advancing: 10.001)
        reporter.check("idle grace: just past expiry starts a new prompting session", past.0 == .meeting && past.1 == 2)

        // Stale scheduler results: pause+resume and shutdown both invalidate a result in flight.
        let worker = DispatchQueue(label: "com.mike.movebreak.tests.boundary-worker")
        let callback = DispatchQueue(label: "com.mike.movebreak.tests.boundary-callback")
        let scheduler = SerialPollScheduler(queue: worker, completionQueue: callback)
        let lock = NSLock()
        var accepted = 0, delivered = 0
        func drain() { worker.sync {}; callback.sync {} }

        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        defer { release.signal(); scheduler.shutdown(); drain() }
        scheduler.resume()
        _ = scheduler.request(
            inspect: { started.signal(); _ = release.wait(timeout: .now() + 5); return 1 },
            accept: { lock.withLock { accepted += 1 }; return $0 },
            completion: { _ in lock.withLock { delivered += 1 } })
        _ = started.wait(timeout: .now() + 5)
        scheduler.pause(); scheduler.resume()
        reporter.check("stale result: busy slot still rejects ticks after pause/resume",
                       !scheduler.request(inspect: { 0 }, accept: { $0 }, completion: { _ in }))
        release.signal()
        drain()
        reporter.check("stale result: pause/resume discards the earlier generation's result",
                       lock.withLock { accepted == 0 && delivered == 0 })
        let rearmed = DispatchSemaphore(value: 0)
        reporter.check("stale result: slot is freed after the discarded poll",
                       scheduler.request(inspect: { 2 }, accept: { lock.withLock { accepted += 1 }; return $0 },
                                         completion: { _ in lock.withLock { delivered += 1 }; rearmed.signal() }))
        _ = rearmed.wait(timeout: .now() + 5)
        reporter.check("stale result: current generation is accepted and delivered", lock.withLock { accepted == 1 && delivered == 1 })

        let shutdownStarted = DispatchSemaphore(value: 0), shutdownRelease = DispatchSemaphore(value: 0)
        defer { shutdownRelease.signal() }
        scheduler.resume()
        _ = scheduler.request(
            inspect: { shutdownStarted.signal(); _ = shutdownRelease.wait(timeout: .now() + 5); return 3 },
            accept: { lock.withLock { accepted += 1 }; return $0 },
            completion: { _ in lock.withLock { delivered += 1 } })
        _ = shutdownStarted.wait(timeout: .now() + 5)
        scheduler.shutdown()
        shutdownRelease.signal()
        drain()
        reporter.check("stale result: shutdown discards an in-flight result", lock.withLock { accepted == 1 && delivered == 1 })

        // Browser tabs: empty/malformed URLs and active-vs-background precedence.
        let video = "https://www.youtube.com/watch?v=abc"
        let meet = "https://meet.google.com/abc-defg-hij"
        let music = "https://music.youtube.com/watch?v=abc"
        for (name, active) in [("nil", String?.none), ("empty", ""), ("malformed", "::not a url::")] {
            let result = BrowserTabInspector.classify(activeURL: active, allURLs: [])
            reporter.check("browser: \(name) active URL and no tabs is unknown", result.0 == .unknown)
        }
        let junk = BrowserTabInspector.classify(activeURL: "", allURLs: ["", "   ", "://", "::not a url::", video])
        reporter.check("browser: empty/malformed background entries do not hide one video tab", junk.0 == .video(video))
        let onlyJunk = BrowserTabInspector.classify(activeURL: nil, allURLs: ["", "   ", "://"])
        reporter.check("browser: only empty/malformed tabs is unknown", onlyJunk.0 == .unknown)
        reporter.check("browser: active music is not overridden by a background video",
                       BrowserTabInspector.classify(activeURL: music, allURLs: [video]).0 == .music(music))
        reporter.check("browser: active video is not overridden by a background meeting",
                       BrowserTabInspector.classify(activeURL: video, allURLs: [meet]).0 == .video(video))
        reporter.check("browser: unmatched active tab falls back to a background meeting",
                       BrowserTabInspector.classify(activeURL: "https://example.com/", allURLs: [video, meet]).0 == .meeting(meet))
        reporter.check("browser: two background videos stay ambiguous",
                       BrowserTabInspector.classify(activeURL: nil, allURLs: [video, video + "2"]).0 == .unknown)

        // Identity cache: lifetime boundary and PID reuse after expiry.
        var instant = Date(timeIntervalSince1970: 5_000)
        var owner = "app.first"
        var resolutions = 0
        let lookup = RunningAppLookup(lifetime: 5, now: { instant }) { _ in resolutions += 1; return owner }
        _ = lookup.bundleID(forPID: 9, objectID: 90)
        instant = instant.addingTimeInterval(4.999)
        reporter.check("identity cache: entry is reused just before expiry",
                       lookup.bundleID(forPID: 9, objectID: 90) == "app.first" && resolutions == 1)
        instant = Date(timeIntervalSince1970: 5_005)
        owner = "app.second"
        reporter.check("identity cache: entry is re-resolved exactly at expiry, so a reused PID gets its new owner",
                       lookup.bundleID(forPID: 9, objectID: 90) == "app.second" && resolutions == 2)
        owner = "app.third"
        lookup.retain(objectIDs: [90])
        reporter.check("identity cache: retain keeps unexpired entries for live objects",
                       lookup.bundleID(forPID: 9, objectID: 90) == "app.second" && resolutions == 2)
        instant = instant.addingTimeInterval(5)
        lookup.retain(objectIDs: [90])
        reporter.check("identity cache: retain drops expired entries even for live objects",
                       lookup.bundleID(forPID: 9, objectID: 90) == "app.third" && resolutions == 3)

        let apps: Set<String> = ["com.google.Chrome"]
        reporter.check("bundle identity: sibling prefix without a dot is not a helper",
                       BundleIdentity.owner(of: "com.google.ChromeRemoteDesktop", in: apps) == nil)
        reporter.check("bundle identity: empty and nil IDs belong to nothing",
                       !BundleIdentity.belongs("", to: apps) && !BundleIdentity.belongs(nil, to: apps))
        reporter.check("bundle identity: a trailing dot alone is not a helper",
                       BundleIdentity.owner(of: "com.google.Chrome.", in: apps) == "com.google.Chrome")
        return reporter.failureCount
    }

    static func run() -> Int {
        var failures = 0
        print("Launch mode precedence")
        failures += runLaunchModeCases()
        print("")
        print("CoreAudio active-only reads and fallback cache")
        failures += runAudioReadOptimizationCases()
        print("")
        print("Serialized polling, pause/resume, and shutdown")
        failures += runSerializedPollingCases()
        print("")
        print("Deterministic debounce and session lifecycle")
        failures += runSessionLifecycleCases()
        failures += runPauseCases()
        print("")
        print("Prompts held while a checklist is open")
        failures += runHeldPromptCases()
        print("")
        print("Bundle identity (helper process → owning app)")
        failures += runIdentityCases()
        print("")
        print("Scan boundary matrix (debounce, grace, stale polls, tabs, identity)")
        failures += runBoundaryMatrixCases()
        print("")
        print("Exercise catalog + default routines")
        failures += runCatalogCases()
        failures += runRoutineBoundaryCases()
        print("")
        print("Cross-browser meeting precedence")
        failures += runCrossBrowserPrecedenceCases()
        print("")
        print("Video vs music classification")
        failures += runClassificationCases()
        return failures
    }
}
