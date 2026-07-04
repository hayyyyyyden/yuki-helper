import Foundation

// Minimal HTTP/1.1 request parsing + response building for the Network.framework
// server. Just enough to route GET/POST/DELETE with a JSON body and detect a
// WebSocket upgrade — no chunked transfer, no keep-alive (Connection: close).
struct HTTPRequest {
    let method: String
    let path: String                 // without query
    let query: [String: String]
    let headers: [String: String]    // lowercased keys
    let body: Data

    /// Parse a request from accumulated bytes. Returns nil if not yet complete
    /// (headers not terminated, or body shorter than Content-Length).
    static func parse(_ data: Data) -> HTTPRequest? {
        guard let sep = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let headerText = String(data: data.subdata(in: data.startIndex..<sep.lowerBound), encoding: .utf8)
        else { return nil }

        let lines = headerText.components(separatedBy: "\r\n")
        let requestLine = lines.first?.split(separator: " ") ?? []
        guard requestLine.count >= 2 else { return nil }
        let method = String(requestLine[0])
        let rawPath = String(requestLine[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }

        let contentLength = headers["content-length"].flatMap { Int($0) } ?? 0
        let bodyStart = sep.upperBound
        guard data.distance(from: bodyStart, to: data.endIndex) >= contentLength else { return nil }
        let body = data.subdata(in: bodyStart..<data.index(bodyStart, offsetBy: contentLength))

        let (path, query) = splitPathQuery(rawPath)
        return HTTPRequest(method: method, path: path, query: query, headers: headers, body: body)
    }

    static func splitPathQuery(_ raw: String) -> (String, [String: String]) {
        guard let q = raw.firstIndex(of: "?") else { return (raw, [:]) }
        let path = String(raw[..<q])
        var query: [String: String] = [:]
        for pair in raw[raw.index(after: q)...].split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
            let val = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
            query[key] = val
        }
        return (path, query)
    }

    var isWebSocketUpgrade: Bool { headers["upgrade"]?.lowercased().contains("websocket") ?? false }
    var secWebSocketKey: String? { headers["sec-websocket-key"] }

    /// Device token: `Authorization: Bearer <t>` preferred, `?token=` fallback.
    func token() -> String? {
        if let auth = headers["authorization"], auth.hasPrefix("Bearer ") {
            let t = auth.dropFirst(7).trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { return String(t) }
        }
        if let t = query["token"], !t.isEmpty { return t }
        return nil
    }
}

enum HTTPResponse {
    static func build(status: Int, reason: String, headers: [String: String] = [:], body: Data = Data()) -> Data {
        var all = headers
        all["Content-Length"] = String(body.count)
        if all["Connection"] == nil { all["Connection"] = "close" }
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        for (k, v) in all { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        var out = Data(head.utf8)
        out.append(body)
        return out
    }

    static func json(_ status: Int, _ reason: String, _ obj: Any) -> Data {
        let body = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        return build(status: status, reason: reason, headers: ["Content-Type": "application/json"], body: body)
    }
}
