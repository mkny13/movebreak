import Darwin
import AppKit
import Foundation

enum PersistenceSelfTests {
    private final class ScriptedTransport: GroundworkTransport {
        struct Response {
            let status: Int?
            let data: Data?
            let headers: [String: String]
            let error: Error?
        }

        private let lock = NSLock()
        private var responses: [Response]
        private(set) var requests: [URLRequest] = []

        init(_ responses: [Response]) { self.responses = responses }

        @discardableResult
        func send(
            _ request: URLRequest,
            completion: @escaping (Data?, URLResponse?, Error?) -> Void
        ) -> GroundworkRequestCancellation {
            let response: Response = lock.withLock {
                requests.append(request)
                return responses.isEmpty
                    ? Response(status: nil, data: nil, headers: [:], error: URLError(.notConnectedToInternet))
                    : responses.removeFirst()
            }
            DispatchQueue.global().async {
                let http = response.status.flatMap {
                    HTTPURLResponse(url: request.url!, statusCode: $0, httpVersion: nil, headerFields: response.headers)
                }
                completion(response.data, http, response.error)
            }
            return NoopCancellation()
        }

        var requestCount: Int { lock.withLock { requests.count } }
    }

    private struct NoopCancellation: GroundworkRequestCancellation { func cancel() {} }

    private static let originA = GroundworkOrigin(url: URL(string: "https://groundwork-a.example")!)!
    private static let originB = GroundworkOrigin(url: URL(string: "https://groundwork-b.example")!)!

    private static func completion(
        id: UUID = UUID(),
        finishedAt: Date = Date(timeIntervalSince1970: 1_800_000_100)
    ) -> RoutineCompletion {
        let routine = Routine(
            key: "local-test",
            title: "Local Test",
            subtitle: "Persistence fixture",
            estimatedMinutes: 2,
            exercises: [ExerciseCatalog.all[0]]
        )
        return RoutineSessionTracker(
            routine: routine,
            clientSessionID: id,
            startedAt: finishedAt.addingTimeInterval(-120)
        ).finish(
            checkedIDs: [routine.exercises[0].id],
            actualDoses: [:],
            warningReasons: [:],
            finishedAt: finishedAt
        )!
    }

    private static func receipt(
        for request: GroundworkCompletionRequest,
        duplicate: Bool = false
    ) -> Data {
        try! GroundworkCoding.encoder().encode(GroundworkCompletionReceipt(
            schemaVersion: GroundworkSchema.version,
            clientSessionID: request.clientSessionID,
            acceptedAt: request.finishedAt.addingTimeInterval(1),
            duplicate: duplicate
        ))
    }

    private static func clientFactory(
        transport: ScriptedTransport,
        observedOrigins: LockedBox<[GroundworkOrigin]>? = nil
    ) -> GroundworkOutbox.ClientFactory {
        { origin in
            observedOrigins?.withValue { $0.append(origin) }
            return try GroundworkClient(baseURL: origin.url!, bearer: "example-bearer", transport: transport)
        }
    }

    private static func eventually(
        timeout: TimeInterval = 3,
        condition: () -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return condition()
    }

    private static func load(_ outbox: GroundworkOutbox) -> GroundworkOutboxDocument? {
        try? outbox.readDocument()
    }

    private static func runSessionRecordCases() -> Int {
        let reporter = SelfTestReporter()
        let legacyID = UUID(uuidString: "12345678-1234-1234-1234-1234567890AB")!
        let legacyJSON = """
        {"id":"\(legacyID.uuidString)","date":748051200,"routineKey":"desk-pt",\
        "routineTitle":"Desk PT","exercisesCompleted":["Chin Tucks"],\
        "completedCount":1,"totalCount":2,"estimatedMinutes":3}
        """
        do {
            let legacy = try JSONDecoder().decode(SessionRecord.self, from: Data(legacyJSON.utf8))
            reporter.check("Legacy JSONL remains readable", legacy.id == legacyID
                && legacy.groundworkCompletion == nil && legacy.groundworkDestination == nil)
            let structured = SessionRecord(completion: completion(id: legacyID), destination: originA)
            reporter.check("Structured history uses the stable HUD UUID", structured.id == legacyID)
            reporter.check("Structured history retains the completion snapshot and origin",
                structured.groundworkCompletion?.clientSessionID == legacyID
                    && structured.groundworkDestination == originA)
            let roundTrip = try JSONDecoder().decode(
                SessionRecord.self,
                from: JSONEncoder().encode(structured)
            )
            reporter.check("Structured history round-trips", roundTrip.id == structured.id
                && roundTrip.groundworkCompletion == structured.groundworkCompletion)
        } catch {
            reporter.check("Session record compatibility cases complete", false, detail: "\(error)")
        }
        return reporter.failureCount
    }

    private static func runDurabilityAndRecoveryCases() -> Int {
        let reporter = SelfTestReporter()
        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-outbox-recovery")
        let value = completion()
        let record = SessionRecord(completion: value, destination: originA)
        let transport = ScriptedTransport([
            .init(status: 200, data: receipt(for: value.request), headers: ["Content-Type": "application/json"], error: nil),
        ])
        let outbox = GroundworkOutbox(
            supportDir: fixture.url,
            currentOrigin: { originA },
            clientFactory: clientFactory(transport: transport)
        )
        let logger = SessionLogger(
            supportDir: fixture.url,
            outbox: outbox,
            currentOrigin: { originA }
        )

        do {
            // Simulate a crash after the first persistence boundary.
            try logger.append(record)
            reporter.check("History is durable before outbox recovery",
                try logger.readHistory().map(\.id) == [record.id])
            logger.recoverAndRetry()
            reporter.check("Relaunch recovery delivers history-only completion", eventually {
                load(outbox)?.delivered.map(\.clientSessionID) == [record.id]
            })
            reporter.check("Recovery sends exactly once", transport.requestCount == 1)

            // A second recovery consults the receipt ledger and must not recreate the item.
            logger.recoverAndRetry()
            Thread.sleep(forTimeInterval: 0.05)
            reporter.check("Receipt ledger prevents re-enqueue after relaunch", transport.requestCount == 1
                && load(outbox)?.items.isEmpty == true)
            reporter.check("Outbox is owner-readable only",
                SelfTestSupport.posixMode(at: outbox.fileURL.path) == 0o600)
            _ = chmod(outbox.fileURL.path, 0o644)
            _ = chmod(fixture.url.path, 0o755)
            _ = try outbox.readDocument()
            reporter.check("Existing outbox and receipt ledger tighten before read",
                SelfTestSupport.posixMode(at: outbox.fileURL.path) == 0o600
                && SelfTestSupport.posixMode(at: fixture.url.path) == 0o700)
        } catch {
            reporter.check("Durability and recovery cases complete", false, detail: "\(error)")
        }

        do { try fixture.cleanup() }
        catch { reporter.check("Recovery fixture cleanup", false, detail: "\(error)") }
        return reporter.failureCount
    }

