import Foundation
import CryptoKit

// Minimal RFC 6455 WebSocket codec for the server side. We only ever SEND
// unmasked text frames (event/snapshot) and must handle incoming client control
// frames (close, ping). Hand-rolled so the Helper needs no third-party package
// (Network.framework has no built-in server-side WS framing we can reuse here).
enum WebSocketProtocol {
    static let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    /// `Sec-WebSocket-Accept` = base64(SHA1(key + GUID)). RFC 6455 §4.2.2.
    static func acceptKey(_ key: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data((key + guid).utf8))
        return Data(digest).base64EncodedString()
    }

    enum Opcode: UInt8 {
        case continuation = 0x0, text = 0x1, binary = 0x2, close = 0x8, ping = 0x9, pong = 0xA
    }

    struct Frame: Equatable {
        let opcode: Opcode
        let payload: Data
    }

    /// Encode a single unmasked (server→client) frame.
    static func encode(opcode: Opcode, payload: Data) -> Data {
        var out = Data([0x80 | opcode.rawValue])   // FIN + opcode
        let len = payload.count
        if len <= 125 {
            out.append(UInt8(len))
        } else if len <= 0xFFFF {
            out.append(126)
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
        } else {
            out.append(127)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((len >> shift) & 0xFF))
            }
        }
        out.append(payload)
        return out
    }

    static func encodeText(_ string: String) -> Data { encode(opcode: .text, payload: Data(string.utf8)) }

    /// Extract all complete frames from `buffer`, consuming them; any trailing
    /// partial frame stays in `buffer` for the next read. Unmasks client payloads.
    static func decodeFrames(_ buffer: inout Data) -> [Frame] {
        var frames: [Frame] = []
        let bytes = [UInt8](buffer)
        var consumed = 0

        while bytes.count - consumed >= 2 {
            let b0 = bytes[consumed], b1 = bytes[consumed + 1]
            let masked = (b1 & 0x80) != 0
            var len = Int(b1 & 0x7F)
            var idx = consumed + 2

            if len == 126 {
                guard bytes.count >= idx + 2 else { break }
                len = (Int(bytes[idx]) << 8) | Int(bytes[idx + 1]); idx += 2
            } else if len == 127 {
                guard bytes.count >= idx + 8 else { break }
                len = 0
                for i in idx..<idx + 8 { len = (len << 8) | Int(bytes[i]) }
                idx += 8
            }

            var mask: [UInt8] = []
            if masked {
                guard bytes.count >= idx + 4 else { break }
                mask = Array(bytes[idx..<idx + 4]); idx += 4
            }
            guard bytes.count >= idx + len else { break }

            var payload = Array(bytes[idx..<idx + len])
            if masked { for i in 0..<payload.count { payload[i] ^= mask[i % 4] } }
            frames.append(Frame(opcode: Opcode(rawValue: b0 & 0x0F) ?? .binary, payload: Data(payload)))
            consumed = idx + len
        }

        if consumed > 0 { buffer.removeSubrange(0..<consumed) }
        return frames
    }
}
