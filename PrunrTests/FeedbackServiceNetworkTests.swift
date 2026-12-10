import XCTest
@testable import Prunr

/// Network path of `FeedbackService.send`. The service calls `URLSession.shared`
/// (no injection point), but the shared session honours globally registered
/// `URLProtocol` classes, so a stub intercepts the request without app changes.
final class FeedbackServiceNetworkTests: XCTestCase {

    private final class StubProtocol: URLProtocol {
        typealias Handler = (URLRequest, Data?) throws -> (HTTPURLResponse, Data)
        nonisolated(unsafe) static var handler: Handler?
        nonisolated(unsafe) static var captured: [(request: URLRequest, body: Data?)] = []

        override class func canInit(with request: URLRequest) -> Bool {
            request.url?.host == FeedbackService.endpoint.host
        }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let body = Self.readBody(request)
            Self.captured.append((request, body))
            do {
                guard let handler = Self.handler else { throw URLError(.unknown) }
                let (response, data) = try handler(request, body)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
        override func stopLoading() {}

        /// URLSession hands protocols the body as a stream, not `httpBody`.
        private static func readBody(_ request: URLRequest) -> Data? {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return nil }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            return data
        }
    }

    override func setUp() {
        super.setUp()
        StubProtocol.handler = nil
        StubProtocol.captured = []
        URLProtocol.registerClass(StubProtocol.self)
    }

    override func tearDown() {
        URLProtocol.unregisterClass(StubProtocol.self)
        StubProtocol.handler = nil
        super.tearDown()
    }

    private func respond(_ status: Int, _ body: String = "") -> StubProtocol.Handler {
        { request, _ in
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (response, Data(body.utf8))
        }
    }

    func testSendPostsJSONWithTokenAndPayload() async throws {
        StubProtocol.handler = respond(200, "{\"ok\":true}")
        let diagnostics = Data("synthetic diagnostics".utf8)

        try await FeedbackService.send(message: "hello", email: "tester@example.invalid", diagnostics: diagnostics)

        XCTAssertEqual(StubProtocol.captured.count, 1)
        let sent = try XCTUnwrap(StubProtocol.captured.first)
        XCTAssertEqual(sent.request.httpMethod, "POST")
        XCTAssertEqual(sent.request.url, FeedbackService.endpoint)
        XCTAssertEqual(sent.request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(sent.request.timeoutInterval, 30)

        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(sent.body)) as? [String: Any]
        )
        XCTAssertEqual(json["token"] as? String, FeedbackService.sharedToken)
        XCTAssertEqual(json["message"] as? String, "hello")
        XCTAssertEqual(json["email"] as? String, "tester@example.invalid")
        XCTAssertEqual(json["diagnosticsBase64"] as? String, diagnostics.base64EncodedString())
        XCTAssertEqual(json["installId"] as? String, FeedbackService.installID)
        XCTAssertFalse((json["appVersion"] as? String ?? "").isEmpty)
        XCTAssertFalse((json["macOSVersion"] as? String ?? "").isEmpty)
        XCTAssertEqual(
            Set(json.keys),
            ["token", "message", "email", "diagnosticsBase64", "appVersion", "macOSVersion", "installId"]
        )
    }

    func testEmptyEmailIsOmittedFromPayload() async throws {
        StubProtocol.handler = respond(200)
        try await FeedbackService.send(message: "m", email: "", diagnostics: Data())
        let body = try XCTUnwrap(StubProtocol.captured.first?.body)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(json["email"])
        XCTAssertEqual(json["diagnosticsBase64"] as? String, "")
    }

    func testServerErrorMapsToRejectedWithServerMessage() async {
        StubProtocol.handler = respond(503, "{\"error\":\"Feedback is paused\"}")
        do {
            try await FeedbackService.send(message: "m", email: nil, diagnostics: Data())
            XCTFail("expected rejection")
        } catch FeedbackServiceError.rejected(let message) {
            XCTAssertEqual(message, "Feedback is paused")
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testServerErrorWithoutJSONBodyMapsToGenericRejection() async {
        StubProtocol.handler = respond(503, "<html>Service Unavailable</html>")
        do {
            try await FeedbackService.send(message: "m", email: nil, diagnostics: Data())
            XCTFail("expected rejection")
        } catch FeedbackServiceError.rejected(let message) {
            XCTAssertEqual(message, "Could not send feedback. Please try again later.")
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testClientErrorStatusesAreRejected() async {
        for status in [400, 401, 429, 500] {
            StubProtocol.handler = respond(status, "{\"error\":\"nope \(status)\"}")
            do {
                try await FeedbackService.send(message: "m", email: nil, diagnostics: Data())
                XCTFail("expected rejection for \(status)")
            } catch FeedbackServiceError.rejected(let message) {
                XCTAssertEqual(message, "nope \(status)")
            } catch {
                XCTFail("unexpected error for \(status): \(error)")
            }
        }
    }

    func testOfflineMapsToNetworkUnavailable() async {
        StubProtocol.handler = { _, _ in throw URLError(.notConnectedToInternet) }
        do {
            try await FeedbackService.send(message: "m", email: nil, diagnostics: Data())
            XCTFail("expected networkUnavailable")
        } catch FeedbackServiceError.networkUnavailable {
            // expected
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testTimeoutMapsToNetworkUnavailable() async {
        StubProtocol.handler = { _, _ in throw URLError(.timedOut) }
        do {
            try await FeedbackService.send(message: "m", email: nil, diagnostics: Data())
            XCTFail("expected networkUnavailable")
        } catch FeedbackServiceError.networkUnavailable {
            // expected
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testNonNetworkTransportErrorIsRethrownUnmapped() async {
        StubProtocol.handler = { _, _ in throw URLError(.badServerResponse) }
        do {
            try await FeedbackService.send(message: "m", email: nil, diagnostics: Data())
            XCTFail("expected URLError")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .badServerResponse)
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }
}
