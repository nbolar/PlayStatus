import Foundation
import XCTest

private class APIStub: URLProtocol, @unchecked Sendable {
    static var handle: (APIStub) -> Void = { _ in XCTFail("Unexpected Last.fm request") }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.handle(self) }
    override func stopLoading() {}

    func reply(_ status: Int = 200, _ body: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class ManualRouteStub: APIStub, @unchecked Sendable {}
private final class SystemRouteStub: APIStub, @unchecked Sendable {}

final class LastFMTests: XCTestCase {
    private var store: LastFMProxyStore!
    private var directory: URL!
    private var suite: String!
    private let sessionKey = UUID().uuidString

    override func setUpWithError() throws {
        suite = "PlayStatus.LastFMTests." + UUID().uuidString
        store = LastFMProxyStore(defaults: UserDefaults(suiteName: suite)!, keychainService: suite)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        store.defaults.removePersistentDomain(forName: suite)
        KeychainStore.delete(service: suite, account: "credentials")
        try FileManager.default.removeItem(at: directory)
        APIStub.handle = { _ in XCTFail("Unexpected Last.fm request") }
    }

    private func makeClient() -> LastFMClient {
        LastFMClient(proxyStore: store, apiKey: UUID().uuidString, sharedSecret: UUID().uuidString) { configuration in
            configuration.protocolClasses = configuration.proxyConfigurations.isEmpty ? [SystemRouteStub.self] : [ManualRouteStub.self]
            return URLSession(configuration: configuration)
        }
    }

    private var manual: LastFMProxySettings {
        LastFMProxySettings(mode: .socks5, host: "proxy.example", port: "1080")
    }

    private func play(_ timestamp: Int = 1_700_000_000) throws -> ScrobbleSubmission {
        let data = try JSONSerialization.data(withJSONObject: [
            "id": UUID().uuidString, "artist": "Fixture", "track": "Fixture", "albumArtist": "", "album": "",
            "durationSeconds": 60, "timestamp": timestamp
        ])
        return try JSONDecoder().decode(ScrobbleSubmission.self, from: data)
    }

    private func persisted() throws -> [ScrobbleSubmission] {
        try JSONDecoder().decode([ScrobbleSubmission].self, from: Data(contentsOf: directory.appendingPathComponent("pending.json")))
    }

    private func receipt(_ accepted: Int, _ ignored: Int = 0) -> String {
        #"{"scrobbles":{"@attr":{"accepted":"\#(accepted)","ignored":"\#(ignored)"}}}"#
    }

    func testProxyValidation() throws {
        for host in ["proxy.example.", "localhost", "127.0.0.1", "::1", "[2001:db8::1]"] {
            let normalized = try LastFMProxySettings(mode: .socks5, host: host, port: " 01080 ").validated()
            XCTAssertEqual(normalized.port, "1080")
            XCTAssertFalse(normalized.host.contains("["))
        }
        for host in ["", "[localhost]", "https://proxy", "u@host", "127.0.0.999", "a..b", "-host", "a b", "host:80", "proxy/path"] {
            XCTAssertThrowsError(try LastFMProxySettings(mode: .socks5, host: host, port: "80").validated(), host)
        }
        for port in ["", "0", "65536", "-1", "+10", "1.0"] {
            XCTAssertThrowsError(try LastFMProxySettings(mode: .httpCONNECT, host: "::1", port: port).validated())
        }
        var settings = manual
        settings.password = " " + UUID().uuidString + " "
        XCTAssertThrowsError(try settings.validated())
        settings.username = UUID().uuidString
        XCTAssertTrue(try settings.validated().password == settings.password)
        settings.username = String(repeating: "é", count: 128)
        XCTAssertThrowsError(try settings.validated())
        settings.mode = .httpCONNECT
        settings.username = "two:parts"
        XCTAssertThrowsError(try settings.validated())
        XCTAssertEqual(try LastFMProxySettings().configuration().proxyConfigurations.count, 0)
        XCTAssertFalse(try XCTUnwrap(manual.configuration().proxyConfigurations.first).allowFailover)
    }

    func testKeychainRestoreAndMissingCredentialsFailClosed() async throws {
        var settings = manual
        settings.username = UUID().uuidString
        settings.password = UUID().uuidString
        try store.save(settings)
        let prefs = try XCTUnwrap(store.defaults.data(forKey: LastFMProxyStore.preference))
        XCTAssertNil(prefs.range(of: Data(settings.username.utf8)))
        XCTAssertNil(prefs.range(of: Data(settings.password.utf8)))
        XCTAssertTrue(try store.load() == settings)
        XCTAssertTrue(KeychainStore.delete(service: suite, account: "credentials"))

        let client = makeClient()
        do {
            _ = try await client.requestToken()
            XCTFail("A missing credential must pause the client")
        } catch let error as LastFMError {
            XCTAssertTrue(error.isTransient)
        }
        _ = try await client.applyProxy(LastFMProxySettings())
        XCTAssertEqual(try store.load().mode, .system)

        store.defaults.set(Data([0]), forKey: LastFMProxyStore.preference)
        XCTAssertThrowsError(try store.load())
        guard case .failure = await makeClient().proxySettings else { return XCTFail("Malformed preferences must pause Last.fm") }
    }

    func testFailedKeychainWriteKeepsActiveRouteAndPreferences() async throws {
        try store.save(manual)
        store.writeCredential = { _, _, _ in false }
        let client = makeClient()
        var draft = LastFMProxySettings(mode: .httpCONNECT, host: "other.example", port: "8080")
        draft.username = UUID().uuidString
        draft.password = UUID().uuidString
        do {
            _ = try await client.applyProxy(draft)
            XCTFail("Apply must surface a Keychain write failure")
        } catch is LastFMProxyError {}
        XCTAssertEqual(try store.load(), manual)
        let active = try await client.proxySettings.get()
        XCTAssertTrue(active == manual)
    }

    func testFirstRequestAllAPIMethodsAndUnsavedProbe() async throws {
        try store.save(manual)
        let client = makeClient()
        let submission = try play()
        let calls = expectation(description: "Four API calls, independent probe, then active route again")
        calls.expectedFulfillmentCount = 6
        APIStub.handle = { request in
            defer { calls.fulfill() }
            let query = URLComponents(url: request.request.url!, resolvingAgainstBaseURL: false)?.queryItems
            let method = query?.first(where: { $0.name == "method" })?.value
            if method == "auth.getToken", query?.contains(where: { $0.name == "api_key" }) == false {
                XCTAssertTrue(request is SystemRouteStub)
                XCTAssertEqual(Set(query?.map(\.name) ?? []), ["method", "format"])
                XCTAssertEqual(request.request.httpMethod, "GET")
                request.reply(403, #"{"error":10,"message":"Invalid API key"}"#)
            } else {
                XCTAssertTrue(request is ManualRouteStub)
                switch method {
                case "auth.getToken": request.reply(200, #"{"token":"fixture"}"#)
                case "auth.getSession": request.reply(200, #"{"session":{"key":"fixture","name":"fixture"}}"#)
                default:
                    XCTAssertEqual(request.request.httpMethod, "POST")
                    request.reply(200, self.receipt(1))
                }
            }
        }
        let token = try await client.requestToken()
        let session = try await client.session(forToken: token)
        try await client.updateNowPlaying(submission, sessionKey: session.key)
        let accepted = try await client.scrobble([submission], sessionKey: session.key)
        XCTAssertEqual(accepted, 1)
        try await client.testProxy(LastFMProxySettings())
        _ = try await client.requestToken()
        await fulfillment(of: [calls], timeout: 3)
        XCTAssertEqual(try store.load(), manual)
    }

    func testUnconfirmedPOSTRetainsOriginalBatchThroughRestart() async throws {
        let submission = try play()
        let client = makeClient()
        let queue = ScrobbleQueue(rootURL: directory)
        await queue.enqueue(submission)
        let responses = [
            (403, #"{"error":9,"message":"Forbidden"}"#), (407, #"{"error":9}"#),
            (429, "{}"), (503, "<html/>"), (200, "<html/>"), (200, "{}"), (200, self.receipt(0)),
            (200, #"{"scrobbles":{"@attr":{"accepted":true,"ignored":0}}}"#)
        ]
        for (status, body) in responses {
            let once = expectation(description: "One POST")
            APIStub.handle = { stub in
                XCTAssertEqual(stub.request.httpMethod, "POST")
                once.fulfill()
                stub.reply(status, body)
            }
            await queue.clearBackoff()
            let outcome = await queue.flush(sessionKey: sessionKey, client: client)
            guard case .failed(.transient, accepted: 0) = outcome else { return XCTFail("Unconfirmed batch, HTTP \(status)") }
            if status == 429 { _ = try await client.applyProxy(manual) }
            let next = await queue.flush(sessionKey: sessionKey, client: client)
            XCTAssertEqual(next, .waiting)
            await fulfillment(of: [once], timeout: 2)
            XCTAssertEqual(try persisted(), [submission])
        }
        for code in [URLError.timedOut, .serverCertificateUntrusted, .cannotConnectToHost] {
            APIStub.handle = { $0.client?.urlProtocol($0, didFailWithError: URLError(code)) }
            await queue.clearBackoff()
            let result = await queue.flush(sessionKey: sessionKey, client: client)
            guard case .failed(.transient, accepted: 0) = result else { return XCTFail("Transport error") }
            XCTAssertEqual(try persisted(), [submission])
        }
        let restored = ScrobbleQueue(rootURL: directory)
        let count = await restored.pendingCount()
        XCTAssertEqual(count, 1)
        APIStub.handle = { $0.reply(200, self.receipt(1)) }
        let outcome = await restored.flush(sessionKey: sessionKey, client: client)
        XCTAssertEqual(outcome, .sent(1))
        XCTAssertEqual(try persisted(), [])
    }

    func testKeylessProbeDistinguishesAPIRefusalsFromProxyAndHTTPFailures() async throws {
        let client = makeClient()
        for code in [6, 10, 13] {
            APIStub.handle = { $0.reply(400, #"{"error":\#(code),"message":"Missing credentials"}"#) }
            try await client.testProxy(manual)
        }
        let cases = [
            (403, #"{"error":11,"message":"Access Denied"}"#, "API error 11 (HTTP 403): Access Denied"),
            (400, "<html/>", "without a recognizable Last.fm API response"),
            (407, #"{"error":10,"message":"Invalid API key"}"#, "proxy requires authentication"),
            (503, #"{"error":6,"message":"Service unavailable"}"#, "API error 6 (HTTP 503)")
        ]
        for (status, body, expected) in cases {
            APIStub.handle = { $0.reply(status, body) }
            do {
                try await client.testProxy(manual)
                XCTFail("Unexpected success for HTTP \\(status)")
            } catch let error as LastFMProxyError {
                XCTAssertTrue(error.message.contains(expected), error.message)
            }
        }
    }

    func testExplicitIgnoredReceiptAndDeniedDiagnostic() async throws {
        let client = makeClient()
        let queue = ScrobbleQueue(rootURL: directory)
        await queue.enqueue(try play())
        APIStub.handle = { $0.reply(200, self.receipt(0, 1)) }
        let outcome = await queue.flush(sessionKey: sessionKey, client: client)
        XCTAssertEqual(outcome, .sent(0))
        XCTAssertEqual(try persisted(), [])
        for status in [403, 407, 200] {
            APIStub.handle = { $0.reply(status, "<html/>") }
            do {
                try await client.testProxy(manual)
                XCTFail("An access page must not pass the connection test")
            } catch is LastFMProxyError {}
        }
    }

    func testApplyDuringPOSTAndConcurrentFlush() async throws {
        try store.save(manual)
        let client = makeClient()
        let queue = ScrobbleQueue(rootURL: directory)
        await queue.enqueue(try play())
        let arrived = expectation(description: "Old route is sending")
        let next = expectation(description: "Remaining batch uses the new route")
        var held: APIStub?
        APIStub.handle = { stub in
            if stub is ManualRouteStub {
                held = stub
                arrived.fulfill()
            } else {
                next.fulfill()
                stub.reply(200, self.receipt(1, 1))
            }
        }
        let original = Task { await queue.flush(sessionKey: sessionKey, client: client) }
        await fulfillment(of: [arrived], timeout: 3)
        _ = try await client.applyProxy(LastFMProxySettings())
        await queue.enqueue(try play(1_700_000_001))
        await queue.enqueue(try play(1_700_000_002))
        let overlapping = await queue.flush(sessionKey: sessionKey, client: client)
        XCTAssertEqual(overlapping, .waiting)
        try XCTUnwrap(held).reply(200, receipt(1))
        let sent = await original.value
        XCTAssertEqual(sent, .sent(2))
        await fulfillment(of: [next], timeout: 3)
        XCTAssertEqual(try persisted(), [])
    }

    func testLateResponseAfterAccountClearCannotAcknowledgeNewQueue() async throws {
        let client = makeClient()
        let queue = ScrobbleQueue(rootURL: directory)
        await queue.enqueue(try play())
        let arrived = expectation(description: "Old account is sending")
        var held: APIStub?
        APIStub.handle = { held = $0; arrived.fulfill() }
        let old = Task { await queue.flush(sessionKey: sessionKey, client: client) }
        await fulfillment(of: [arrived], timeout: 3)
        await queue.clear()
        let next = try play()
        await queue.enqueue(next)
        try XCTUnwrap(held).reply(200, receipt(1))
        let stale = await old.value
        XCTAssertEqual(stale, .idle)
        XCTAssertEqual(try persisted(), [next])
    }

    func testEvictionDuringPOSTAcknowledgesOnlySubmittedIDs() async throws {
        let seeded = try (0..<ScrobbleQueue.maximumPending).map { try play(1_700_000_000 + $0) }
        try JSONEncoder().encode(seeded).write(to: directory.appendingPathComponent("pending.json"))
        let queue = ScrobbleQueue(rootURL: directory)
        let client = makeClient()
        let arrived = expectation(description: "Oldest 50 submitted")
        var held: APIStub?
        APIStub.handle = { held = $0; arrived.fulfill() }
        let flush = Task { await queue.flush(sessionKey: sessionKey, client: client) }
        await fulfillment(of: [arrived], timeout: 3)
        let extra = try play()
        await queue.enqueue(extra)
        APIStub.handle = { $0.reply(407, "<html/>") }
        try XCTUnwrap(held).reply(200, receipt(49, 1))
        let outcome = await flush.value
        guard case .failed(.transient, accepted: 49) = outcome else { return XCTFail("Expected 49 accepted followed by a proxy refusal") }
        XCTAssertEqual(try persisted(), Array(seeded.dropFirst(50)) + [extra])
    }
}