    private static func runRetryAndReceiptCases() -> Int {
        let reporter = SelfTestReporter()
        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-outbox-retry")
        let value = completion()
        let record = SessionRecord(completion: value, destination: originA)
        let transport = ScriptedTransport([
            // Models a response lost after the server committed.
            .init(status: nil, data: nil, headers: [:], error: URLError(.networkConnectionLost)),
            .init(status: 200, data: receipt(for: value.request, duplicate: true), headers: ["Content-Type": "application/json"], error: nil),
        ])
        let outbox = GroundworkOutbox(
            supportDir: fixture.url,
            jitter: { 1 },
            currentOrigin: { originA },
            clientFactory: clientFactory(transport: transport)
        )
        let callback = DispatchSemaphore(value: 0)
        outbox.enqueue(record) { _ in callback.signal() }
        reporter.check("Completion waits for durable outbox write", callback.wait(timeout: .now() + 2) == .success
            && FileManager.default.fileExists(atPath: outbox.fileURL.path))
        reporter.check("Network loss remains queued with bounded retry state", eventually {
            load(outbox)?.items.first?.state == .retryScheduled
                && load(outbox)?.items.first?.attemptCount == 1
        })
        outbox.retryFailed()
        reporter.check("Duplicate receipt after lost response is accepted", eventually {
            load(outbox)?.items.isEmpty == true && load(outbox)?.delivered.count == 1
        })
        reporter.check("Lost-response recovery used the same idempotency UUID", transport.requestCount == 2)

        do { try fixture.cleanup() }
        catch { reporter.check("Retry fixture cleanup", false, detail: "\(error)") }
        return reporter.failureCount
    }

    private static func runFailureClassificationCases() -> Int {
        let reporter = SelfTestReporter()
        let cases: [(String, Int, GroundworkOutboxItemState)] = [
            ("401 pauses for reconfiguration", 401, .authenticationPaused),
            ("400 remains visible", 400, .permanentFailure),
            ("409 conflict remains visible", 409, .permanentFailure),
            ("429 schedules retry", 429, .retryScheduled),
            ("5xx schedules retry", 503, .retryScheduled),
        ]
        for (name, status, expected) in cases {
            let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-outbox-http")
            let value = completion()
            let transport = ScriptedTransport([
                .init(status: status, data: Data(), headers: status == 429 ? ["Retry-After": "60"] : [:], error: nil),
            ])
            let outbox = GroundworkOutbox(
                supportDir: fixture.url,
                currentOrigin: { originA },
                clientFactory: clientFactory(transport: transport)
            )
            outbox.enqueue(SessionRecord(completion: value, destination: originA)) { _ in }
            reporter.check(name, eventually { load(outbox)?.items.first?.state == expected })
            let expectedStatus = expected == .retryScheduled
                ? GroundworkOutboxStatus(pending: 1, failed: 0) : GroundworkOutboxStatus(pending: 0, failed: 1)
            reporter.check("\(name): counted once", eventually { outbox.status == expectedStatus })
            if status == 429 {
                reporter.check("Retry-After is respected", (load(outbox)?.items.first?.nextAttemptAt?
                    .timeIntervalSinceNow ?? 0) > 50)
            }
            try? fixture.cleanup()
        }
        return reporter.failureCount
    }

    private final class MenuTarget: NSObject {
        @objc func act(_ sender: NSMenuItem) {}
    }

