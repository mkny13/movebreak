import Darwin
import Foundation

enum SelfTestSuiteID: String, CaseIterable {
    case detection
    case security
    case persistence
    case update
    case groundwork
}
struct SelfTestSuite {
    let id: SelfTestSuiteID
    let run: () -> Int
}

final class SelfTestTemporaryDirectory {
    let url: URL
    private var isCleanedUp = false

    init(prefix: String, baseURL: URL = URL(fileURLWithPath: NSTemporaryDirectory())) {
        url = baseURL
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    }

    func create(permissions: Int? = nil) throws {
        let attributes = permissions.map { [FileAttributeKey.posixPermissions: $0] }
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: attributes
        )
    }

    func cleanup(removeItem: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }) throws {
        guard !isCleanedUp else { return }
        guard FileManager.default.fileExists(atPath: url.path) else {
            isCleanedUp = true
            return
        }
        guard chmod(url.path, 0o700) == 0 else {
            throw SelfTestInfrastructureError.posix(operation: "chmod temporary directory", code: errno)
        }
        try removeItem(url)
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw SelfTestInfrastructureError.fixtureCleanupFailed(path: url.path)
        }
        isCleanedUp = true
    }

    deinit {
        // Explicit cleanup is required so failures can be reported by the owning test. This
        // last-resort path prevents an unexpected early return from leaking a fixture, while a
        // cleanup error still fails closed instead of disappearing.
        do {
            try cleanup()
        } catch {
            fputs("self-test fixture cleanup failed: \(error)\n", stderr)
            abort()
        }
    }
}

enum SelfTestInfrastructureError: Error, CustomStringConvertible {
    case posix(operation: String, code: Int32)
    case fixtureCleanupFailed(path: String)
    case invalidUTF8(stream: String)

    var description: String {
        switch self {
        case .posix(let operation, let code):
            return "\(operation) failed: \(String(cString: strerror(code))) (errno \(code))"
        case .fixtureCleanupFailed(let path):
            return "temporary fixture still exists after cleanup: \(path)"
        case .invalidUTF8(let stream):
            return "captured \(stream) was not valid UTF-8"
        }
    }
}

final class SelfTestReporter {
    private static let caseCountLock = NSLock()
    private static var recordedCaseCount = 0

    private(set) var failureCount = 0

    static func caseCountSnapshot() -> Int {
        caseCountLock.withLock { recordedCaseCount }
    }

    func check(_ name: String, _ passed: Bool, detail: String = "") {
        record(name, passed: passed, details: detail.isEmpty ? [] : [detail])
    }

    func check(_ name: String, passed: Bool, detail: String = "") {
        check(name, passed, detail: detail)
    }

    func check<T: Equatable>(_ name: String, expected: T, actual: T) {
        check(name, expected == actual, detail: "expected \(expected), got \(actual)")
    }

    func record(
        _ name: String,
        passed: Bool,
        details: [String] = [],
        alwaysShowDetails: Bool = false
    ) {
        SelfTestReporter.caseCountLock.withLock {
            SelfTestReporter.recordedCaseCount += 1
        }
        if !passed { failureCount += 1 }
        print("\(passed ? "✓" : "✗ FAIL")  \(name)")
        if !passed || alwaysShowDetails {
            details.forEach { print("      \($0)") }
        }
    }
}

/// POSIX seams for `SelfTestSupport.captureOutput`; self-tests replace individual operations to
/// inject deterministic failures while production-style callers use `.system`.
struct SelfTestCaptureOperations {
    var makePipe: (UnsafeMutablePointer<Int32>) -> Int32
    var duplicate: (Int32) -> Int32
    var duplicate2: (Int32, Int32) -> Int32
    var read: (Int32, UnsafeMutableRawPointer, Int) -> Int

    static let system = SelfTestCaptureOperations(
        makePipe: { Darwin.pipe($0) },
        duplicate: { Darwin.dup($0) },
        duplicate2: { Darwin.dup2($0, $1) },
        read: { Darwin.read($0, $1, $2) }
    )
}

/// Sole owner of one descriptor. `close()` is idempotent so an early hand-off close and the
/// owner's scope-exit close cannot double-close a reused descriptor number.
final class SelfTestOwnedDescriptor {
    private(set) var raw: Int32

    init(_ raw: Int32) {
        self.raw = raw
    }

    func close() {
        guard raw >= 0 else { return }
        Darwin.close(raw)
        raw = -1
    }
}

struct SelfTestCapturePipe {
    let read: SelfTestOwnedDescriptor
    let write: SelfTestOwnedDescriptor

    init(stream: String, operations: SelfTestCaptureOperations) throws {
        var descriptors: [Int32] = [-1, -1]
        let result = descriptors.withUnsafeMutableBufferPointer { operations.makePipe($0.baseAddress!) }
        guard result == 0 else {
            throw SelfTestInfrastructureError.posix(operation: "create \(stream) capture pipe", code: errno)
        }
        read = SelfTestOwnedDescriptor(descriptors[0])
        write = SelfTestOwnedDescriptor(descriptors[1])
    }

    func close() {
        read.close()
        write.close()
    }
}

