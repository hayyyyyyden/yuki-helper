import XCTest
@testable import YukiEngineKit

final class WebSocketProtocolTests: XCTestCase {
    // Build a masked client→server frame (payload ≤125) for decoder tests.
    private func maskedFrame(opcode: UInt8, _ payload: [UInt8],
                             mask: [UInt8] = [0x01, 0x02, 0x03, 0x04]) -> Data {
        var out: [UInt8] = [0x80 | opcode, 0x80 | UInt8(payload.count)]
        out.append(contentsOf: mask)
        for (i, b) in payload.enumerated() { out.append(b ^ mask[i % 4]) }
        return Data(out)
    }

    func testAcceptKeyMatchesRFC6455Vector() {
        XCTAssertEqual(WebSocketProtocol.acceptKey("dGhlIHNhbXBsZSBub25jZQ=="),
                       "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    }

    func testEncodeTextShort() {
        XCTAssertEqual([UInt8](WebSocketProtocol.encodeText("hi")), [0x81, 0x02, 0x68, 0x69])
    }

    func testEncode126LengthBoundary() {
        let framed = [UInt8](WebSocketProtocol.encode(opcode: .text, payload: Data(repeating: 0x41, count: 126)))
        XCTAssertEqual(Array(framed.prefix(4)), [0x81, 0x7E, 0x00, 0x7E])
        XCTAssertEqual(framed.count, 4 + 126)
    }

    func testEncode16BitLength() {
        let framed = [UInt8](WebSocketProtocol.encode(opcode: .text, payload: Data(repeating: 0x41, count: 65536)))
        XCTAssertEqual(Array(framed.prefix(2)), [0x81, 0x7F])
        XCTAssertEqual(Array(framed[2..<10]), [0, 0, 0, 0, 0, 1, 0, 0])  // 65536 as 8-byte BE
    }

    func testDecodeMaskedClientTextFrame() {
        var buf = maskedFrame(opcode: 0x1, Array("hello".utf8))
        let frames = WebSocketProtocol.decodeFrames(&buf)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0].opcode, .text)
        XCTAssertEqual(frames[0].payload, Data("hello".utf8))
        XCTAssertTrue(buf.isEmpty)
    }

    func testDecodePingOpcode() {
        var buf = maskedFrame(opcode: 0x9, [])
        XCTAssertEqual(WebSocketProtocol.decodeFrames(&buf).first?.opcode, .ping)
    }

    func testDecodePartialFrameLeavesBufferUntouched() {
        var buf = Data(maskedFrame(opcode: 0x1, Array("hello".utf8)).prefix(4))  // header only
        let before = buf
        XCTAssertTrue(WebSocketProtocol.decodeFrames(&buf).isEmpty)
        XCTAssertEqual(buf, before)
    }

    func testDecodeTwoFramesInOneBuffer() {
        var buf = maskedFrame(opcode: 0x1, Array("ab".utf8))
        buf.append(maskedFrame(opcode: 0x1, Array("cd".utf8)))
        let frames = WebSocketProtocol.decodeFrames(&buf)
        XCTAssertEqual(frames.map { $0.payload }, [Data("ab".utf8), Data("cd".utf8)])
        XCTAssertTrue(buf.isEmpty)
    }
}