    private static func runSyncMenuCases() -> Int {
        let reporter = SelfTestReporter()
        let target = MenuTarget()
        let items = GroundworkSyncMenuItems(target: target, retryAction: #selector(MenuTarget.act(_:)))
        let menu = NSMenu()
        let other = NSMenuItem(title: "Other", action: #selector(MenuTarget.act(_:)), keyEquivalent: "")
        other.target = target
        menu.addItem(other)
        items.add(to: menu)
        let cases: [(GroundworkOutboxStatus, String, Bool)] = [
            (.init(), "Groundwork Sync: Up to Date", false),
            (.init(pending: 2, failed: 0), "Groundwork Sync: 2 Pending", true),
            (.init(pending: 0, failed: 1), "Groundwork Sync: 1 Needs Attention", true),
            (.init(pending: 2, failed: 1), "Groundwork Sync: 2 Pending, 1 Needs Attention", true),
            (.init(), "Groundwork Sync: Up to Date", false),
        ]
        for (status, title, canRetry) in cases {
            items.update(status)
            menu.update() // AppKit's own enabling pass, as when the menu opens.
            reporter.check("sync menu title: \(title)", expected: title, actual: items.status.title)
            reporter.check("sync menu \(title): Retry \(canRetry ? "available" : "greyed out")",
                           items.retry.isEnabled == canRetry)
        }
        reporter.check("sync menu leaves other items available", other.isEnabled && !items.status.isEnabled)
        return reporter.failureCount
    }

    private static func runDestinationAndLegacyIsolationCases() -> Int {
        let reporter = SelfTestReporter()
        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-outbox-origin")
        try? fixture.create(permissions: 0o700)
        let valueA = completion()
        let valueUnbound = completion()
        let observed = LockedBox<[GroundworkOrigin]>([])
        let transport = ScriptedTransport([
            .init(status: 200, data: receipt(for: valueA.request), headers: ["Content-Type": "application/json"], error: nil),
            .init(status: 200, data: receipt(for: valueUnbound.request), headers: ["Content-Type": "application/json"], error: nil),
        ])
        let outbox = GroundworkOutbox(
            supportDir: fixture.url,
            currentOrigin: { originB },
            clientFactory: clientFactory(transport: transport, observedOrigins: observed)
        )
        let legacyPending = fixture.url.appendingPathComponent("pending-sync.json")
        let legacyBytes = Data("LEGACY_NOTION_QUEUE_MUST_STAY_UNTOUCHED".utf8)
        _ = FileManager.default.createFile(atPath: legacyPending.path, contents: legacyBytes)

        outbox.enqueue(SessionRecord(completion: valueUnbound, destination: nil)) { _ in }
        Thread.sleep(forTimeInterval: 0.05)
        reporter.check("Unconfigured completion stays visible without network", transport.requestCount == 0
            && outbox.status == GroundworkOutboxStatus(pending: 0, failed: 1))
        outbox.enqueue(SessionRecord(completion: valueA, destination: originA)) { _ in }
        reporter.check("Unconfigured work does not block a later bound destination", eventually {
            observed.value.first == originA && load(outbox)?.delivered.count == 1
        })
        reporter.check("Destination change does not reassign queued health data",
            observed.value.first == originA)
        outbox.retryFailed()
        reporter.check("Explicit retry binds an unconfigured record to current origin", eventually {
            observed.value.last == originB && load(outbox)?.delivered.count == 2
        })
        reporter.check("Legacy Notion queue remains byte-for-byte untouched",
            (try? Data(contentsOf: legacyPending)) == legacyBytes)

        do { try fixture.cleanup() }
        catch { reporter.check("Origin fixture cleanup", false, detail: "\(error)") }
        return reporter.failureCount
    }

    private static func runConcurrentAndCorruptionCases() -> Int {
        let reporter = SelfTestReporter()
        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-outbox-concurrent")
        let value = completion()
        let transport = ScriptedTransport([
            .init(status: 200, data: receipt(for: value.request), headers: ["Content-Type": "application/json"], error: nil),
        ])
        let outbox = GroundworkOutbox(
            supportDir: fixture.url,
            currentOrigin: { originA },
            clientFactory: clientFactory(transport: transport)
        )
        let record = SessionRecord(completion: value, destination: originA)
        let group = DispatchGroup()
        for _ in 0..<8 {
            group.enter()
            DispatchQueue.global().async { outbox.enqueue(record) { _ in group.leave() } }
        }
        reporter.check("Concurrent completion calls finish", group.wait(timeout: .now() + 3) == .success)
        reporter.check("Concurrent completion is delivered once", eventually {
            transport.requestCount == 1 && load(outbox)?.delivered.count == 1
        })
        try? fixture.cleanup()

        let corruptFixture = SelfTestTemporaryDirectory(prefix: "movebreak-outbox-corrupt")
        try? corruptFixture.create(permissions: 0o700)
        let corruptOutbox = GroundworkOutbox(supportDir: corruptFixture.url, currentOrigin: { originA })
        let corruptBytes = Data("{PRIVATE_CORRUPT_HEALTH_BYTES".utf8)
        _ = FileManager.default.createFile(atPath: corruptOutbox.fileURL.path, contents: corruptBytes)
        let callback = LockedBox<Result<Void, Error>?>(nil)
        corruptOutbox.enqueue(record) { callback.value = $0 }
        reporter.check("Malformed outbox blocks mutation and reports failure", eventually {
            if case .failure? = callback.value { return true }
            return false
        })
        reporter.check("Malformed outbox is preserved byte-for-byte",
            (try? Data(contentsOf: corruptOutbox.fileURL)) == corruptBytes)
        var notified = false
        let observer = NotificationCenter.default.addObserver(
            forName: .groundworkOutboxChanged, object: corruptOutbox, queue: nil
        ) { _ in notified = true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05)) // Discard earlier notifications.
        notified = false
        do {
            let captured = try SelfTestSupport.captureOutput {
                corruptOutbox.drain()
                let deadline = Date().addingTimeInterval(3)
                while !notified && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            }
            reporter.check("Failed drain emits an outbox diagnostic",
                captured.stderr.contains("Groundwork outbox drain failed; data preserved."))
        } catch {
            reporter.check("Failed drain diagnostic is captured", false, detail: "\(error)")
        }
        reporter.check("Failed drain refreshes the sync status", notified && corruptOutbox.status.failed == 1)
        NotificationCenter.default.removeObserver(observer)
        try? corruptFixture.cleanup()
        return reporter.failureCount
    }

    private static func runDiskFailureCases() -> Int {
        let reporter = SelfTestReporter()
        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-outbox-disk")
        do { try fixture.create(permissions: 0o700) }
        catch { reporter.check("Disk failure fixture created", false, detail: "\(error)") }
        let logger = SessionLogger(supportDir: fixture.url, currentOrigin: { originA })
        reporter.check("Disk fixture rejects history writes", symlink("missing-history", logger.logFile.path) == 0)
        let result = LockedBox<Result<SessionRecord, Error>?>(nil)
        var diagnostic = ""
        do {
            let captured = try SelfTestSupport.captureOutput {
                logger.logCompletion(completion: completion()) { result.value = $0 }
                _ = eventually {
                    if case .failure? = result.value { return true }
                    return false
                }
            }
            diagnostic = captured.stderr
        } catch {
            reporter.check("Disk failure diagnostic is captured", false, detail: "\(error)")
        }
        reporter.check("Disk failure is surfaced instead of acknowledging Done", eventually {
            if case .failure? = result.value { return true }
            return false
        })
        reporter.check(
            "Disk failure emits an observable persistence diagnostic",
            diagnostic.contains("SessionLogger persistence failure: Failed to read session data")
        )
        reporter.check("Disk failure performs no network work",
            !FileManager.default.fileExists(atPath: logger.logFile.path))
        _ = chmod(fixture.url.path, 0o700)
        try? fixture.cleanup()
        return reporter.failureCount
    }

    private static func runPermissionCases() -> Int {
        let reporter = SelfTestReporter()
        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-permissions")
        let logger = SessionLogger(supportDir: fixture.url)
        do {
            try logger.append(SessionRecord(routine: completion().routine, checkedIDs: []))
            reporter.check("Application support directory is 0700",
                SelfTestSupport.posixMode(at: fixture.url.path) == 0o700)
            reporter.check("Local history is 0600",
                SelfTestSupport.posixMode(at: logger.logFile.path) == 0o600)
        } catch {
            reporter.check("Permission cases complete", false, detail: "\(error)")
        }
        try? fixture.cleanup()
        return reporter.failureCount
    }

    private static func runFileBoundaryCases() -> Int {
        let reporter = SelfTestReporter()
        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-file-boundaries")
        func rejects(_ body: () throws -> Void) -> Bool {
            do { try body(); return false } catch { return true }
        }
        do {
            try fixture.create(permissions: 0o755)
            let store = try PrivateFileStore(directoryURL: fixture.url)
            let original = Data("original".utf8)
            try store.replace(original, at: "target")
            let target = fixture.url.appendingPathComponent("target")
            _ = chmod(target.path, 0o644)
            reporter.check("Existing data tightens before read", try store.read("target") == original
                && SelfTestSupport.posixMode(at: target.path) == 0o600
                && SelfTestSupport.posixMode(at: fixture.url.path) == 0o700)
            reporter.check("Failed partial staging write preserves original", try rejects {
                try store.replace(Data("replacement".utf8), at: "target", write: { handle, _ in
                    try handle.write(contentsOf: Data("partial".utf8))
                    throw CocoaError(.fileWriteOutOfSpace)
                })
            } && (try store.read("target")) == original)
            reporter.check("Failed rename preserves original", try rejects {
                try store.replace(Data(), at: "target", renameFile: { _, _, _, _ in errno = EIO; return -1 })
            } && (try store.read("target")) == original)
            var sameDirectory = false
            try store.replace(Data("new".utf8), at: "target", renameFile: { source, name, destination, target in
                sameDirectory = source == destination && !name.contains("/")
                return renameat(source, name, destination, target)
            })
            reporter.check("Atomic replacement stays in protected directory", try sameDirectory
                && (try store.read("target")) == Data("new".utf8))
            reporter.check("Failed and successful replacements clean staging files",
                try FileManager.default.contentsOfDirectory(atPath: fixture.url.path) == ["target"])
            reporter.check("Permission failure fixture is immutable", chflags(target.path, UInt32(UF_IMMUTABLE)) == 0)
            let permissionFailure = rejects { _ = try store.read("target") }
                && rejects { try store.append(Data("bad".utf8), to: "target") }
                && rejects { try store.replace(Data("bad".utf8), at: "target") }
            let unlocked = chflags(target.path, 0) == 0
            reporter.check("Failed permission tightening rejects access and preserves original",
                try permissionFailure && unlocked && Data(contentsOf: target) == Data("new".utf8))

            let outside = fixture.url.appendingPathComponent("sentinel")
            try original.write(to: outside)
            _ = chmod(outside.path, 0o644)
            for kind in ["symlink", "dangling", "directory", "fifo", "hardlink"] {
                let path = fixture.url.appendingPathComponent(kind).path
                switch kind {
                case "symlink": _ = symlink(outside.path, path)
                case "dangling": _ = symlink("absent", path)
                case "directory": try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
                case "fifo": _ = mkfifo(path, 0o600)
                default: _ = link(outside.path, path)
                }
                reporter.check("Reject \(kind) on read, append and replace",
                    rejects { _ = try store.read(kind) }
                    && rejects { try store.append(Data(), to: kind) }
                    && rejects { try store.replace(Data(), at: kind) })
            }
            reporter.check("Rejected indirection leaves destination bytes and mode unchanged",
                try Data(contentsOf: outside) == original && SelfTestSupport.posixMode(at: outside.path) == 0o644)
            let alias = fixture.url.appendingPathComponent("alias")
            _ = symlink(fixture.url.path, alias.path)
            reporter.check("Reject directory indirection including ancestor components", rejects {
                _ = try PrivateFileStore(directoryURL: alias.appendingPathComponent("child"))
            })

            let logger = SessionLogger(supportDir: fixture.url)
            let outbox = GroundworkOutbox(supportDir: fixture.url, currentOrigin: { nil })
            _ = symlink(outside.path, logger.logFile.path)
            _ = symlink(outside.path, outbox.fileURL.path)
            reporter.check("History and outbox reads reject symlink artifacts",
                rejects { _ = try logger.readHistory() } && rejects { _ = try outbox.readDocument() })
            reporter.check("History append rejects symlink artifact", rejects {
                try logger.append(SessionRecord(completion: completion(), destination: nil))
            })
            let result = LockedBox<Result<Void, Error>?>(nil)
            outbox.enqueue(SessionRecord(completion: completion(), destination: nil)) { result.value = $0 }
            reporter.check("Outbox enqueue fails closed on suspicious artifact", eventually {
                if case .failure? = result.value { return true }; return false
            })
            try fixture.cleanup()
        } catch {
            reporter.check("File boundary fixtures complete", false, detail: "\(error)")
            try? fixture.cleanup()
        }
        return reporter.failureCount
    }

    private static func runDescriptorLifetimeCases() -> Int {
        let reporter = SelfTestReporter()
        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-private-descriptors")
        let original = Data("original".utf8)
        enum InjectedFailure: Error { case partialWrite }
        func rejects(_ action: () throws -> Void) -> Bool {
            do { try action(); return false } catch { return true }
        }
        do {
            try fixture.create(permissions: 0o700)
            let target = fixture.url.appendingPathComponent("target")
            try original.write(to: target)
            let sentinel = fixture.url.appendingPathComponent("sentinel")
            try original.write(to: sentinel)
            guard symlink(sentinel.path, fixture.url.appendingPathComponent("symlink").path) == 0 else {
                throw POSIXError(.EIO)
            }
            try FileManager.default.createDirectory(
                at: fixture.url.appendingPathComponent("directory"), withIntermediateDirectories: false)

            // Retaining the injected handle distinguishes lexical close from closeOnDealloc.
            for failing in [false, true] {
                let store = try PrivateFileStore(directoryURL: fixture.url)
                var retained: FileHandle?
                do {
                    try store.replace(original, at: "target", write: { handle, data in
                        retained = handle
                        try handle.write(contentsOf: data)
                        if failing { throw InjectedFailure.partialWrite }
                    })
                    reporter.check("Successful retained-handle replacement completes", !failing)
                } catch {
                    reporter.check("Lexical cleanup preserves injected error",
                        failing && error is InjectedFailure)
                }
                reporter.check("Staging handle closes on \(failing ? "throwing" : "successful") exit while retained",
                    rejects { try retained!.write(contentsOf: Data("unexpected".utf8)) })
                try? retained?.close()
                reporter.check("Directory stays usable after operation cleanup",
                    try store.read("target") == original)
            }

            let scenarios = ["success", "missing", "symlink", "directory", "partial write", "rename", "initializer"]
            for scenario in scenarios {
                func exercise() throws {
                    if scenario == "initializer" {
                        reporter.check("Initializer rejects a regular-file ancestor", rejects {
                            _ = try PrivateFileStore(directoryURL: target.appendingPathComponent("child"))
                        })
                        return
                    }
                    let store = try PrivateFileStore(directoryURL: fixture.url)
                    switch scenario {
                    case "success":
                        try store.replace(original, at: "target")
                        try store.append(Data("+".utf8), to: "target")
                        reporter.check("Repeated read/append/replace bytes",
                            try store.read("target") == original + Data("+".utf8))
                        try store.replace(original, at: "target")
                    case "missing":
                        reporter.check("Missing read returns nil", try store.read("absent") == nil)
                    case "symlink", "directory":
                        reporter.check("Repeated unsafe target rejected on every operation",
                            rejects { _ = try store.read(scenario) }
                            && rejects { try store.append(Data("bad".utf8), to: scenario) }
                            && rejects { try store.replace(Data("bad".utf8), at: scenario) })
                        reporter.check("Rejected target preserves sentinel", try Data(contentsOf: sentinel) == original)
                    case "partial write":
                        do {
                            try store.replace(Data("replacement".utf8), at: "target", write: { handle, _ in
                                try handle.write(contentsOf: Data("partial".utf8))
                                throw InjectedFailure.partialWrite
                            })
                            reporter.check("Partial write must throw", false)
                        } catch {
                            reporter.check("Partial write preserves original error", error is InjectedFailure)
                        }
                    default:
                        do {
                            try store.replace(Data(), at: "target", renameFile: { _, _, _, _ in
                                errno = EIO
                                return -1
                            })
                            reporter.check("Rename failure must throw", false)
                        } catch {
                            reporter.check("Rename preserves EIO", (error as? POSIXError)?.code == .EIO)
                        }
                    }
                    reporter.check("Original bytes survive failure paths", try store.read("target") == original)
                    reporter.check("No staging files remain",
                        try !FileManager.default.contentsOfDirectory(atPath: fixture.url.path)
                            .contains { $0.hasPrefix(".movebreak-") })
                }
                try autoreleasepool { try exercise() }
                let before = SelfTestSupport.openFileDescriptorCount()
                for _ in 0..<20 { try autoreleasepool { try exercise() } }
                let after = SelfTestSupport.openFileDescriptorCount()
                reporter.check("\(scenario): 20 iterations restore warmed descriptor baseline",
                    before == after, detail: "before=\(before), after=\(after)")
            }
            try fixture.cleanup()
        } catch {
            reporter.check("Descriptor lifetime fixtures complete", false, detail: "\(error)")
            try? fixture.cleanup()
        }
        return reporter.failureCount
    }


    /// Explicit callback control keeps race fixtures independent of network and wall-clock delays.
    private final class HeldTransport: GroundworkTransport {
        var callbacks: [(Data?, URLResponse?, Error?) -> Void] = []
        var requests: [URLRequest] = []
        func send(_ request: URLRequest,
                  completion: @escaping (Data?, URLResponse?, Error?) -> Void) -> GroundworkRequestCancellation {
            requests.append(request)
            callbacks.append(completion)
            return NoopCancellation()
        }
        func respond(_ index: Int, status: Int, data: Data = Data(), headers: [String: String] = [:]) {
            callbacks[index](data, HTTPURLResponse(url: requests[index].url!, statusCode: status,
                httpVersion: nil, headerFields: headers), nil)
        }
    }

    private static func runInputMatrixCases() -> Int {
        let reporter = SelfTestReporter()
        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-input-matrix")
        defer { try? fixture.cleanup() }
        do {
            let logger = SessionLogger(supportDir: fixture.url, currentOrigin: { nil })
            let store = try PrivateFileStore(directoryURL: fixture.url)
            reporter.check("Missing history is empty", try logger.readHistory().isEmpty)
            for bytes in [Data(), Data("\n\n".utf8)] {
                try store.replace(bytes, at: logger.logFile.lastPathComponent)
                reporter.check("Empty JSONL lines are ignored", try logger.readHistory().isEmpty)
            }
            let legacy = SessionRecord(routine: completion().routine, checkedIDs: [])
            let encoded = try JSONEncoder().encode(legacy)
            try store.replace(encoded, at: logger.logFile.lastPathComponent)
            reporter.check("Legacy JSONL without final newline is readable",
                try logger.readHistory().map(\.id) == [legacy.id])
            let malformed = encoded + Data("\n{broken\n".utf8)
            try store.replace(malformed, at: logger.logFile.lastPathComponent)
            do {
                _ = try logger.readHistory()
                reporter.check("Malformed JSONL refuses partial recovery", false)
            } catch {
                reporter.check("Malformed JSONL reports decoding failure",
                    { if case SessionLoggerError.decodingFailed = error { return true }; return false }())
            }
            reporter.check("Malformed history remains intact", try store.read("sessions.jsonl") == malformed)
            let queue = DispatchQueue(label: "test.input.outbox")
            let outbox = GroundworkOutbox(supportDir: fixture.url, queue: queue,
                currentOrigin: { nil }, clientFactory: { _ in nil })
            reporter.check("Missing outbox is empty", try outbox.readDocument().items.isEmpty)
            for bytes in [Data(), Data("{}".utf8), Data("[]".utf8),
                          Data(#"{"schemaVersion":0,"items":[],"delivered":[]}"#.utf8)] {
                try store.replace(bytes, at: outbox.fileURL.lastPathComponent)
                let result = LockedBox<Result<Void, Error>?>(nil)
                outbox.recover(records: [SessionRecord(completion: completion(), destination: nil)]) {
                    result.value = $0
                }
                queue.sync {}
                reporter.check("Empty, malformed or old-schema outbox rejects recovery",
                    { if case .failure? = result.value { return true }; return false }())
                reporter.check("Rejected outbox bytes are preserved", try store.read(outbox.fileURL.lastPathComponent) == bytes)
            }
        } catch { reporter.check("Input matrix completes", false, detail: "\(error)") }
        return reporter.failureCount
    }

    private static func runDamagedHistoryCases() -> Int {
        let reporter = SelfTestReporter()
        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-damaged-history")
        defer { try? fixture.cleanup() }
        func save(_ record: SessionRecord, with logger: SessionLogger) -> Bool {
            let result = LockedBox<Result<SessionRecord, Error>?>(nil)
            logger.logCompletion(record: record) { result.value = $0 }
            return eventually { result.value != nil } && { if case .success? = result.value { return true }; return false }()
        }
        func newLogger() -> SessionLogger { SessionLogger(supportDir: fixture.url, currentOrigin: { nil }) }
        do {
            try fixture.create(permissions: 0o700)
            let store = try PrivateFileStore(directoryURL: fixture.url)
            let name = newLogger().logFile.lastPathComponent
            let first = SessionRecord(completion: completion(), destination: nil)
            reporter.check("Undamaged save succeeds", save(first, with: newLogger()))
            let committed = try store.read(name) ?? Data()

            do {
                try store.append(Data("{\"id\":\"lost\"}\n".utf8), to: name, onNewLine: true) { handle, data in
                    try handle.write(contentsOf: data.prefix(5))
                    throw POSIXError(.ENOSPC)
                }
                reporter.check("Partial append is surfaced", false)
            } catch {
                reporter.check("Partial append is surfaced", (error as? POSIXError)?.code == .ENOSPC)
            }
            reporter.check("Partial append restores the previous bytes", try store.read(name) == committed)

            let damaged = committed + Data("{\"id\":\"tor".utf8)
            try store.replace(damaged, at: name)
            let second = SessionRecord(completion: completion(), destination: nil)
            let third = SessionRecord(completion: completion(), destination: nil)
            let relaunched = newLogger()
            reporter.check("Save succeeds after relaunch with a damaged line", save(second, with: relaunched))
            reporter.check("Next save succeeds too", save(third, with: relaunched))
            reporter.check("Known UUID is still not written twice", save(first, with: newLogger()))
            let stored = try store.read(name) ?? Data()
            reporter.check("Damaged bytes are preserved in place", stored.starts(with: damaged + Data("\n".utf8)))
            let ids = stored.split(separator: UInt8(ascii: "\n")).compactMap {
                try? JSONDecoder().decode(SessionRecord.self, from: Data($0)).id
            }
            reporter.check("Every saved record stays readable exactly once", ids == [first.id, second.id, third.id])
        } catch { reporter.check("Damaged history cases complete", false, detail: "\(error)") }
        return reporter.failureCount
    }

    private static func runControlledDeliveryCases() -> Int {
        let reporter = SelfTestReporter()
        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-controlled-delivery")
        defer { try? fixture.cleanup() }
        let queue = DispatchQueue(label: "test.controlled.outbox")
        let transport = HeldTransport()
        let outbox = GroundworkOutbox(supportDir: fixture.url, queue: queue,
            currentOrigin: { originA }, clientFactory: { origin in
                try GroundworkClient(baseURL: origin.url!, bearer: "fixture", transport: transport)
            })
        let value = completion()
        let record = SessionRecord(completion: value, destination: originA)
        outbox.enqueue(record) { _ in }
        queue.sync {}
        let group = DispatchGroup()
        for _ in 0..<12 {
            group.enter()
            DispatchQueue.global().async {
                outbox.retryFailed()
                outbox.drain()
                outbox.recover(records: [record, record])
                outbox.enqueue(record) { _ in }
                group.leave()
            }
        }
        reporter.check("Simultaneous producers finish scheduling", group.wait(timeout: .now() + 3) == .success)
        queue.sync {}
        reporter.check("Retry, drain, enqueue and recovery share one in-flight UUID",
            transport.requests.count == 1 && load(outbox)?.items.count == 1)
        if transport.requests.count == 1 {
            transport.respond(0, status: 200, data: receipt(for: value.request),
                headers: ["Content-Type": "application/json"])
            queue.sync {}
            transport.respond(0, status: 503)
            queue.sync {}
            outbox.recover(records: [record, record])
            outbox.enqueue(record) { _ in }
            queue.sync {}
            reporter.check("Late failure cannot resurrect a delivered UUID",
                load(outbox)?.items.isEmpty == true && load(outbox)?.delivered.count == 1
                    && transport.requests.count == 1)
        }

        // Late callback for delivered A must not clear the single-flight guard of in-flight B.
        let fixtureB = SelfTestTemporaryDirectory(prefix: "movebreak-late-callback")
        defer { try? fixtureB.cleanup() }
        let queueB = DispatchQueue(label: "test.late-callback.outbox")
        let heldB = HeldTransport()
        let outboxB = GroundworkOutbox(supportDir: fixtureB.url, queue: queueB,
            currentOrigin: { originA }, clientFactory: { origin in
                try GroundworkClient(baseURL: origin.url!, bearer: "fixture", transport: heldB)
            })
        let first = completion()
        let second = completion()
        outboxB.enqueue(SessionRecord(completion: first, destination: originA)) { _ in }
        queueB.sync {}
        reporter.check("Late callback: A is sent once", heldB.requests.count == 1)
        if heldB.requests.count == 1 {
            heldB.respond(0, status: 200, data: receipt(for: first.request),
                headers: ["Content-Type": "application/json"])
            queueB.sync {}
            outboxB.enqueue(SessionRecord(completion: second, destination: originA)) { _ in }
            queueB.sync {}
            reporter.check("Late callback: B is in flight", heldB.requests.count == 2)
            heldB.respond(0, status: 503)
            queueB.sync {}
            outboxB.drain()
            queueB.sync {}
            reporter.check("Stale callback does not allow a duplicate request for in-flight B",
                heldB.requests.count == 2)
            if heldB.requests.count == 2 {
                heldB.respond(1, status: 200, data: receipt(for: second.request),
                    headers: ["Content-Type": "application/json"])
                queueB.sync {}
                reporter.check("B delivers once after stale callback",
                    load(outboxB)?.items.isEmpty == true && load(outboxB)?.delivered.count == 2
                        && heldB.requests.count == 2)
            }
        }
        return reporter.failureCount
    }

    private static func runRetryBoundaryMatrix() -> Int {
        let reporter = SelfTestReporter()
        // Attempts, jitter, Retry-After and expected delay, all measured against an injected clock.
        let cases: [(Int, Double, String?, Double)] = [
            (0, -10, nil, 2.5), (0, 10, nil, 7.5), (8, 1, nil, 300),
            (0, 1, "0", 1), (0, 1, "999999", 86_400),
        ]
        for (attempts, jitter, header, delay) in cases {
            let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-retry-boundary")
            defer { try? fixture.cleanup() }
            let queue = DispatchQueue(label: "test.retry.boundary")
            let transport = HeldTransport()
            let date = Date(timeIntervalSince1970: 1_800_000_000)
            let clock = LockedBox(date)
            let outbox = GroundworkOutbox(supportDir: fixture.url, queue: queue,
                now: { clock.value }, jitter: { jitter }, currentOrigin: { originA },
                clientFactory: { origin in
                    try GroundworkClient(baseURL: origin.url!, bearer: "fixture", transport: transport)
                })
            do {
                let document = GroundworkOutboxDocument(schemaVersion: 1, items: [GroundworkOutboxItem(
                    request: completion().request, destination: originA, state: .queued,
                    attemptCount: attempts, nextAttemptAt: nil, lastFailure: nil)], delivered: [])
                try PrivateFileStore(directoryURL: fixture.url).replace(
                    GroundworkCoding.encoder().encode(document), at: outbox.fileURL.lastPathComponent)
                outbox.drain()
                queue.sync {}
                transport.respond(0, status: 503, headers: header.map { ["Retry-After": $0] } ?? [:])
                queue.sync {}
                reporter.check("Retry delay clamps attempts=\(attempts), jitter=\(jitter), header=\(header ?? "nil")",
                    load(outbox)?.items.first?.nextAttemptAt == date.addingTimeInterval(delay)
                        && load(outbox)?.items.first?.attemptCount == attempts + 1)
                clock.value = date.addingTimeInterval(delay - 0.25)
                outbox.drain()
                queue.sync {}
                reporter.check("Retry does not send before deadline", transport.requests.count == 1)
                clock.value = date.addingTimeInterval(delay)
                outbox.drain()
                queue.sync {}
                reporter.check("Retry sends at exact deadline", transport.requests.count == 2)
                if transport.requests.count == 2 {
                    transport.respond(1, status: 401)
                    queue.sync {}
                    clock.value = date.addingTimeInterval(1_000_000)
                    outbox.drain()
                    queue.sync {}
                    reporter.check("Authentication pause survives elapsed retry deadline",
                        transport.requests.count == 2 && load(outbox)?.items.first?.state == .authenticationPaused)
                    outbox.retryFailed()
                    queue.sync {}
                    reporter.check("Explicit retry releases authentication pause", transport.requests.count == 3)
                    if transport.requests.count == 3 {
                        transport.respond(2, status: 400)
                        queue.sync {}
                        outbox.drain()
                        queue.sync {}
                        reporter.check("Permanent failure does not auto-drain", transport.requests.count == 3
                            && load(outbox)?.items.first?.state == .permanentFailure)
                    }
                }
            } catch { reporter.check("Retry boundary fixture completes", false, detail: "\(error)") }
        }
        return reporter.failureCount
    }

    private static func runAcknowledgementBoundaryCases() -> Int {
        let reporter = SelfTestReporter()
        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-ack-boundary")
        defer { try? fixture.cleanup() }
        let queue = DispatchQueue(label: "test.ack.outbox")
        let outbox = GroundworkOutbox(supportDir: fixture.url, queue: queue,
            currentOrigin: { originA }, clientFactory: { _ in nil })
        let logger = SessionLogger(supportDir: fixture.url, outbox: outbox, currentOrigin: { originA })
        do {
            let value = completion()
            let store = try PrivateFileStore(directoryURL: fixture.url)
            let corrupt = Data("{broken".utf8)
            try store.replace(corrupt, at: outbox.fileURL.lastPathComponent)
            let result = LockedBox<Result<SessionRecord, Error>?>(nil)
            let done = DispatchSemaphore(value: 0)
            var completed = false
            let captured = try SelfTestSupport.captureOutput {
                logger.logCompletion(completion: value) { result.value = $0; done.signal() }
                completed = done.wait(timeout: .now() + 3) == .success
            }
            reporter.check("Outbox failure completes callback", completed)
            reporter.check("Outbox failure emits a persistence diagnostic",
                captured.stderr.contains("SessionLogger outbox persistence failure"))
            reporter.check("History commit alone does not acknowledge completion",
                { if case .failure? = result.value { return true }; return false }())
            reporter.check("Outbox failure retains exactly one committed history UUID",
                try logger.readHistory().map(\.id) == [value.request.clientSessionID])
            reporter.check("Outbox failure preserves damaged bytes", try store.read(outbox.fileURL.lastPathComponent) == corrupt)
            try store.replace(GroundworkCoding.encoder().encode(GroundworkOutboxDocument(
                schemaVersion: 1, items: [], delivered: [])), at: outbox.fileURL.lastPathComponent)
            logger.logCompletion(completion: value) { result.value = $0; done.signal() }
            reporter.check("Retry acknowledges both durable stores", done.wait(timeout: .now() + 3) == .success
                && { if case .success? = result.value { return true }; return false }())
            queue.sync {}
            reporter.check("Retry after outbox failure deduplicates history and queue",
                try logger.readHistory().map(\.id) == [value.request.clientSessionID]
                    && load(outbox)?.items.map { $0.request.clientSessionID } == [value.request.clientSessionID])
            // A fresh logger must derive deduplication from disk, not the earlier instance's cache.
            let relaunched = SessionLogger(supportDir: fixture.url, outbox: outbox, currentOrigin: { originA })
            relaunched.logCompletion(completion: value) { _ in done.signal() }
            reporter.check("Relaunched logger finishes duplicate completion", done.wait(timeout: .now() + 3) == .success)
            queue.sync {}
            reporter.check("Relaunched logger preserves one history row", try relaunched.readHistory().count == 1)
        } catch { reporter.check("Acknowledgement fixture completes", false, detail: "\(error)") }
        return reporter.failureCount
    }

    private static func runCommitBoundaryCases() -> Int {
        let reporter = SelfTestReporter()
        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-commit-boundary")
        defer { try? fixture.cleanup() }
        do {
            let store = try PrivateFileStore(directoryURL: fixture.url)
            let original = Data("before".utf8)
            let replacement = Data("after".utf8)
            try store.append(original, to: "target")
            try store.append(Data(), to: "target")
            reporter.check("Empty append preserves committed bytes", try store.read("target") == original)
            do {
                try store.replace(replacement, at: "target", write: { handle, data in
                    try handle.write(contentsOf: data)
                    try handle.synchronize()
                    throw POSIXError(.EIO)
                })
                reporter.check("Synced staging error is surfaced", false)
            } catch {
                reporter.check("Synced staging failure leaves old target", try store.read("target") == original)
            }
            // Model a rename that committed but whose caller sees failure: callers must tolerate
            // new bytes being visible after an error, rather than assuming every error rolls back.
            do {
                try store.replace(replacement, at: "target", renameFile: { source, name, destination, target in
                    guard renameat(source, name, destination, target) == 0 else { return -1 }
                    errno = EIO
                    return -1
                })
                reporter.check("Post-rename error is surfaced", false)
            } catch {
                reporter.check("Post-rename error retains committed replacement", try store.read("target") == replacement)
            }
            reporter.check("Commit-boundary failures leave no staging artifacts",
                try FileManager.default.contentsOfDirectory(atPath: fixture.url.path) == ["target"])
        } catch { reporter.check("Commit boundary fixture completes", false, detail: "\(error)") }
        return reporter.failureCount
    }

    private static func runLocalRoutineNameCases() -> Int {
        let reporter = SelfTestReporter()
        let suite = "com.mike.movebreak.tests.routinenames.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let exID = ExerciseCatalog.all[0].id

        let saved = [
            SavedRoutine(id: "e", name: "", exerciseIDs: [exID]),
            SavedRoutine(id: "w", name: "   \n", exerciseIDs: [exID]),
        ]
        defaults.set(try! JSONEncoder().encode(saved), forKey: "savedRoutines")
        let store = RoutineStore(defaults: defaults)
        let added = store.addRoutine(named: "")
        store.setExercise(exID, included: true, in: added.id)
        let renamed = store.addRoutine(named: "Temp")
        store.setExercise(exID, included: true, in: renamed.id)
        store.rename(renamed.id, to: "   \n")

        reporter.check("All local routine names normalized", store.routines.allSatisfy { $0.name == "Untitled" })
        reporter.check("Trimmed name preserved", RoutineStore.normalizedName("  Hi \n") == "Hi")
        let resolved = store.resolvedRoutines
        reporter.check("Four routines resolve", resolved.count == 4)
        for routine in resolved {
            let completion = RoutineSessionTracker(routine: routine).finish(
                checkedIDs: [exID], actualDoses: [:], warningReasons: [:]
            )
            reporter.check("Completion for \(routine.key) validates with Untitled",
                           completion != nil && (try? completion!.request.validate()) != nil
                           && completion?.request.routineSnapshot.title == "Untitled")
        }
        return reporter.failureCount
    }

    static func run() -> Int {
        var failures = 0
        failures += runLocalRoutineNameCases()
        failures += runInputMatrixCases()
        failures += runDamagedHistoryCases()
        failures += runControlledDeliveryCases()
        failures += runRetryBoundaryMatrix()
        failures += runCommitBoundaryCases()
        failures += runAcknowledgementBoundaryCases()
        print("Session record backward compatibility & stable completion identity")
        failures += runSessionRecordCases()
        print("")
        print("Durable history/outbox boundaries & relaunch recovery")
        failures += runDurabilityAndRecoveryCases()
        print("")
        print("Idempotent retry after lost response & duplicate receipt")
        failures += runRetryAndReceiptCases()
        print("")
        print("Groundwork HTTP failure classification & Retry-After")
        failures += runFailureClassificationCases()
        failures += runSyncMenuCases()
        print("")
        print("Destination binding, explicit reassignment & legacy isolation")
        failures += runDestinationAndLegacyIsolationCases()
        print("")
        print("Concurrent enqueue & corrupt outbox preservation")
        failures += runConcurrentAndCorruptionCases()
        print("")
        print("Disk failure observability & protected file modes")
        failures += runDiskFailureCases()
        failures += runPermissionCases()
        failures += runFileBoundaryCases()
        failures += runDescriptorLifetimeCases()
        return failures
    }
}

private final class LockedBox<Value> {
    private let lock = NSLock()
    private var storage: Value
    init(_ value: Value) { storage = value }
    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
    func withValue(_ body: (inout Value) -> Void) { lock.withLock { body(&storage) } }
}
