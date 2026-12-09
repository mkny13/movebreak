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

    static func run() -> Int {
        var failures = 0
        print("Groundwork v1 contract, transport failures & redirect boundary")
        failures += runContractAndTransportCases()
        failures += runTransportLifetimeCases()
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
        return failures
    }
}