enum SelfTestSupport {
    static func withStandardInput<T>(from descriptor: Int32, perform: () throws -> T) throws -> T {
        let savedInput = dup(STDIN_FILENO)
        guard savedInput >= 0 else {
            throw SelfTestInfrastructureError.posix(operation: "duplicate stdin", code: errno)
        }
        guard dup2(descriptor, STDIN_FILENO) >= 0 else {
            let code = errno
            close(savedInput)
            throw SelfTestInfrastructureError.posix(operation: "redirect stdin", code: code)
        }
        let result: Result<T, Error>
        do {
            result = .success(try perform())
        } catch {
            result = .failure(error)
        }
        guard dup2(savedInput, STDIN_FILENO) >= 0 else {
            let code = errno
            close(savedInput)
            throw SelfTestInfrastructureError.posix(operation: "restore stdin", code: code)
        }
        close(savedInput)
        return try result.get()
    }

    static func captureOutput(
        operations: SelfTestCaptureOperations = .system,
        block: () throws -> Void
    ) throws -> (stdout: String, stderr: String) {
        // Each pipe endpoint and saved standard descriptor has exactly one owner whose
        // lexical `defer` is its only cleanup path, whichever step below exits early.
        let outPipe = try SelfTestCapturePipe(stream: "stdout", operations: operations)
        defer { outPipe.close() }
        let errPipe = try SelfTestCapturePipe(stream: "stderr", operations: operations)
        defer { errPipe.close() }
        let savedOut = try duplicateStandardDescriptor(STDOUT_FILENO, stream: "stdout", operations: operations)
        defer { savedOut.close() }
        let savedErr = try duplicateStandardDescriptor(STDERR_FILENO, stream: "stderr", operations: operations)
        defer { savedErr.close() }

        fflush(stdout)
        fflush(stderr)
        let primaryError: Error?
        do {
            try redirect(STDOUT_FILENO, to: outPipe.write, stream: "stdout", operations: operations)
            try redirect(STDERR_FILENO, to: errPipe.write, stream: "stderr", operations: operations)
            // The standard descriptors now hold the write ends; closing these lets reads reach EOF.
            outPipe.write.close()
            errPipe.write.close()
            try block()
            primaryError = nil
        } catch {
            primaryError = error
        }
        fflush(stdout)
        fflush(stderr)

        let restoreOutError = restore(STDOUT_FILENO, from: savedOut, stream: "stdout", operations: operations)
        let restoreErrError = restore(STDERR_FILENO, from: savedErr, stream: "stderr", operations: operations)
        if let primaryError { throw primaryError }
        if let restoreError = restoreOutError ?? restoreErrError { throw restoreError }

        let capturedOut = try readCaptured(outPipe.read, stream: "stdout", operations: operations)
        let capturedErr = try readCaptured(errPipe.read, stream: "stderr", operations: operations)
        return (capturedOut, capturedErr)
    }

    private static func duplicateStandardDescriptor(
        _ descriptor: Int32,
        stream: String,
        operations: SelfTestCaptureOperations
    ) throws -> SelfTestOwnedDescriptor {
        let duplicate = operations.duplicate(descriptor)
        guard duplicate >= 0 else {
            throw SelfTestInfrastructureError.posix(operation: "duplicate \(stream)", code: errno)
        }
        return SelfTestOwnedDescriptor(duplicate)
    }

    private static func redirect(
        _ standardDescriptor: Int32,
        to target: SelfTestOwnedDescriptor,
        stream: String,
        operations: SelfTestCaptureOperations
    ) throws {
        guard operations.duplicate2(target.raw, standardDescriptor) >= 0 else {
            throw SelfTestInfrastructureError.posix(operation: "redirect \(stream)", code: errno)
        }
    }

    private static func restore(
        _ standardDescriptor: Int32,
        from saved: SelfTestOwnedDescriptor,
        stream: String,
        operations: SelfTestCaptureOperations
    ) -> SelfTestInfrastructureError? {
        guard operations.duplicate2(saved.raw, standardDescriptor) >= 0 else {
            return .posix(operation: "restore \(stream)", code: errno)
        }
        return nil
    }

    private static func readCaptured(
        _ descriptor: SelfTestOwnedDescriptor,
        stream: String,
        operations: SelfTestCaptureOperations
    ) throws -> String {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes {
                operations.read(descriptor.raw, $0.baseAddress!, $0.count)
            }
            if count > 0 {
                data.append(buffer, count: count)
            } else if count < 0 && errno == EINTR {
                continue
            } else if count < 0 {
                throw SelfTestInfrastructureError.posix(operation: "read captured \(stream)", code: errno)
            } else {
                break
            }
        }
        guard let value = String(data: data, encoding: .utf8) else {
            throw SelfTestInfrastructureError.invalidUTF8(stream: stream)
        }
        return value
    }

    static func posixMode(at path: String) -> Int? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let permissions = attributes[.posixPermissions] as? NSNumber else {
            return nil
        }
        return permissions.intValue
    }

    static func openFileDescriptorCount() -> Int {
        (0..<getdtablesize()).reduce(into: 0) { count, descriptor in
            errno = 0
            if fcntl(descriptor, F_GETFD) != -1 || errno != EBADF {
                count += 1
            }
        }
    }
}
