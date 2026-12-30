import XCTest
@testable import PrivateMusic

/// Local URLProtocol fixtures; no connection to VK or credential material.
final class APICredentialErrorTests: XCTestCase {
    func testMalformedErrorMessageDoesNotHideVKUnauthorized() async {
        let client = makeClient()
        for path in ["/method/users.get", "/method/users.search"] {
            do {
                let _: Int = try await client.post(path: path, form: ["access_token": "fixture"],
                    retryPolicy: .never, responseType: Int.self)
                XCTFail("VK error code 5 must not become success")
            } catch {
                XCTAssertEqual(error as? APIError, .unauthorized)
            }
        }
    }

    func testServerFailureIsNotMistakenForExpiredSession() async {
        let client = makeClient()
        do {
            let _: Int = try await client.post(path: "/method/users.getFollowers",
                form: ["access_token": "fixture"], retryPolicy: .never, responseType: Int.self)
            XCTFail("HTTP 503 must not become success")
        } catch {
            guard let apiError = error as? APIError,
                  case let .server(code, _) = apiError else {
                return XCTFail("HTTP status must stay a server error, got \(error)")
            }
            XCTAssertEqual(code, 503)
        }
    }

    private func makeClient() -> APIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CredentialErrorURLProtocol.self]
        let session = URLSession(configuration: configuration)
        addTeardownBlock { session.invalidateAndCancel() }
        return APIClient(baseURL: URL(string: "https://example.invalid")!, session: session)
    }
}

private final class CredentialErrorURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let status: Int
        let body: String
        switch url.path {
        case "/method/users.get":
            status = 200
            body = #"{"error":{"error_code":5}}"#
        case "/method/users.search":
            status = 200
            body = #"{"error":{"error_code":5,"error_msg":42}}"#
        default:
            status = 503
            body = #"{"error":{"error_code":5,"error_msg":"temporary failure"}}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: status,
            httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
