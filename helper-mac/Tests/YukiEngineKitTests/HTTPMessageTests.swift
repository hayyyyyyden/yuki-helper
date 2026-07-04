import XCTest
@testable import YukiEngineKit

final class HTTPMessageTests: XCTestCase {
    func testParsesSimpleGet() {
        let req = HTTPRequest.parse(Data("GET /health HTTP/1.1\r\nHost: x\r\n\r\n".utf8))!
        XCTAssertEqual(req.method, "GET")
        XCTAssertEqual(req.path, "/health")
        XCTAssertTrue(req.body.isEmpty)
    }

    func testParsesPostWithBodyAndQuery() {
        let body = "{\"hook\":\"Stop\",\"session_id\":\"s1\"}"
        let raw = "POST /hook?type=Stop HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
        let req = HTTPRequest.parse(Data(raw.utf8))!
        XCTAssertEqual(req.method, "POST")
        XCTAssertEqual(req.path, "/hook")
        XCTAssertEqual(req.query["type"], "Stop")
        XCTAssertEqual(String(data: req.body, encoding: .utf8), body)
    }

    func testIncompleteHeadersReturnsNil() {
        XCTAssertNil(HTTPRequest.parse(Data("GET /x HTTP/1.1\r\nHost: y".utf8)))
    }

    func testIncompleteBodyReturnsNil() {
        XCTAssertNil(HTTPRequest.parse(Data("POST /x HTTP/1.1\r\nContent-Length: 100\r\n\r\nshort".utf8)))
    }

    func testHeadersAreCaseInsensitive() {
        let req = HTTPRequest.parse(Data("GET / HTTP/1.1\r\nAUTHORIZATION: Bearer abc\r\n\r\n".utf8))!
        XCTAssertEqual(req.headers["authorization"], "Bearer abc")
    }

    func testDetectsWebSocketUpgrade() {
        let req = HTTPRequest.parse(Data("GET / HTTP/1.1\r\nUpgrade: websocket\r\nSec-WebSocket-Key: abc123\r\n\r\n".utf8))!
        XCTAssertTrue(req.isWebSocketUpgrade)
        XCTAssertEqual(req.secWebSocketKey, "abc123")
    }

    func testTokenFromBearerHeader() {
        let req = HTTPRequest.parse(Data("GET / HTTP/1.1\r\nAuthorization: Bearer tok123\r\n\r\n".utf8))!
        XCTAssertEqual(req.token(), "tok123")
    }

    func testTokenFromQueryParam() {
        let req = HTTPRequest.parse(Data("GET /?token=qtok HTTP/1.1\r\n\r\n".utf8))!
        XCTAssertEqual(req.token(), "qtok")
    }

    func testNoTokenReturnsNil() {
        let req = HTTPRequest.parse(Data("GET / HTTP/1.1\r\n\r\n".utf8))!
        XCTAssertNil(req.token())
    }

    func testBuildsJSONResponse() {
        let str = String(data: HTTPResponse.json(200, "OK", ["status": "ok"]), encoding: .utf8)!
        XCTAssertTrue(str.hasPrefix("HTTP/1.1 200 OK\r\n"))
        XCTAssertTrue(str.contains("Content-Type: application/json"))
        XCTAssertTrue(str.contains("Content-Length: "))
        XCTAssertTrue(str.contains("\"status\":\"ok\""))
    }
}
