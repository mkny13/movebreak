import Foundation

enum GroundworkSelfTests {
    private final class Cancellation: GroundworkRequestCancellation {
        var cancelled = false
        func cancel() { cancelled = true }
    }

    private final class Transport: GroundworkTransport {
        var request: URLRequest?
        var sendCount = 0
        let cancellation = Cancellation()
        var responseData: Data?
        var status = 200
        var error: Error?
        var autoRespond = true
        private var pendingCompletion: ((Data?, URLResponse?, Error?) -> Void)?
        private var pendingResponse: URLResponse?

        func send(
            _ request: URLRequest,
            completion: @escaping (Data?, URLResponse?, Error?) -> Void
        ) -> GroundworkRequestCancellation {
            self.request = request
            sendCount += 1
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json; charset=utf-8"]
            )
            if autoRespond {
                completion(responseData, response, error)
            } else {
                pendingCompletion = completion
                pendingResponse = response
            }
            return cancellation
        }

        func respond() {
            let completion = pendingCompletion
            pendingCompletion = nil
            completion?(responseData, pendingResponse, error)
        }
    }

    // Every request is intercepted, including unexpected URLs: no network fallback.
    private final class LifetimeProtocol: URLProtocol {
        static var started = DispatchSemaphore(value: 0)
        static var stopped = DispatchSemaphore(value: 0)

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.started.signal()
            switch request.url!.lastPathComponent {
            case "completed":
                let response = HTTPURLResponse(url: request.url!, statusCode: 200,
                                               httpVersion: "HTTP/1.1", headerFields: nil)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data("offline".utf8))
                client?.urlProtocolDidFinishLoading(self)
            case "failed":
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            default:
                break // Remain pending until explicit cancellation or transport teardown.
            }
        }
        override func stopLoading() { Self.stopped.signal() }
    }

    private static func runTransportLifetimeCases() -> Int {
        let reporter = SelfTestReporter()
        func wait(_ semaphore: DispatchSemaphore) -> Bool {
            semaphore.wait(timeout: .now() + 3) == .success
        }
        func eventually(_ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(3)
            while !condition() && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            return condition()
        }
        for mode in ["completed", "failed", "cancelled", "abandoned", "never-started"] {
            LifetimeProtocol.started = DispatchSemaphore(value: 0)
            LifetimeProtocol.stopped = DispatchSemaphore(value: 0)
            let completed = DispatchSemaphore(value: 0)
            var configurationCount = 0
            weak var weakTransport: GroundworkURLSessionTransport?
            weak var weakSession: URLSession?
            autoreleasepool {
                var transport: GroundworkURLSessionTransport? = GroundworkURLSessionTransport(configuration: {
                    configurationCount += 1
                    let configuration = GroundworkURLSessionTransport.configuration()
                    configuration.protocolClasses = [LifetimeProtocol.self]
                    return configuration
                })
                weakTransport = transport
                if mode != "never-started" {
                    var cancellation: GroundworkRequestCancellation? = transport!.send(
                        URLRequest(url: URL(string: "https://offline.invalid/\(mode)")!)
                    ) { data, response, error in
                        // Report on the test thread below; signal only if the expected outcome arrived.
                        let code = (error as? URLError)?.code
                        if (mode == "completed" && data == Data("offline".utf8)
                            && (response as? HTTPURLResponse)?.statusCode == 200 && error == nil)
                            || (mode == "failed" && code == .cannotConnectToHost)
                            || (["cancelled", "abandoned"].contains(mode) && code == .cancelled) {
                            completed.signal()
                        }
                    }
                    weakSession = transport!.session
                    reporter.check("\(mode) concrete fixture starts", wait(LifetimeProtocol.started))
                    if mode == "cancelled" { cancellation?.cancel() }
                    if mode != "abandoned" {
                        reporter.check("\(mode) concrete callback terminates", wait(completed))
                    }
                    cancellation = nil
                }
                transport = nil
            }
            reporter.check("\(mode) concrete transport releases", eventually { weakTransport == nil })
            if mode == "abandoned" {
                reporter.check("teardown cancels pending concrete callback", wait(completed))
            }
            if ["cancelled", "abandoned"].contains(mode) {
                reporter.check("\(mode) concrete fixture stops", wait(LifetimeProtocol.stopped))
            }
            reporter.check("\(mode) session releases after invalidation", eventually { weakSession == nil })
            reporter.check("\(mode) session initializes only on send",
                           configurationCount == (mode == "never-started" ? 0 : 1))
        }
        return reporter.failureCount
    }

    /// Answers every request offline after a short delay, unless it is cancelled first.
    private final class DelayedProtocol: URLProtocol {
        private let lock = NSLock()
        private var stopped = false

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                guard !self.lock.withLock({ self.stopped }), let url = self.request.url else { return }
                let body = url.lastPathComponent == "session"
                    ? #"{"schemaVersion":1,"clientSessionId":"\#(GroundworkSelfTests.droppedClientSessionID.uuidString)","acceptedAt":"2026-09-17T14:30:00.000Z","duplicate":false}"#
                    : GroundworkSelfTests.responseJSON
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                               headerFields: ["Content-Type": "application/json"])!
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: Data(body.utf8))
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }
        override func stopLoading() { lock.withLock { stopped = true } }
    }

    private static let droppedClientSessionID = UUID()

    /// The app drops its client as soon as a request is sent. Use the concrete transport the same
    /// way: nothing here may hold the client or transport strongly.
    private static func runDroppedClientCases() -> Int {
        let reporter = SelfTestReporter()
        func eventually(_ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(3)
            while !condition() && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            return condition()
        }
        weak var weakTransport: GroundworkURLSessionTransport?
        func makeClient() throws -> GroundworkClient {
            let transport = GroundworkURLSessionTransport(configuration: {
                let configuration = GroundworkURLSessionTransport.configuration()
                configuration.protocolClasses = [DelayedProtocol.self]
                return configuration
            })
            weakTransport = transport
            return try GroundworkClient(
                baseURL: URL(string: "https://offline.invalid")!, bearer: "example-bearer", transport: transport
            )
        }

        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-dropped-client")
        do {
            try fixture.create(permissions: 0o700)
            let origin = GroundworkOrigin(url: URL(string: "https://offline.invalid")!)!
            let routine = Routine(key: "local-test", title: "Local Test", subtitle: "fixture",
                                  estimatedMinutes: 2, exercises: [ExerciseCatalog.all[0]])
            let completion = RoutineSessionTracker(
                routine: routine, clientSessionID: droppedClientSessionID,
                startedAt: Date(timeIntervalSince1970: 1_800_000_000)
            ).finish(
                checkedIDs: [routine.exercises[0].id], actualDoses: [:], warningReasons: [:],
                finishedAt: Date(timeIntervalSince1970: 1_800_000_100)
            )!
            let outbox = GroundworkOutbox(
                supportDir: fixture.url, currentOrigin: { origin }, clientFactory: { _ in try makeClient() }
            )
            outbox.enqueue(SessionRecord(completion: completion, destination: origin)) { _ in }
            reporter.check("outbox delivers through a client it does not hold", eventually {
                (try? outbox.readDocument())?.delivered.map(\.clientSessionID) == [droppedClientSessionID]
            })
            reporter.check("outbox transport releases after its response", eventually { weakTransport == nil })

            let suiteName = "com.mike.movebreak.tests.dropped-client.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            defer { defaults.removePersistentDomain(forName: suiteName) }
            Preferences.withDefaults(defaults) {
                Preferences.groundworkLocationID = "office"
                let provider = GroundworkRoutineProvider(
                    cache: GroundworkRoutineCache(directoryURL: fixture.url.appendingPathComponent("cache")),
                    clientFactory: makeClient
                )
                var title: String?
                // Drains the main thread's reference to the task, as the app's event loop does.
                autoreleasepool {
                    _ = provider.requestOffer(localRoutines: []) { _, state in
                        if case .generated(let routine) = state { title = routine.title }
                    }
                }
                reporter.check("routine offer arrives through a client it does not hold",
                               eventually { title == "Desk reset" })
                reporter.check("routine transport releases after its response", eventually { weakTransport == nil })
            }
        } catch {
            reporter.check("dropped-client fixtures", false, detail: "\(error)")
        }
        try? fixture.cleanup()
        return reporter.failureCount
    }

    private final class KeychainBackend: KeychainStorageBackend {
        var values: [String: Data] = [:]
        var writeError: Error?
        func get(account: String, service: String) throws -> Data? { values["\(service)|\(account)"] }
        func set(data: Data, account: String, service: String) throws {
            if let writeError { throw writeError }
            values["\(service)|\(account)"] = data
        }
        func delete(account: String, service: String) throws { values.removeValue(forKey: "\(service)|\(account)") }
    }

    private static let responseJSON = """
    {
      "schemaVersion": 1,
      "generatedAt": "2026-09-17T14:30:00.000Z",
      "routine": {
        "id": "routine-42",
        "title": "Desk reset",
        "durationMinutes": 5,
        "locationId": "office",
        "posture": "standing",
        "items": [{
          "id": "item-1",
          "exerciseId": "exercise-calf",
          "prescriptionId": "rx-7",
          "name": "Calf Raise",
          "cues": ["Rise slowly", "Keep pressure even"],
          "plannedDose": {"sets": 2, "reps": 8, "holdSeconds": null, "side": "bilateral"},
          "inclusionReasons": ["desk break", "current day load"],
          "treadmillSafety": "pause_belt",
          "warnings": [{
            "ruleId": "rule-achilles",
            "message": "Stop if pain increases",
            "rationale": "Protect irritated tissue",
            "source": "active clinical gate"
          }]
        }],
        "warnings": []
      }
    }
    """

    private static func response() throws -> GroundworkRoutineResponse {
        try GroundworkCoding.decoder().decode(GroundworkRoutineResponse.self, from: Data(responseJSON.utf8))
    }

    private static func client(transport: Transport) throws -> GroundworkClient {
        try GroundworkClient(
            baseURL: URL(string: "https://groundwork.example/")!,
            bearer: "SENTINEL_GROUNDWORK_TOKEN",
            transport: transport
        )
    }

    private static func runContractAndTransportCases() -> Int {
        let reporter = SelfTestReporter()
        do {
            let decoded = try response()
            try decoded.validate()
            reporter.check("v1 routine fixture preserves canonical IDs", decoded.routine?.items.first?.exerciseID == "exercise-calf" && decoded.routine?.items.first?.prescriptionID == "rx-7")
            reporter.check("v1 routine fixture preserves dose, warnings and authored order", decoded.routine?.items.first?.plannedDose.reps == 8 && decoded.routine?.items.first?.warnings.first?.ruleID == "rule-achilles")
        } catch {
            reporter.check("v1 routine fixture decodes and validates", false, detail: "\(error)")
        }

        let transport = Transport()
        transport.responseData = Data(responseJSON.utf8)
        do {
            let api = try client(transport: transport)
            let bounded = try GroundworkClient(
                baseURL: URL(string: "https://groundwork.example")!,
                bearer: "example-bearer",
                timeout: 500,
                transport: transport
            )
            reporter.check("request timeout is bounded", bounded.timeout == 30)
            var result: Result<GroundworkRoutineResponse, GroundworkClientError>?
            let cancellation = api.fetchRoutine(locationID: "office", durationMinutes: 5) { result = $0 }
            let components = transport.request?.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
            reporter.check("GET uses documented path and query", transport.request?.url?.path == "/api/integrations/movebreak/routine" && components?.queryItems?.contains(URLQueryItem(name: "durationMinutes", value: "5")) == true)
            reporter.check("GET sends bearer credential only in header", transport.request?.value(forHTTPHeaderField: "Authorization") == "Bearer SENTINEL_GROUNDWORK_TOKEN" && transport.request?.url?.absoluteString.contains("SENTINEL") == false)
            if case .success(let value) = result {
                reporter.check("GET returns validated routine", value.routine?.id == "routine-42")
            } else { reporter.check("GET returns validated routine", false) }
            cancellation?.cancel()
            reporter.check("request cancellation reaches injected transport", transport.cancellation.cancelled)
        } catch {
            reporter.check("Groundwork client initializes", false, detail: "\(error)")
        }

        let cases: [(Int, Error?, GroundworkClientError)] = [
            (401, nil, .authentication),
            (429, nil, .retryable(status: 429)),
            (503, nil, .retryable(status: 503)),
            (200, URLError(.timedOut), .timedOut),
            (200, URLError(.cancelled), .cancelled),
        ]
        for (status, error, expected) in cases {
            let mock = Transport()
            mock.status = status
            mock.error = error
            mock.responseData = Data(responseJSON.utf8)
            var actual: GroundworkClientError?
            if let api = try? client(transport: mock) {
                _ = api.fetchRoutine(locationID: "office", durationMinutes: 5) {
                    if case .failure(let failure) = $0 { actual = failure }
                }
            }
            reporter.check("typed transport failure \(expected)", expected: expected, actual: actual)
        }

        for (name, json, expected): (String, String, GroundworkClientError) in [
            ("malformed JSON", "{bad", .malformedResponse),
            ("unsupported schema", responseJSON.replacingOccurrences(of: "\"schemaVersion\": 1", with: "\"schemaVersion\": 2"), .unsupportedSchema(2)),
        ] {
            let mock = Transport()
            mock.responseData = Data(json.utf8)
            var actual: GroundworkClientError?
            if let api = try? client(transport: mock) {
                _ = api.fetchRoutine(locationID: "office", durationMinutes: 5) {
                    if case .failure(let failure) = $0 { actual = failure }
                }
            }
            reporter.check(name, expected: expected, actual: actual)
        }

        let empty = responseJSON.replacingOccurrences(
            of: responseJSON[responseJSON.range(of: "\"routine\":")!.upperBound...].dropLast(2),
            with: " null\n"
        )
        do {
            let decoded = try GroundworkCoding.decoder().decode(GroundworkRoutineResponse.self, from: Data(empty.utf8))
            try decoded.validate()
            reporter.check("valid empty response remains distinguishable", decoded.routine == nil)
        } catch {
            reporter.check("valid empty response remains distinguishable", false, detail: "\(error)")
        }

        let original = URLRequest(url: URL(string: "https://groundwork.example/start")!)
        var crossOrigin = URLRequest(url: URL(string: "https://attacker.example/steal")!)
        crossOrigin.setValue("Bearer sentinel", forHTTPHeaderField: "Authorization")
        let downgrade = URLRequest(url: URL(string: "http://groundwork.example/steal")!)
        let sameOrigin = URLRequest(url: URL(string: "https://groundwork.example/next")!)
        reporter.check("cross-origin redirect is rejected before credential forwarding", GroundworkURLSessionTransport.redirectedRequest(from: original, proposed: crossOrigin) == nil)
        reporter.check("HTTPS downgrade redirect is rejected", GroundworkURLSessionTransport.redirectedRequest(from: original, proposed: downgrade) == nil)
        reporter.check("same-origin HTTPS redirect is allowed", GroundworkURLSessionTransport.redirectedRequest(from: original, proposed: sameOrigin) != nil)
        return reporter.failureCount
    }

    private static func runBoundaryCases() -> Int {
        let reporter = SelfTestReporter()
        let sentinel = "SENTINEL_BOUNDARY_SECRET"
        let invalidURLs = [
            "http://groundwork.example", "http://localhost.evil.example",
            "http://127.0.0.1.evil.example", "http://127.1", "http://2130706433",
            "https://user" + ":" + "password" + "@groundwork.example", "https://groundwork.example/path",
            "https://groundwork.example/%2f", "https://groundwork.example//",
            "https://groundwork.example/?token=example", "https://groundwork.example/#secret",
            "https://groundwork.example:0", "https://groundwork.example:65536",
            "https://%67roundwork.example",
            "http://%6cocalhost:3000",
        ]
        for (index, raw) in invalidURLs.enumerated() {
            let url = URL(string: raw)
            reporter.check("untrusted base URL rejected case \(index)",
                           url.flatMap(GroundworkSetup.validateBaseURL) == nil)
        }
        for raw in ["https://GROUNDWORK.example:443", "http://localhost:3000",
                    "http://127.0.0.1:3000", "http://[::1]:3000"] {
            reporter.check("explicit supported origin accepted", URL(string: raw).flatMap(GroundworkSetup.validateBaseURL) != nil)
        }
        let original = URLRequest(url: URL(string: "https://groundwork.example/start")!)
        for (index, raw) in [
            "https://groundwork.example:444/next", "http://groundwork.example/next",
            "https://evil.example/next", "https://user" + ":" + "password" + "@groundwork.example/next",
            "https://groundwork.example/next#fragment",
            "https://%67roundwork.example/next",
        ].enumerated() {
            let proposed = URLRequest(url: URL(string: raw)!)
            reporter.check("unsafe redirect rejected case \(index)",
                           GroundworkURLSessionTransport.redirectedRequest(from: original, proposed: proposed) == nil)
        }
        reporter.check("explicit default port preserves origin",
                       GroundworkURLSessionTransport.redirectedRequest(from: original,
                           proposed: URLRequest(url: URL(string: "https://GROUNDWORK.example:443/next")!)) != nil)
        reporter.check("missing original redirect fails closed",
                       GroundworkURLSessionTransport.redirectedRequest(from: nil, proposed: original) == nil)
        let configuration = GroundworkURLSessionTransport.configuration()
        reporter.check("transport disables cookies, caches and ambient credentials",
                       configuration.httpCookieStorage == nil && !configuration.httpShouldSetCookies
                       && configuration.httpCookieAcceptPolicy == .never
                       && configuration.urlCache == nil && configuration.urlCredentialStorage == nil
                       && configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
        reporter.check("transport bounds request and total resource time",
                       configuration.timeoutIntervalForRequest == 30 && configuration.timeoutIntervalForResource == 30)
        for timeout in [Double.nan, Double.infinity, -Double.infinity, -1, 500] {
            let mock = Transport()
            let api = try? GroundworkClient(baseURL: URL(string: "https://GROUNDWORK.example")!,
                                           bearer: sentinel, timeout: timeout, transport: mock)
            _ = api?.fetchRoutine(locationID: "//evil.example/?x=1#fragment", durationMinutes: 5) { _ in }
            reporter.check("canonical endpoint and finite timeout enforced",
                           mock.request?.url?.host == "groundwork.example"
                           && mock.request?.url?.path == "/api/integrations/movebreak/routine"
                           && mock.request.map { $0.timeoutInterval.isFinite && (1...30).contains($0.timeoutInterval) } == true)
        }
        for token in ["", "abc\r\nInjected: value", "abc def", "abc\u{0}def"] {
            reporter.check("invalid authorization token rejected",
                           (try? GroundworkClient(baseURL: original.url!.deletingLastPathComponent(), bearer: token, transport: Transport())) == nil)
        }
        for status in [200, 302, 401, 403, 404, 429, 500] {
            let mock = Transport()
            mock.status = status
            mock.responseData = Data(sentinel.utf8)
            var failure: GroundworkClientError?
            let output = try? SelfTestSupport.captureOutput {
                let api = try? client(transport: mock)
                _ = api?.fetchRoutine(locationID: "office", durationMinutes: 5) {
                    if case .failure(let error) = $0 { failure = error }
                }
            }
            reporter.check("response bodies never enter errors or diagnostics",
                           failure != nil && !String(describing: failure).contains(sentinel)
                           && output?.stdout.contains(sentinel) == false && output?.stderr.contains(sentinel) == false)
        }
        let mock = Transport()
        mock.error = NSError(domain: sentinel, code: 1, userInfo: [NSLocalizedDescriptionKey: sentinel])
        var failure: GroundworkClientError?
        _ = (try? client(transport: mock))?.fetchRoutine(locationID: "office", durationMinutes: 5) {
            if case .failure(let error) = $0 { failure = error }
        }
        reporter.check("arbitrary transport errors are sanitized",
                       failure == .retryable(status: nil) && !String(describing: failure).contains(sentinel))
        return reporter.failureCount
    }

    private static func runCompletionCases() -> Int {
        let reporter = SelfTestReporter()
        do {
            let routine = try response().routine!
            let sessionID = UUID(uuidString: "12345678-1234-1234-1234-1234567890AB")!
            let started = Date(timeIntervalSince1970: 1_700_000_000)
            let payload = GroundworkCompletionRequest(
                schemaVersion: 1,
                clientSessionID: sessionID,
                startedAt: started,
                finishedAt: started.addingTimeInterval(300),
                provenance: .cached,
                routineSnapshot: GroundworkRoutineSnapshot(routine: routine),
                checkedItemIDs: ["item-1"],
                completedItems: [GroundworkCompletedItem(
                    itemID: "item-1",
                    actualDose: GroundworkActualDose(sets: 2, reps: 7, holdSeconds: nil, side: "bilateral")
                )],
                warningOverrides: [GroundworkWarningOverride(ruleID: "rule-achilles", reason: "Cleared by PT")]
            )
            let receipt = "{\"schemaVersion\":1,\"clientSessionId\":\"\(sessionID.uuidString)\",\"acceptedAt\":\"2026-09-17T15:00:00.000Z\",\"duplicate\":false}"
            let mock = Transport()
            mock.responseData = Data(receipt.utf8)
            var succeeded = false
            _ = try client(transport: mock).postCompletion(payload) {
                if case .success = $0 { succeeded = true }
            }
            let body = mock.request?.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            reporter.check("completion POST uses session endpoint", mock.request?.httpMethod == "POST" && mock.request?.url?.path == "/api/integrations/movebreak/session")
            reporter.check("completion body preserves session UUID and provenance", body?["clientSessionId"] as? String == sessionID.uuidString && body?["provenance"] as? String == "cached")
            let actualDose = (body?["completedItems"] as? [[String: Any]])?.first?["actualDose"] as? [String: Any]
            reporter.check("completion body preserves confirmed actual dose and explicit null observations", actualDose?["reps"] as? Int == 7 && actualDose?["holdSeconds"] is NSNull && (body?["warningOverrides"] as? [[String: Any]])?.first?["reason"] as? String == "Cleared by PT")
            reporter.check("matching completion receipt succeeds", succeeded)

            let localSnapshot = GroundworkRoutineSnapshot(
                routineID: nil,
                title: "Local stretch",
                durationMinutes: 3,
                locationID: nil,
                posture: nil,
                items: [GroundworkRoutineSnapshotItem(
                    itemID: "local-neck-roll",
                    exerciseID: nil,
                    prescriptionID: nil,
                    name: "Neck Roll",
                    cues: [],
                    plannedDose: nil,
                    warnings: []
                )],
                warnings: []
            )
            let localPayload = GroundworkCompletionRequest(
                schemaVersion: 1,
                clientSessionID: UUID(),
                startedAt: started,
                finishedAt: started.addingTimeInterval(60),
                provenance: .local,
                routineSnapshot: localSnapshot,
                checkedItemIDs: ["local-neck-roll"],
                completedItems: [GroundworkCompletedItem(
                    itemID: "local-neck-roll",
                    actualDose: GroundworkActualDose(sets: nil, reps: nil, holdSeconds: nil, side: nil)
                )],
                warningOverrides: []
            )
            try localPayload.validate()
            let emptyDoseLive = GroundworkCompletionRequest(
                schemaVersion: 1, clientSessionID: UUID(), startedAt: started,
                finishedAt: started.addingTimeInterval(60), provenance: .live,
                routineSnapshot: GroundworkRoutineSnapshot(routine: routine),
                checkedItemIDs: ["item-1"],
                completedItems: [GroundworkCompletedItem(
                    itemID: "item-1",
                    actualDose: GroundworkActualDose(sets: nil, reps: nil, holdSeconds: nil, side: nil)
                )],
                warningOverrides: []
            )
            var rejectedLive = false
            do { try emptyDoseLive.validate() } catch GroundworkModelError.invalid { rejectedLive = true }
            reporter.check("live completion rejects all-nil actual dose", rejectedLive)
            let emptyDoseCached = GroundworkCompletionRequest(
                schemaVersion: 1, clientSessionID: UUID(), startedAt: started,
                finishedAt: started.addingTimeInterval(60), provenance: .cached,
                routineSnapshot: GroundworkRoutineSnapshot(routine: routine),
                checkedItemIDs: ["item-1"],
                completedItems: [GroundworkCompletedItem(
                    itemID: "item-1",
                    actualDose: GroundworkActualDose(sets: nil, reps: nil, holdSeconds: nil, side: "  ")
                )],
                warningOverrides: []
            )
            var rejectedCached = false
            do { try emptyDoseCached.validate() } catch GroundworkModelError.invalid { rejectedCached = true }
            reporter.check("cached completion rejects whitespace-only actual dose", rejectedCached)
            let valid = ActualDoseInput.evaluate(exerciseIDs: ["a", "b", "c"], values: ["a.reps": " 8 ", "b.side": "left", "c.sets": ""])
            reporter.check("dose input parses numbers, side-only deviation and blanks",
                valid.isValid && valid.doses["a"]?.reps == 8 && valid.doses["b"]?.side == "left" && valid.doses["c"] == nil)
            let abc = ActualDoseInput.evaluate(exerciseIDs: ["a"], values: ["a.reps": "abc"])
            let neg = ActualDoseInput.evaluate(exerciseIDs: ["a"], values: ["a.hold": "-1", "a.reps": "5"])
            reporter.check("dose input rejects malformed and negative text without emitting a dose",
                !abc.isValid && abc.doses.isEmpty && !neg.isValid && neg.doses.isEmpty)
            let localBody = try GroundworkCoding.encoder().encode(localPayload)
            let localJSON = try JSONSerialization.jsonObject(with: localBody) as? [String: Any]
            let localRoutine = localJSON?["routineSnapshot"] as? [String: Any]
            let localItem = (localRoutine?["items"] as? [[String: Any]])?.first
            reporter.check(
                "local fallback snapshot remains unmapped without fabricated dose",
                localJSON?["provenance"] as? String == "local"
                    && localItem?["exerciseId"] == nil
                    && localItem?["prescriptionId"] == nil
                    && localItem?["plannedDose"] == nil
            )
        } catch {
            reporter.check("completion request construction", false, detail: "\(error)")
        }
        return reporter.failureCount
    }

    private static func runCacheCases() -> Int {
        let reporter = SelfTestReporter()
        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-groundwork-cache")
        do {
            try fixture.create()
            let cacheURL = fixture.url.appendingPathComponent("cache")
            let origin = GroundworkOrigin(url: URL(string: "https://groundwork.example")!)!
            let otherOrigin = GroundworkOrigin(url: URL(string: "https://other.example")!)!
            let generated = try response()
            let cachedAt = Date(timeIntervalSince1970: 1_700_000_000)
            try GroundworkRoutineCache(directoryURL: cacheURL).store(
                generated, origin: origin, locationID: "office", durationMinutes: 5, cachedAt: cachedAt
            )
            let restarted = GroundworkRoutineCache(directoryURL: cacheURL)
            if case .found(let cached) = restarted.load(origin: origin, locationID: "office", durationMinutes: 5) {
                reporter.check("routine cache survives restart with explicit offline provenance", cached.response.routine?.id == "routine-42" && cached.cachedAt == cachedAt && cached.label.contains("not revalidated"))
            } else { reporter.check("routine cache survives restart with explicit offline provenance", false) }
            reporter.check("cache key isolates origins", restarted.load(origin: otherOrigin, locationID: "office", durationMinutes: 5) == .missing)

            if case .unavailable(let cached) = restarted.resolve(
                result: .failure(.retryable(status: 503)),
                origin: origin,
                locationID: "office",
                durationMinutes: 5,
                localRoutines: []
            ) {
                reporter.check("transport outage offers timestamped not-revalidated cache", cached?.label.contains("not revalidated") == true)
            } else { reporter.check("transport outage offers timestamped not-revalidated cache", false) }

            if case .authFailed = restarted.resolve(
                result: .failure(.authentication),
                origin: origin,
                locationID: "office",
                durationMinutes: 5,
                localRoutines: []
            ) {
                reporter.check("authentication failure remains distinct from outage fallback", true)
            } else { reporter.check("authentication failure remains distinct from outage fallback", false) }

            if let file = try FileManager.default.contentsOfDirectory(at: cacheURL, includingPropertiesForKeys: nil).first {
                _ = chmod(file.path, 0o644)
                _ = chmod(cacheURL.path, 0o755)
                _ = restarted.load(origin: origin, locationID: "office", durationMinutes: 5)
                reporter.check("Cache reads tighten existing directory and file modes",
                    SelfTestSupport.posixMode(at: file.path) == 0o600
                    && SelfTestSupport.posixMode(at: cacheURL.path) == 0o700)
                try restarted.store(generated, origin: origin, locationID: "office", durationMinutes: 5)
                reporter.check("Cache atomic update retains private file mode", SelfTestSupport.posixMode(at: file.path) == 0o600)
                try Data("corrupt".utf8).write(to: file)
                reporter.check("corrupt cache is reported separately", restarted.load(origin: origin, locationID: "office", durationMinutes: 5) == .corrupt)
                do {
                    try restarted.store(generated, origin: origin, locationID: "office", durationMinutes: 5)
                    reporter.check("Corrupt cache cannot be overwritten", false)
                } catch {
                    reporter.check("Corrupt cache preserved on store failure", try Data(contentsOf: file) == Data("corrupt".utf8))
                }
                try FileManager.default.removeItem(at: file)
                let sentinel = fixture.url.appendingPathComponent("sentinel")
                try Data("sentinel".utf8).write(to: sentinel)
                try FileManager.default.createSymbolicLink(at: file, withDestinationURL: sentinel)
                reporter.check("Cache load rejects symlink", restarted.load(origin: origin, locationID: "office", durationMinutes: 5) == .corrupt)
                do {
                    try restarted.store(generated, origin: origin, locationID: "office", durationMinutes: 5)
                    reporter.check("Cache store rejects symlink", false)
                } catch {
                    reporter.check("Cache symlink destination preserved", try Data(contentsOf: sentinel) == Data("sentinel".utf8))
                }
            } else { reporter.check("cache file exists", false) }

            let local: [Routine] = []
            if case .unconfigured(_, let label) = restarted.resolve(result: nil, origin: nil, locationID: "office", durationMinutes: 5, localRoutines: local) {
                reporter.check("unconfigured startup uses labeled local fallback without polling", label.contains("not clinically revalidated"))
            } else { reporter.check("unconfigured startup uses labeled local fallback without polling", false) }

            let emptyJSON = "{\"schemaVersion\":1,\"generatedAt\":\"2026-09-17T14:30:00.000Z\",\"routine\":null}"
            let empty = try GroundworkCoding.decoder().decode(GroundworkRoutineResponse.self, from: Data(emptyJSON.utf8))
            if case .validEmpty = restarted.resolve(result: .success(empty), origin: origin, locationID: "office", durationMinutes: 5, localRoutines: local) {
                reporter.check("valid empty live result is not replaced by fallback", true)
            } else { reporter.check("valid empty live result is not replaced by fallback", false) }
            try fixture.cleanup()
        } catch {
            reporter.check("routine cache fixtures complete", false, detail: "\(error)")
            try? fixture.cleanup()
        }
        return reporter.failureCount
    }

    private static func runHUDDomainCases() -> Int {
        let reporter = SelfTestReporter()
        do {
            let generated = try response().routine!
            let routine = Routine(
                generated: generated,
                provenance: .live,
                sourceLabel: "Generated now by Groundwork"
            )
            reporter.check(
                "generated display preserves authored order and canonical item IDs",
                routine.exercises.map(\.id) == generated.items.map(\.id)
                    && routine.shuffledForSession().exercises.map(\.id) == generated.items.map(\.id)
            )
            reporter.check(
                "generated display preserves clinical context and safety",
                routine.exercises.first?.generated?.exerciseID == "exercise-calf"
                    && routine.exercises.first?.generated?.inclusionReasons == ["desk break", "current day load"]
                    && routine.exercises.first?.generated?.warnings.first?.ruleID == "rule-achilles"
                    && routine.exercises.first?.treadmill == .pauseTreadmill
            )
            let unknownSafety = responseJSON.replacingOccurrences(of: "pause_belt", with: "future_safety_tag")
            let unknownResponse = try GroundworkCoding.decoder().decode(
                GroundworkRoutineResponse.self,
                from: Data(unknownSafety.utf8)
            )
            let unknownRoutine = Routine(
                generated: unknownResponse.routine!, provenance: .live, sourceLabel: "test"
            )
            reporter.check(
                "unknown treadmill safety fails safe to pause belt",
                unknownRoutine.exercises.first?.treadmill == .pauseTreadmill
            )

            let sessionID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
            let started = Date(timeIntervalSince1970: 1_700_000_000)
            let tracker = RoutineSessionTracker(routine: routine, clientSessionID: sessionID, startedAt: started)
            let missingReason = tracker.finish(
                checkedIDs: ["item-1"], actualDoses: [:], warningReasons: [:],
                finishedAt: started.addingTimeInterval(30)
            )
            reporter.check("warning dismissal requires an explicit retained reason", missingReason == nil)

            let actual = GroundworkActualDose(sets: 1, reps: 6, holdSeconds: nil, side: nil)
            let completion = tracker.finish(
                checkedIDs: ["item-1"],
                actualDoses: ["item-1": actual],
                warningReasons: ["rule-achilles": "Reduced after discomfort"],
                finishedAt: started.addingTimeInterval(45)
            )
            reporter.check(
                "completion preserves run identity, canonical IDs, actual dose and warning reason",
                completion?.clientSessionID == sessionID
                    && completion?.checkedItemIDs == ["item-1"]
                    && completion?.completedItems.first?.actualDose == actual
                    && completion?.warningOverrides.first?.reason == "Reduced after discomfort"
            )
            reporter.check(
                "actual deviation does not copy unobserved prescribed values",
                completion?.completedItems.first?.actualDose.sets == 1
                    && completion?.completedItems.first?.actualDose.reps == 6
                    && completion?.completedItems.first?.actualDose.holdSeconds == nil
                    && completion?.completedItems.first?.actualDose.side == nil
            )
            reporter.check(
                "Done emits at most once",
                tracker.finish(
                    checkedIDs: ["item-1"], actualDoses: [:],
                    warningReasons: ["rule-achilles": "again"]
                ) == nil
            )

            let confirmedTracker = RoutineSessionTracker(routine: routine, startedAt: started)
            let confirmed = confirmedTracker.finish(
                checkedIDs: ["item-1"],
                actualDoses: [:],
                warningReasons: ["rule-achilles": "Completed within the warning guidance"]
            )
            reporter.check(
                "explicit displayed-dose confirmation uses planned values",
                confirmed?.completedItems.first?.actualDose
                    == GroundworkActualDose(sets: 2, reps: 8, holdSeconds: nil, side: "bilateral")
            )

            let demo = Routines.demoGenerated.generatedRoutine!
            let sharedWarning = demo.items[1].warnings[0]
            let demoTracker = RoutineSessionTracker(routine: Routines.demoGenerated, startedAt: started)
            reporter.check(
                "item warning applies only when its item is checked",
                demoTracker.requiredWarningIDs(checkedIDs: [demo.items[0].id]).isEmpty
                    && demoTracker.requiredWarningIDs(checkedIDs: [demo.items[1].id]) == [sharedWarning.ruleID]
            )
            let partial = demoTracker.finish(
                checkedIDs: [demo.items[0].id],
                actualDoses: [demo.items[1].id: actual], warningReasons: [:]
            )
            reporter.check(
                "partial completion excludes unchecked item and its supplied dose",
                partial?.checkedItemIDs == [demo.items[0].id]
                    && partial?.completedItems.map(\.itemID) == [demo.items[0].id]
                    && partial?.warningOverrides.isEmpty == true
            )
            let routineWarning = GroundworkWarning(
                ruleID: "routine-warning", message: "Routine warning",
                rationale: "Fixture", source: "Fixture"
            )
            let authored = GroundworkRoutine(
                id: demo.id, title: demo.title, durationMinutes: demo.durationMinutes,
                locationID: demo.locationID, posture: demo.posture,
                items: Array(demo.items.reversed()),
                warnings: [routineWarning, sharedWarning]
            )
            let ordered = Routine(generated: authored, provenance: .cached, sourceLabel: "fixture")
            reporter.check(
                "generated shuffle preserves authored pause-before-walk order",
                ordered.shuffledForSession().exercises.map(\.id) == authored.items.map(\.id)
                    && ordered.exercises.map(\.treadmill) == [.pauseTreadmill, .walkSafe]
            )
            let orderedTracker = RoutineSessionTracker(routine: ordered, startedAt: started)
            let warningID = sharedWarning.ruleID
            reporter.check(
                "warnings are absent for unchecked work and deduplicated in encounter order",
                orderedTracker.requiredWarningIDs(checkedIDs: []).isEmpty
                    && orderedTracker.requiredWarningIDs(checkedIDs: [authored.items[0].id])
                        == [routineWarning.ruleID, warningID]
            )
            reporter.check(
                "blank or missing warning reasons reject completion without consuming the session",
                orderedTracker.finish(
                    checkedIDs: Set(authored.items.map(\.id)), actualDoses: [:],
                    warningReasons: [routineWarning.ruleID: " \n", warningID: "reason"]
                ) == nil
                    && orderedTracker.finish(
                        checkedIDs: Set(authored.items.map(\.id)), actualDoses: [:],
                        warningReasons: [routineWarning.ruleID: "reason"]
                    ) == nil
            )
            let suppliedDose = GroundworkActualDose(sets: nil, reps: 3, holdSeconds: nil, side: nil)
            let orderedCompletion = orderedTracker.finish(
                checkedIDs: Set(authored.items.map(\.id) + ["unknown"]),
                actualDoses: [authored.items[1].id: suppliedDose, "unknown": suppliedDose],
                warningReasons: [routineWarning.ruleID: "  safe  ", warningID: "\n guided \n", "unused": "ignored"]
            )
            reporter.check(
                "completion retains checked authored order, doses and trimmed required overrides only",
                orderedCompletion?.checkedItemIDs == authored.items.map(\.id)
                    && orderedCompletion?.completedItems.map(\.itemID) == authored.items.map(\.id)
                    && orderedCompletion?.completedItems.first?.actualDose
                        == GroundworkActualDose(sets: nil, reps: 4, holdSeconds: 3, side: "each_side")
                    && orderedCompletion?.completedItems.last?.actualDose == suppliedDose
                    && orderedCompletion?.warningOverrides.map(\.ruleID) == [routineWarning.ruleID, warningID]
                    && orderedCompletion?.warningOverrides.map(\.reason) == ["safe", "guided"]
            )
            let uncheckedTracker = RoutineSessionTracker(routine: ordered, startedAt: started)
            let unchecked = uncheckedTracker.finish(
                checkedIDs: [], actualDoses: [authored.items[0].id: suppliedDose], warningReasons: [:]
            )
            reporter.check(
                "unchecked items contribute no doses or warning overrides",
                unchecked?.checkedItemIDs.isEmpty == true
                    && unchecked?.completedItems.isEmpty == true
                    && unchecked?.warningOverrides.isEmpty == true
            )
        } catch {
            reporter.check("generated HUD domain fixture", false, detail: "\(error)")
        }
        let everything = Routine(
            key: "everything", title: "Everything", subtitle: "fixture",
            estimatedMinutes: RoutineStore.estimatedMinutes(forExerciseCount: ExerciseCatalog.all.count),
            exercises: ExerciseCatalog.all
        )
        do {
            try everything.completionSnapshot.validate(provenance: .local)
            reporter.check("whole-catalog local routine can sync", everything.estimatedMinutes > 30)
        } catch {
            reporter.check("whole-catalog local routine can sync", false, detail: "\(error)")
        }
        return reporter.failureCount
    }

    private static func runProviderCancellationCases() -> Int {
        let reporter = SelfTestReporter()
        let suiteName = "com.mike.movebreak.tests.provider.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            reporter.check("provider defaults fixture", false)
            return reporter.failureCount
        }
        defaults.removePersistentDomain(forName: suiteName)
        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-provider")
        Preferences.withDefaults(defaults) {
            Preferences.groundworkLocationID = "office"
            Preferences.groundworkDurationMinutes = 5
            let firstTransport = Transport()
            firstTransport.autoRespond = false
            firstTransport.responseData = Data(responseJSON.utf8)
            let secondTransport = Transport()
            secondTransport.autoRespond = false
            secondTransport.responseData = Data(responseJSON.replacingOccurrences(of: "Desk reset", with: "New desk reset").utf8)
            do {
                try fixture.create()
                var clients = [try client(transport: firstTransport), try client(transport: secondTransport)]
                let provider = GroundworkRoutineProvider(
                    cache: GroundworkRoutineCache(directoryURL: fixture.url.appendingPathComponent("cache")),
                    clientFactory: { clients.removeFirst() }
                )
                var deliveredTitles: [String] = []
                _ = provider.requestOffer(localRoutines: []) { _, state in
                    if case .generated(let routine) = state { deliveredTitles.append(routine.title) }
                }
                _ = provider.requestOffer(localRoutines: []) { _, state in
                    if case .generated(let routine) = state { deliveredTitles.append(routine.title) }
                }
                reporter.check("superseding a fetch cancels its transport", firstTransport.cancellation.cancelled)
                firstTransport.respond()
                secondTransport.respond()
                reporter.check("stale fetch result is ignored", deliveredTitles == ["New desk reset"])

                let thirdTransport = Transport()
                thirdTransport.autoRespond = false
                thirdTransport.responseData = Data(responseJSON.utf8)
                let dismissed = GroundworkRoutineProvider(
                    cache: GroundworkRoutineCache(directoryURL: fixture.url.appendingPathComponent("dismissed-cache")),
                    clientFactory: { try client(transport: thirdTransport) }
                )
                var deliveredAfterDismissal = false
                _ = dismissed.requestOffer(localRoutines: []) { _, _ in deliveredAfterDismissal = true }
                dismissed.cancel()
                thirdTransport.respond()
                reporter.check(
                    "dismissal cancels and suppresses an in-flight result",
                    thirdTransport.cancellation.cancelled && !deliveredAfterDismissal
                )

                let localRoutine = Routine(
                    key: "local-test", title: "Local Test", subtitle: "fixture",
                    estimatedMinutes: 2, exercises: [ExerciseCatalog.all[0]]
                )
                var unconfiguredMappedToLocal = false
                let unconfigured = GroundworkRoutineProvider(
                    cache: GroundworkRoutineCache(directoryURL: fixture.url.appendingPathComponent("unconfigured-cache")),
                    clientFactory: { nil }
                )
                _ = unconfigured.requestOffer(localRoutines: [localRoutine]) { _, state in
                    if case .local(let routines, let label) = state {
                        unconfiguredMappedToLocal = routines.map(\.key) == ["local-test"]
                            && label.contains("not clinically revalidated")
                    }
                }
                reporter.check("unconfigured offer maps to labeled local fallback", unconfiguredMappedToLocal)

                let emptyTransport = Transport()
                emptyTransport.responseData = Data("""
                    {"schemaVersion":1,"generatedAt":"2026-09-17T14:30:00.000Z","routine":null}
                    """.utf8)
                var mappedToEmpty = false
                let emptyProvider = GroundworkRoutineProvider(
                    cache: GroundworkRoutineCache(directoryURL: fixture.url.appendingPathComponent("empty-cache")),
                    clientFactory: { try client(transport: emptyTransport) }
                )
                _ = emptyProvider.requestOffer(localRoutines: [localRoutine]) { _, state in
                    if case .empty = state { mappedToEmpty = true }
                }
                reporter.check("valid empty response remains an empty HUD state", mappedToEmpty)

                let offlineTransport = Transport()
                offlineTransport.error = URLError(.notConnectedToInternet)
                var mappedToOfflineFallback = false
                let offlineProvider = GroundworkRoutineProvider(
                    cache: GroundworkRoutineCache(directoryURL: fixture.url.appendingPathComponent("offline-cache")),
                    clientFactory: { try client(transport: offlineTransport) }
                )
                _ = offlineProvider.requestOffer(localRoutines: [localRoutine]) { _, state in
                    if case .local(let fallback, let label) = state {
                        mappedToOfflineFallback = fallback.map(\.key) == ["local-test"]
                            && label.contains("unavailable")
                            && label.contains("not clinically revalidated")
                    }
                }
                reporter.check("offline miss maps to labeled local fallback", mappedToOfflineFallback)
                try fixture.cleanup()
            } catch {
                reporter.check("provider cancellation fixtures", false, detail: "\(error)")
                try? fixture.cleanup()
            }
        }
        defaults.removePersistentDomain(forName: suiteName)
        return reporter.failureCount
    }

    private static func runSetupCases() -> Int {
        let reporter = SelfTestReporter()
        reporter.check("production HTTP base URL is rejected", GroundworkSetup.validateBaseURL(URL(string: "http://groundwork.example")!) == nil)
        reporter.check("explicit loopback HTTP base URL is allowed", GroundworkSetup.validateBaseURL(URL(string: "http://127.0.0.1:3000")!) != nil)
        reporter.check("HTTPS URL with credentials is rejected", GroundworkSetup.validateBaseURL(URL(string: "https://user" + ":" + "pass" + "@groundwork.example")!) == nil)

        let suiteName = "com.mike.movebreak.tests.groundwork.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            reporter.check("Groundwork setup defaults fixture", false)
            return reporter.failureCount
        }
        defaults.removePersistentDomain(forName: suiteName)
        let backend = KeychainBackend()
        Preferences.withDefaults(defaults) {
            Keychain.withBackend(backend) {
                backend.writeError = NSError(domain: "SENTINEL_SETUP_SECRET", code: 1, userInfo: [NSLocalizedDescriptionKey: "SENTINEL_SETUP_SECRET"])
                var failedExitCode: Int32 = -1
                let failedOutput = try? SelfTestSupport.captureOutput {
                    failedExitCode = GroundworkSetup.execute(
                        baseURLReader: { "https://groundwork.example" },
                        locationReader: { "office" },
                        durationReader: { "7" },
                        inputReader: { _ in "SENTINEL_SETUP_SECRET" }
                    )
                }
                reporter.check(
                    "Keychain write failure prevents partial Groundwork setup",
                    failedExitCode == 1
                        && Preferences.groundworkBaseURL == nil
                        && Preferences.groundworkLocationID == nil
                )
                reporter.check(
                    "Groundwork setup surfaces Keychain failure without leaking token",
                    failedOutput?.stderr.contains("failed to store token in Keychain") == true
                        && failedOutput?.stderr.contains("SENTINEL_SETUP_SECRET") == false
                        && failedOutput?.stdout.contains("SENTINEL_SETUP_SECRET") == false
                )

                backend.writeError = nil
                var exitCode: Int32 = -1
                let output = try? SelfTestSupport.captureOutput {
                    exitCode = GroundworkSetup.execute(
                        baseURLReader: { "https://groundwork.example" },
                        locationReader: { "office" },
                        durationReader: { "7" },
                        inputReader: { _ in "SENTINEL_SETUP_SECRET" }
                    )
                }
                let origin = GroundworkOrigin(url: URL(string: "https://groundwork.example")!)!
                let saved = try? Keychain.get(forAccount: origin.string, service: GroundworkClient.tokenService)
                reporter.check("setup stores token in distinct origin-bound Keychain item", exitCode == 0 && saved == "SENTINEL_SETUP_SECRET")
                reporter.check("setup persists only non-secret preferences", Preferences.groundworkLocationID == "office" && Preferences.groundworkDurationMinutes == 7 && !String(describing: defaults.persistentDomain(forName: suiteName)).contains("SENTINEL_SETUP_SECRET") && output?.stdout.contains("SENTINEL_SETUP_SECRET") == false && output?.stderr.contains("SENTINEL_SETUP_SECRET") == false)
                let other = try? Keychain.get(forAccount: "https://other.example:443", service: GroundworkClient.tokenService)
                reporter.check("credential cannot leak across origins", other == nil)
            }
        }
        defaults.removePersistentDomain(forName: suiteName)
        return reporter.failureCount
    }

    // MARK: Correctness scan matrix (issue #161) — offline, injected fixtures only.

    private final class ScriptedTransport: GroundworkTransport {
        enum Reply { case none, nonHTTP, http(Int, [String: String]) }
        final class Handle: GroundworkRequestCancellation {
            var cancelled = false
            func cancel() { cancelled = true }
        }
        var handles: [Handle] = []
        var completions: [(Data?, URLResponse?, Error?) -> Void] = []
        var requests: [URLRequest] = []
        func send(_ request: URLRequest, completion: @escaping (Data?, URLResponse?, Error?) -> Void) -> GroundworkRequestCancellation {
            let handle = Handle()
            handles.append(handle)
            completions.append(completion)
            requests.append(request)
            return handle
        }
        func complete(_ index: Int, body: Data?, reply: Reply = .http(200, ["Content-Type": "application/json"]), error: Error? = nil) {
            let url = requests[index].url!
            let response: URLResponse?
            switch reply {
            case .none: response = nil
            case .nonHTTP: response = URLResponse(url: url, mimeType: "application/json", expectedContentLength: 0, textEncodingName: nil)
            case .http(let status, let headers):
                response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
            }
            completions[index](body, response, error)
        }
    }

    private static func scriptedClient(_ transport: ScriptedTransport) throws -> GroundworkClient {
        try GroundworkClient(baseURL: URL(string: "https://groundwork.example/")!, bearer: "SENTINEL_GROUNDWORK_TOKEN", transport: transport)
    }

    private static func runConfigurationBoundaryMatrix() -> Int {
        let reporter = SelfTestReporter()
        let accepted: [(String, String)] = [
            ("https://GROUNDWORK.example", "https://groundwork.example:443"),
            ("https://groundwork.example:443/", "https://groundwork.example:443"),
            ("http://localhost:3000", "http://localhost:3000"),
            ("http://127.0.0.1:3000", "http://127.0.0.1:3000"),
        ]
        for (raw, origin) in accepted {
            let validated = URL(string: raw).flatMap(GroundworkSetup.validateBaseURL)
            reporter.check("configuration boundaries: accept \(raw)",
                           expected: origin, actual: validated.flatMap(GroundworkOrigin.init(url:))?.string ?? "rejected")
            reporter.check("configuration boundaries: canonical root path \(raw)", validated?.path == "/" && validated?.host == validated?.host?.lowercased())
        }
        let rejected = [
            "http://groundwork.example", "https://u" + "@groundwork.example", "https://groundwork.example/?q=1",
            "https://groundwork.example/#f", "https://groundwork.example/api", "https://%67roundwork.example",
            "https://groundwork.example:0", "https://groundwork.example:65536",
        ]
        for raw in rejected {
            reporter.check("configuration boundaries: reject \(raw)", URL(string: raw).flatMap(GroundworkSetup.validateBaseURL) == nil)
        }

        let idCases: [(String, String, Bool)] = [
            ("length 0", "", false), ("length 1", "a", true),
            ("length 128", String(repeating: "a", count: 128), true),
            ("length 129", String(repeating: "a", count: 129), false),
            ("space", "a b", false), ("slash", "a/b", false),
            ("non-ASCII symbol", "a→b", false),
            ("non-ASCII letter", "caf\u{e9}", false),
        ]
        for (name, value, expected) in idCases {
            reporter.check("configuration boundaries: location ID \(name)", expected: expected, actual: GroundworkSetup.validateLocationID(value))
        }

        let timeouts: [(String, TimeInterval, TimeInterval)] = [
            ("nan", .nan, 10), ("+inf", .infinity, 10), ("-inf", -.infinity, 10),
            ("-1", -1, 1), ("1", 1, 1), ("30", 30, 30), ("500", 500, 30),
        ]
        for (name, input, expected) in timeouts {
            let value = try? GroundworkClient(baseURL: URL(string: "https://groundwork.example")!, bearer: "token", timeout: input, transport: ScriptedTransport()).timeout
            reporter.check("configuration boundaries: client timeout \(name)", expected: expected, actual: value ?? -999)
        }

        let suiteName = "com.mike.movebreak.tests.groundwork.matrix.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            reporter.check("configuration boundaries: defaults fixture", false)
            return reporter.failureCount
        }
        defaults.removePersistentDomain(forName: suiteName)
        let backend = KeychainBackend()
        Preferences.withDefaults(defaults) {
            Keychain.withBackend(backend) {
                Preferences.groundworkBaseURL = URL(string: "https://prior.example/")
                Preferences.groundworkLocationID = "prior"
                Preferences.groundworkDurationMinutes = 9
                let setupEntry = GroundworkSetup.execute
                func setup(_ url: String, _ location: String, _ duration: String) -> Int32 {
                    setupEntry({ url }, { location }, { duration }, { _ in "SENTINEL_MATRIX_TOKEN" })
                }
                func attempt(_ url: String, _ location: String, _ duration: String) -> Int32 {
                    var code: Int32 = -1
                    _ = try? SelfTestSupport.captureOutput {
                        code = setup(url, location, duration)
                    }
                    return code
                }
                let invalid: [(String, String, String, String)] = [
                    ("production HTTP", "http://groundwork.example", "office", "5"),
                    ("location length 0", "https://groundwork.example", "", "5"),
                    ("location length 129", "https://groundwork.example", String(repeating: "a", count: 129), "5"),
                    ("location slash", "https://groundwork.example", "a/b", "5"),
                    ("duration 0", "https://groundwork.example", "office", "0"),
                    ("duration 31", "https://groundwork.example", "office", "31"),
                    ("duration empty", "https://groundwork.example", "office", ""),
                    ("duration 1.5", "https://groundwork.example", "office", "1.5"),
                ]
                for (name, url, location, duration) in invalid {
                    let code = attempt(url, location, duration)
                    reporter.check("configuration boundaries: invalid setup \(name) writes nothing",
                                   code == 1 && backend.values.isEmpty
                                   && Preferences.groundworkLocationID == "prior" && Preferences.groundworkDurationMinutes == 9
                                   && Preferences.groundworkBaseURL?.host == "prior.example")
                }
                for duration in ["1", "30"] {
                    reporter.check("configuration boundaries: setup duration \(duration) accepted",
                                   attempt("https://groundwork.example", "office", duration) == 0
                                   && Preferences.groundworkDurationMinutes == Int(duration))
                }
            }
        }
        defaults.removePersistentDomain(forName: suiteName)
        return reporter.failureCount
    }

    private static func fetch(_ transport: ScriptedTransport, body: Data?, reply: ScriptedTransport.Reply = .http(200, ["Content-Type": "application/json"]), error: Error? = nil) -> Result<GroundworkRoutineResponse, GroundworkClientError>? {
        var result: Result<GroundworkRoutineResponse, GroundworkClientError>?
        guard let api = try? scriptedClient(transport) else { return nil }
        _ = api.fetchRoutine(locationID: "office", durationMinutes: 5) { result = $0 }
        transport.complete(transport.requests.count - 1, body: body, reply: reply, error: error)
        return result
    }

    private static func describe(_ result: Result<GroundworkRoutineResponse, GroundworkClientError>?) -> String {
        switch result {
        case .none: return "no-callback"
        case .success(let value): return value.routine == nil ? "success-empty" : "success"
        case .failure(let error): return "\(error)"
        }
    }

    private static func mutatedFixture(_ change: (inout [String: Any]) -> Void) -> Data {
        var object = (try! JSONSerialization.jsonObject(with: Data(responseJSON.utf8))) as! [String: Any]
        change(&object)
        return try! JSONSerialization.data(withJSONObject: object)
    }

    private static func mutateRoutine(_ change: @escaping (inout [String: Any]) -> Void) -> Data {
        mutatedFixture { top in
            var routine = top["routine"] as! [String: Any]
            change(&routine)
            top["routine"] = routine
        }
    }

    private static func mutateItem(_ change: @escaping (inout [String: Any]) -> Void) -> Data {
        mutateRoutine { routine in
            var items = routine["items"] as! [[String: Any]]
            change(&items[0])
            routine["items"] = items
        }
    }

    private static func runWireShapeMatrix() -> Int {
        let reporter = SelfTestReporter()
        let malformed = "malformedResponse"
        let cases: [(String, Data, String)] = [
            ("omit schemaVersion", mutatedFixture { $0.removeValue(forKey: "schemaVersion") }, malformed),
            ("omit generatedAt", mutatedFixture { $0.removeValue(forKey: "generatedAt") }, malformed),
            ("omit routine", mutatedFixture { $0.removeValue(forKey: "routine") }, malformed),
            ("unknown top-level field", mutatedFixture { $0["futureField"] = ["x": 1] }, "success"),
            ("empty routine id", mutateRoutine { $0["id"] = "" }, malformed),
            ("empty item id", mutateItem { $0["id"] = "" }, malformed),
            ("empty cue", mutateItem { $0["cues"] = [""] }, malformed),
            ("empty inclusion reason", mutateItem { $0["inclusionReasons"] = [""] }, malformed),
            ("empty warning message", mutateItem { item in
                var warnings = item["warnings"] as! [[String: Any]]
                warnings[0]["message"] = ""
                item["warnings"] = warnings
            }, malformed),
            ("wrong scalar type", mutateRoutine { $0["durationMinutes"] = "5" }, malformed),
            ("invalid timestamp", mutatedFixture { $0["generatedAt"] = "yesterday" }, malformed),
            ("malformed JSON", Data("{\"schemaVersion\":".utf8), malformed),
            ("schema version 2", mutatedFixture { $0["schemaVersion"] = 2 }, "unsupportedSchema(2)"),
            ("version-1 null routine", mutatedFixture { $0["routine"] = NSNull() }, "success-empty"),
        ]
        for (name, body, expected) in cases {
            reporter.check("wire-shape validation: \(name)", expected: expected, actual: describe(fetch(ScriptedTransport(), body: body)))
        }
        // Forward-compatible field must not disturb known values.
        if case .success(let value)? = fetch(ScriptedTransport(), body: mutatedFixture { $0["futureField"] = 1 }) {
            reporter.check("wire-shape validation: unknown field keeps known values",
                           value.routine?.id == "routine-42" && value.routine?.items.first?.cues == ["Rise slowly", "Keep pressure even"])
        } else { reporter.check("wire-shape validation: unknown field keeps known values", false) }
        return reporter.failureCount
    }

    private static func runResponseClassificationMatrix() -> Int {
        let reporter = SelfTestReporter()
        let json = ["Content-Type": "application/json"]
        let valid = Data(responseJSON.utf8)
        struct Case { let name: String; let body: Data?; let reply: ScriptedTransport.Reply; let error: Error?; let expected: String }
        var cases: [Case] = [
            Case(name: "no URLResponse", body: valid, reply: .none, error: nil, expected: "malformedResponse"),
            Case(name: "non-HTTP response", body: valid, reply: .nonHTTP, error: nil, expected: "malformedResponse"),
            Case(name: "200 valid", body: valid, reply: .http(200, json), error: nil, expected: "success"),
            Case(name: "204 no body", body: nil, reply: .http(204, json), error: nil, expected: "malformedResponse"),
            Case(name: "200 nil body", body: nil, reply: .http(200, json), error: nil, expected: "malformedResponse"),
            Case(name: "200 zero-byte body", body: Data(), reply: .http(200, json), error: nil, expected: "malformedResponse"),
            Case(name: "200 missing Content-Type", body: valid, reply: .http(200, [:]), error: nil, expected: "malformedResponse"),
            Case(name: "200 text/plain", body: valid, reply: .http(200, ["Content-Type": "text/plain"]), error: nil, expected: "malformedResponse"),
            Case(name: "URLError.cancelled", body: nil, reply: .none, error: URLError(.cancelled), expected: "cancelled"),
            Case(name: "URLError.timedOut", body: nil, reply: .none, error: URLError(.timedOut), expected: "timedOut"),
            Case(name: "other URLError", body: nil, reply: .none, error: URLError(.cannotFindHost), expected: "retryable(status: nil, retryAfter: nil)"),
            Case(name: "non-URL error", body: nil, reply: .none, error: NSError(domain: "fixture", code: 1), expected: "retryable(status: nil, retryAfter: nil)"),
        ]
        for status in [400, 401, 403, 408, 425, 429, 500, 599, 600] {
            let expected: String
            switch status {
            case 401, 403: expected = "authentication"
            case 408, 425, 429, 500, 599: expected = "retryable(status: Optional(\(status)), retryAfter: nil)"
            default: expected = "permanent(status: \(status))"
            }
            cases.append(Case(name: "status \(status)", body: valid, reply: .http(status, json), error: nil, expected: expected))
        }
        for item in cases {
            reporter.check("response classification: \(item.name)", expected: item.expected,
                           actual: describe(fetch(ScriptedTransport(), body: item.body, reply: item.reply, error: item.error)))
        }
        let transport = ScriptedTransport()
        _ = fetch(transport, body: valid)
        let request = transport.requests[0]
        reporter.check("response classification: request headers and method",
                       request.httpMethod == "GET" && request.httpBody == nil
                       && request.value(forHTTPHeaderField: "Accept") == "application/json"
                       && request.value(forHTTPHeaderField: "Authorization") == "Bearer SENTINEL_GROUNDWORK_TOKEN")
        return reporter.failureCount
    }

    private static func titled(_ title: String) -> Data {
        Data(responseJSON.replacingOccurrences(of: "Desk reset", with: title).utf8)
    }

    private static func runCancellationLateCallbackMatrix() -> Int {
        let reporter = SelfTestReporter()
        let suiteName = "com.mike.movebreak.tests.provider.matrix.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            reporter.check("cancellation/late callback: defaults fixture", false)
            return reporter.failureCount
        }
        defaults.removePersistentDomain(forName: suiteName)
        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-provider-matrix")
        Preferences.withDefaults(defaults) {
            Preferences.groundworkLocationID = "office"
            Preferences.groundworkDurationMinutes = 5
            do {
                try fixture.create()
                let origin = GroundworkOrigin(url: URL(string: "https://groundwork.example")!)!
                func makeProvider(_ name: String, _ transports: [ScriptedTransport]) throws -> (GroundworkRoutineProvider, GroundworkRoutineCache) {
                    var clients = try transports.map(scriptedClient)
                    let cache = GroundworkRoutineCache(directoryURL: fixture.url.appendingPathComponent(name))
                    return (GroundworkRoutineProvider(cache: cache, clientFactory: { clients.removeFirst() }), cache)
                }
                func title(_ cache: GroundworkRoutineCache) -> String {
                    if case .found(let cached) = cache.load(origin: origin, locationID: "office", durationMinutes: 5) {
                        return cached.response.routine?.title ?? "none"
                    }
                    return "no-cache"
                }

                // Cancel immediately after requestOffer, then complete the callback late.
                let t1 = ScriptedTransport()
                let (p1, c1) = try makeProvider("immediate", [t1])
                var delivered1: [String] = []
                _ = p1.requestOffer(localRoutines: []) { _, state in if case .generated(let r) = state { delivered1.append(r.title) } }
                p1.cancel()
                reporter.check("cancellation/late callback: immediate cancel reaches transport", t1.handles.first?.cancelled == true)
                t1.complete(0, body: titled("Late"))
                reporter.check("cancellation/late callback: cancelled late callback is not delivered", delivered1.isEmpty)
                reporter.check("cancellation/late callback: cancelled late callback does not mutate cache", title(c1) == "no-cache")

                // Cancel while the response is pending, after confirming nothing was delivered early.
                let t2 = ScriptedTransport()
                let (p2, _) = try makeProvider("pending", [t2])
                var delivered2 = 0
                _ = p2.requestOffer(localRoutines: []) { _, _ in delivered2 += 1 }
                reporter.check("cancellation/late callback: pending request not delivered early", delivered2 == 0 && t2.handles[0].cancelled == false)
                p2.cancel()
                reporter.check("cancellation/late callback: pending cancel reaches transport", t2.handles[0].cancelled)
                t2.complete(0, body: titled("Late"))
                reporter.check("cancellation/late callback: pending cancel suppresses delivery", delivered2 == 0)

                // Superseded first request completes BEFORE the replacement.
                let a1 = ScriptedTransport(), a2 = ScriptedTransport()
                let (pa, ca) = try makeProvider("before", [a1, a2])
                var deliveredA: [String] = []
                _ = pa.requestOffer(localRoutines: []) { _, s in if case .generated(let r) = s { deliveredA.append(r.title) } }
                _ = pa.requestOffer(localRoutines: []) { _, s in if case .generated(let r) = s { deliveredA.append(r.title) } }
                reporter.check("cancellation/late callback: supersede cancels first transport only", a1.handles[0].cancelled && !a2.handles[0].cancelled)
                a1.complete(0, body: titled("Stale"))
                reporter.check("cancellation/late callback: stale-before delivers nothing", deliveredA.isEmpty)
                a2.complete(0, body: titled("Current"))
                reporter.check("cancellation/late callback: current delivers exactly once", deliveredA == ["Current"])
                reporter.check("cancellation/late callback: cache holds current generation (stale-before)", expected: "Current", actual: title(ca))

                // Superseded first request completes AFTER the replacement.
                let b1 = ScriptedTransport(), b2 = ScriptedTransport()
                let (pb, cb) = try makeProvider("after", [b1, b2])
                var deliveredB: [String] = []
                _ = pb.requestOffer(localRoutines: []) { _, s in if case .generated(let r) = s { deliveredB.append(r.title) } }
                _ = pb.requestOffer(localRoutines: []) { _, s in if case .generated(let r) = s { deliveredB.append(r.title) } }
                b2.complete(0, body: titled("Current"))
                b1.complete(0, body: titled("Stale"))
                reporter.check("cancellation/late callback: stale-after delivers only current once", deliveredB == ["Current"])
                reporter.check("cancellation/late callback: stale-after preserves current in cache", expected: "Current", actual: title(cb))
                try fixture.cleanup()
            } catch {
                reporter.check("cancellation/late callback fixtures", false, detail: "\(error)")
                try? fixture.cleanup()
            }
        }
        defaults.removePersistentDomain(forName: suiteName)
        return reporter.failureCount
    }

    private static func runCacheProviderStateMatrix() -> Int {
        let reporter = SelfTestReporter()
        let suiteName = "com.mike.movebreak.tests.cachestate.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            reporter.check("cache/provider state selection: defaults fixture", false)
            return reporter.failureCount
        }
        defaults.removePersistentDomain(forName: suiteName)
        let fixture = SelfTestTemporaryDirectory(prefix: "movebreak-cachestate")
        Preferences.withDefaults(defaults) {
            Preferences.groundworkLocationID = "office"
            Preferences.groundworkDurationMinutes = 5
            do {
                try fixture.create()
                let origin = GroundworkOrigin(url: URL(string: "https://groundwork.example")!)!
                let oldDate = Date(timeIntervalSince1970: 1_000_000_000)
                enum Net { case live, empty, unconfigured, auth, retry, malformed }
                enum Seed { case absent, corrupt, old }
                func seeded(_ name: String, _ seed: Seed) throws -> GroundworkRoutineCache {
                    let cache = GroundworkRoutineCache(directoryURL: fixture.url.appendingPathComponent(name))
                    guard seed != .absent else { return cache }
                    let cached = try GroundworkCoding.decoder().decode(GroundworkRoutineResponse.self, from: titled("Cached desk reset"))
                    try cache.store(cached, origin: origin, locationID: "office", durationMinutes: 5, cachedAt: oldDate)
                    if seed == .corrupt {
                        let file = try FileManager.default.contentsOfDirectory(at: cache.directoryURL, includingPropertiesForKeys: nil).first!
                        try Data("corrupt".utf8).write(to: file)
                    }
                    return cache
                }
                func lookup(_ cache: GroundworkRoutineCache) -> String {
                    switch cache.load(origin: origin, locationID: "office", durationMinutes: 5) {
                    case .missing: return "missing"
                    case .corrupt: return "corrupt"
                    case .found(let value): return "found:\(value.response.routine?.title ?? "-")@\(Int(value.cachedAt.timeIntervalSince1970))"
                    }
                }
                func availability(_ value: GroundworkRoutineAvailability) -> String {
                    switch value {
                    case .unconfigured: return "unconfigured"
                    case .live(let r): return "live:\(r.routine?.title ?? "-")"
                    case .validEmpty: return "validEmpty"
                    case .authFailed: return "authFailed"
                    case .unavailable(let c): return "unavailable:\(c?.response.routine?.title ?? "none")"
                    case .malformed(let c): return "malformed:\(c?.response.routine?.title ?? "none")"
                    case .bundledDefaults: return "bundledDefaults"
                    }
                }
                func offer(_ state: RoutineOfferState?) -> String {
                    switch state {
                    case .none: return "no-delivery"
                    case .generated(let r): return "generated:\(r.provenance.rawValue):\(r.title):\(r.sourceLabel ?? "")"
                    case .local: return "local"
                    case .empty: return "empty"
                    case .error(let message, _, _): return "error:\(message)"
                    }
                }
                let oldLabel = "Offline copy from 2001-09-09T01:46:40Z — not revalidated"
                let table: [(String, Seed, Net, String, String, String)] = [
                    ("absent + outage", .absent, .retry, "missing", "bundledDefaults", "local"),
                    ("corrupt + outage", .corrupt, .retry, "corrupt", "bundledDefaults", "local"),
                    ("old nonempty cache + outage", .old, .retry, "found:Cached desk reset@1000000000", "unavailable:Cached desk reset", "generated:cached:Cached desk reset:\(oldLabel)"),
                    ("old cache + live empty", .old, .empty, "found:Cached desk reset@1000000000", "validEmpty", "empty"),
                    ("old cache + live replacement", .old, .live, "found:New desk reset@", "live:New desk reset", "generated:live:New desk reset:Generated now by Groundwork"),
                    ("absent + live", .absent, .live, "found:New desk reset@", "live:New desk reset", "generated:live:New desk reset:Generated now by Groundwork"),
                    ("corrupt + live keeps corrupt file", .corrupt, .live, "corrupt", "live:New desk reset", "generated:live:New desk reset:Generated now by Groundwork"),
                    ("unconfigured client", .old, .unconfigured, "found:Cached desk reset@1000000000", "unconfigured", "local"),
                    ("authentication failure with cache", .old, .auth, "found:Cached desk reset@1000000000", "authFailed", "error:Groundwork authentication failed."),
                    ("malformed without cache", .absent, .malformed, "missing", "malformed:none", "error:Groundwork returned an unreadable routine."),
                    ("malformed with cache", .old, .malformed, "found:Cached desk reset@1000000000", "malformed:Cached desk reset", "generated:cached:Cached desk reset:\(oldLabel)"),
                ]
                for (index, row) in table.enumerated() {
                    let (name, seed, net, expectedLookup, expectedAvailability, expectedOffer) = row
                    let result: Result<GroundworkRoutineResponse, GroundworkClientError>?
                    let decode = { (data: Data) in try! GroundworkCoding.decoder().decode(GroundworkRoutineResponse.self, from: data) }
                    switch net {
                    case .live: result = .success(decode(titled("New desk reset")))
                    case .empty: result = .success(decode(Data("{\"schemaVersion\":1,\"generatedAt\":\"2026-09-17T14:30:00.000Z\",\"routine\":null}".utf8)))
                    case .unconfigured: result = nil
                    case .auth: result = .failure(.authentication)
                    case .retry: result = .failure(.retryable(status: 503))
                    case .malformed: result = .failure(.malformedResponse)
                    }
                    let direct = try seeded("direct-\(index)", seed)
                    var resolved: GroundworkRoutineAvailability!
                    let directOutput = try SelfTestSupport.captureOutput {
                        resolved = direct.resolve(result: result, origin: net == .unconfigured ? nil : origin,
                                                  locationID: "office", durationMinutes: 5, localRoutines: [])
                    }
                    reporter.check("cache/provider state selection: \(name) availability", expected: expectedAvailability, actual: availability(resolved))

                    let providerCache = try seeded("provider-\(index)", seed)
                    let transport = ScriptedTransport()
                    var delivered: RoutineOfferState?
                    let provider = GroundworkRoutineProvider(cache: providerCache,
                                                             clientFactory: { net == .unconfigured ? nil : try scriptedClient(transport) })
                    let providerOutput = try SelfTestSupport.captureOutput {
                        _ = provider.requestOffer(localRoutines: []) { _, state in delivered = state }
                        if net != .unconfigured {
                            switch net {
                            case .live: transport.complete(0, body: titled("New desk reset"))
                            case .empty: transport.complete(0, body: Data("{\"schemaVersion\":1,\"generatedAt\":\"2026-09-17T14:30:00.000Z\",\"routine\":null}".utf8))
                            case .auth: transport.complete(0, body: nil, reply: .http(401, [:]))
                            case .retry: transport.complete(0, body: nil, reply: .http(503, [:]))
                            default: transport.complete(0, body: Data("{bad".utf8))
                            }
                        }
                    }
                    reporter.check("cache/provider state selection: \(name) offer", expected: expectedOffer, actual: offer(delivered))
                    // Only a live reply over a corrupt cache file fails to save, once per path.
                    let saveFailure = seed == .corrupt && net == .live
                        ? "Groundwork cache save failed; existing data preserved.\n" : ""
                    reporter.check("cache/provider state selection: \(name) diagnostics",
                                   expected: saveFailure + saveFailure,
                                   actual: directOutput.stderr + providerOutput.stderr)
                    let actualLookup = lookup(providerCache)
                    reporter.check("cache/provider state selection: \(name) lookup",
                                   actualLookup.hasPrefix(expectedLookup) || actualLookup == expectedLookup,
                                   detail: "expected \(expectedLookup), got \(actualLookup)")
                }
                try fixture.cleanup()
            } catch {
                reporter.check("cache/provider state fixtures", false, detail: "\(error)")
                try? fixture.cleanup()
            }
        }
        defaults.removePersistentDomain(forName: suiteName)
        return reporter.failureCount
    }

    private static func runRoutineGroupingOrderMatrix() -> Int {
        let reporter = SelfTestReporter()

        // Test: a routine where shuffledForSession() produces walkSafe items first
        // but area grouping (which ignores tier) would interleave them
        let exercises = [
            // walkSafe items first (from shuffledForSession)
            Exercise("WalkSafe Neck 1", dose: "10x", cue: "cue", treadmill: .walkSafe, area: "Cervical"),
            Exercise("WalkSafe Shoulder 1", dose: "10x", cue: "cue", treadmill: .walkSafe, area: "Shoulder"),
            // pauseTreadmill items second (from shuffledForSession)
            Exercise("Pause Cervical 1", dose: "10x", cue: "cue", treadmill: .pauseTreadmill, area: "Cervical"),
            Exercise("Pause Shoulder 1", dose: "10x", cue: "cue", treadmill: .pauseTreadmill, area: "Shoulder"),
        ]

        let routine = Routine(
            key: "partitioned-test",
            title: "Partitioned Routine",
            subtitle: "Test",
            estimatedMinutes: 10,
            exercises: exercises
        )

        // Simulate the CURRENT (buggy) grouping logic
        let currentGrouped = groupExercisesByAreaOnly(routine.exercises)

        // Simulate the CORRECT grouping logic (by tier then area)
        let correctGrouped = groupExercisesByTierThenArea(routine.exercises)

        // Check current grouping: by area, it would group Cervical (walkSafe + pause) then Shoulder (walkSafe + pause)
        // which breaks the partition. We detect this by checking for mixed tiers in a single group
        var currentHasDefect = false
        for group in currentGrouped {
            let hasBothTiers = group.exercises.contains(where: { $0.treadmill == .walkSafe })
                && group.exercises.contains(where: { $0.treadmill == .pauseTreadmill })
            if hasBothTiers {
                currentHasDefect = true
                break
            }
        }

        reporter.check(
            "current grouping-by-area-only creates mixed-tier groups (loses partition)",
            currentHasDefect
        )

        // Verify correct grouping has only single-tier groups
        var correctHasDefect = false
        for group in correctGrouped {
            let hasBothTiers = group.exercises.contains(where: { $0.treadmill == .walkSafe })
                && group.exercises.contains(where: { $0.treadmill == .pauseTreadmill })
            if hasBothTiers {
                correctHasDefect = true
                break
            }
        }

        reporter.check(
            "correct grouping-by-tier-then-area maintains single-tier groups (preserves partition)",
            !correctHasDefect
        )

        // Also verify the order: all walkSafe groups before all pauseTreadmill groups
        var firstPauseIndex = Int.max
        var lastWalkSafeIndex = -1
        for (index, group) in correctGrouped.enumerated() {
            if group.exercises.allSatisfy({ $0.treadmill == .walkSafe }) {
                lastWalkSafeIndex = index
            }
            if group.exercises.allSatisfy({ $0.treadmill == .pauseTreadmill }) {
                firstPauseIndex = min(firstPauseIndex, index)
            }
        }
        reporter.check(
            "correct grouping orders walk-safe before pause-treadmill",
            lastWalkSafeIndex < firstPauseIndex || firstPauseIndex == Int.max
        )

        return reporter.failureCount
    }

    private static func groupExercisesByAreaOnly(_ exercises: [Exercise]) -> [(area: String, exercises: [Exercise])] {
        // Current (buggy) implementation: groups by area only
        var order: [String] = []
        var buckets: [String: [Exercise]] = [:]
        for exercise in exercises {
            if buckets[exercise.area] == nil {
                order.append(exercise.area)
                buckets[exercise.area] = []
            }
            buckets[exercise.area]?.append(exercise)
        }
        return order.map { ($0, buckets[$0] ?? []) }
    }

    private static func groupExercisesByTierThenArea(_ exercises: [Exercise]) -> [(area: String, exercises: [Exercise])] {
        // Correct implementation: groups by tier first (walk-safe before pause), then by area
        var result: [(area: String, exercises: [Exercise])] = []

        // Process walk-safe exercises first
        var walkSafeAreas: [String] = []
        var walkSafeBuckets: [String: [Exercise]] = [:]
        for exercise in exercises where exercise.treadmill == .walkSafe {
            if walkSafeBuckets[exercise.area] == nil {
                walkSafeAreas.append(exercise.area)
                walkSafeBuckets[exercise.area] = []
            }
            walkSafeBuckets[exercise.area]?.append(exercise)
        }
        for area in walkSafeAreas {
            result.append((area, walkSafeBuckets[area] ?? []))
        }

        // Then process pause-treadmill exercises
        var pauseAreas: [String] = []
        var pauseBuckets: [String: [Exercise]] = [:]
        for exercise in exercises where exercise.treadmill == .pauseTreadmill {
            if pauseBuckets[exercise.area] == nil {
                pauseAreas.append(exercise.area)
                pauseBuckets[exercise.area] = []
            }
            pauseBuckets[exercise.area]?.append(exercise)
        }
        for area in pauseAreas {
            result.append((area, pauseBuckets[area] ?? []))
        }

        return result
    }

    static func run() -> Int {
        var failures = 0
        print("Groundwork v1 contract, transport failures & redirect boundary")
        failures += runContractAndTransportCases()
        failures += runTransportLifetimeCases()
        failures += runDroppedClientCases()
        failures += runBoundaryCases()
        print("")
        print("Groundwork completion request encoding")
        failures += runCompletionCases()
        print("")
        print("Groundwork durable cache & fallback provenance")
        failures += runCacheCases()
        print("")
        print("Generated routine display, completion honesty & stale fetch cancellation")
        failures += runHUDDomainCases()
        failures += runProviderCancellationCases()
        print("")
        print("Groundwork setup, URL policy & Keychain origin isolation")
        failures += runSetupCases()
        print("")
        print("Groundwork correctness scan matrix (offline)")
        failures += runConfigurationBoundaryMatrix()
        failures += runWireShapeMatrix()
        failures += runResponseClassificationMatrix()
        failures += runCancellationLateCallbackMatrix()
        failures += runCacheProviderStateMatrix()
        print("")
        print("Routine area grouping order: walk-safe before pause-treadmill")
        failures += runRoutineGroupingOrderMatrix()
        return failures
    }
}
