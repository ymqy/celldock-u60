import Foundation

// Test-only stubs so `U60SelfTests` can build the standalone U60 module
// without linking the full USB `ModemService`. Production builds use the real
// `ModemService` (which conforms via `extension ModemService: CellularModemSessionProtocol {}`)
// and the real call-audio monitors.

// MARK: - SMSMessageSendResult (production: ModemService.swift)

enum SMSMessageSendResult {
    case success(String?)
    case failure(String, isDeliveryUncertain: Bool)

    var actionResult: ModemActionResult {
        switch self {
        case let .success(message): return .success(message)
        case let .failure(message, _): return .failure(message)
        }
    }
}

// MARK: - ModemService stub

// Conformance comes from `extension ModemService: CellularModemSessionProtocol
// {}` in U60ModemSession.swift (compiled into this test binary); declaring it
// here as well would be a redundant-conformance error. Mirrors production:
// the real `ModemService` class declaration lists no conformances.
final class ModemService {
    func refresh() {}
    func shutdown(completion: @escaping (Bool) -> Void) { completion(true) }
    func retryCallInitialization(completion: @escaping (ModemActionResult) -> Void) { completion(.success(nil)) }
    func executeAT(_ rawCommand: String, completion: @escaping (ATConsoleExecutionResult) -> Void) {
        completion(ATConsoleExecutionResult(command: rawCommand, output: "", error: nil, elapsedMilliseconds: 0, timestamp: Date()))
    }
    func dial(_ rawNumber: String, completion: @escaping (ModemActionResult) -> Void) { completion(.success(nil)) }
    func answerCall(completion: @escaping (ModemActionResult) -> Void) { completion(.success(nil)) }
    func hangUp(completion: @escaping (ModemActionResult) -> Void) { completion(.success(nil)) }
    func setCallMuted(_ muted: Bool) {}
    func sendDTMF(_ rawTone: String, completion: @escaping (ModemActionResult) -> Void) { completion(.success(nil)) }
    func sendMessage(to destination: String, body: String, completion: @escaping (SMSMessageSendResult) -> Void) {
        completion(.success(nil))
    }
    func deleteMessage(references: [ModemPDUReference], completion: @escaping (ModemActionResult) -> Void) {
        completion(.success(nil))
    }
}

// MARK: - Call audio monitors (production: CallAudioLevelMonitor / CallRecordingCapture)

final class CallAudioLevelMonitor {
    static let shared = CallAudioLevelMonitor()
    func appendUplink(_ pcm: Data) {}
    func appendDownlink(_ pcm: Data) {}
}

final class CallRecordingCapture {
    static let shared = CallRecordingCapture()
    func appendUplink(_ pcm: Data, at timestamp: Date = Date()) {}
    func appendDownlink(_ pcm: Data, at timestamp: Date = Date()) {}
}

// MARK: - URLProtocol mock (U60APIClient HTTP tests)

/// Minimal offline `URLProtocol`: every request is recorded and answered by a
/// swappable handler `(URLRequest) -> (HTTP status, body Data)`. Installed via
/// `URLSessionConfiguration.protocolClasses` and the injectable
/// `U60APIClient(sessionConfiguration:)` initializer.
final class U60MockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let stateLock = NSLock()
    private static var handler: ((URLRequest) -> (Int, Data))?
    private static var requests: [URLRequest] = []

    /// Installs a handler and clears previously recorded requests.
    static func setHandler(_ newHandler: @escaping (URLRequest) -> (Int, Data)) {
        stateLock.lock()
        handler = newHandler
        requests = []
        stateLock.unlock()
    }

    static func clearHandler() {
        stateLock.lock()
        handler = nil
        requests = []
        stateLock.unlock()
    }

    static func recordedRequests() -> [URLRequest] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return requests
    }

    /// Request body whether URLSession delivered it inline or as a stream.
    static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let capacity = 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: capacity)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    private static func record(_ request: URLRequest) {
        stateLock.lock()
        requests.append(request)
        stateLock.unlock()
    }

    private static func respond(to request: URLRequest) -> (Int, Data) {
        stateLock.lock()
        let current = handler
        stateLock.unlock()
        return current?(request) ?? (500, Data(#"{"ok":false,"error":"no mock handler"}"#.utf8))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = self.request
        U60MockURLProtocol.record(request)
        let (status, data) = U60MockURLProtocol.respond(to: request)
        let url = request.url ?? URL(string: "http://u60.mock.localhost/")!
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

extension URLSessionConfiguration {
    /// Ephemeral configuration with `U60MockURLProtocol` installed, matching
    /// the production timeouts. Inject via
    /// `U60APIClient(sessionConfiguration:)`.
    static func u60Mock() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [U60MockURLProtocol.self]
        configuration.timeoutIntervalForRequest = 4.0
        configuration.timeoutIntervalForResource = 4.0
        configuration.waitsForConnectivity = false
        return configuration
    }
}

/// Lock-guarded counters shared between the mock handler (URLSession thread)
/// and the test body (blocked main thread).
final class U60MockCounterState: @unchecked Sendable {
    private let lock = NSLock()
    private var logins = 0
    private var hubs = 0

    func bumpLogin() -> Int {
        lock.lock(); defer { lock.unlock() }
        logins += 1
        return logins
    }

    func bumpHub() -> Int {
        lock.lock(); defer { lock.unlock() }
        hubs += 1
        return hubs
    }

    var loginCount: Int {
        lock.lock(); defer { lock.unlock() }
        return logins
    }

    var hubCount: Int {
        lock.lock(); defer { lock.unlock() }
        return hubs
    }
}
