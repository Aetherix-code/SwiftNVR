import Foundation

// MARK: - Requests and responses

/// A parsed HTTP/1.1 request as received on a HAP connection.
public struct HAPHTTPRequest: Sendable, Equatable {
    public var method: String
    /// Raw request target, for example `/characteristics?id=1.2,1.3`.
    public var target: String
    public var path: String
    /// Raw query string without the leading `?`.
    public var query: String?
    public var version: String
    /// Header fields keyed by lowercased name.
    public var headers: [String: String]
    public var body: Data

    public init(
        method: String,
        target: String,
        version: String = "HTTP/1.1",
        headers: [String: String] = [:],
        body: Data = Data()
    ) {
        self.method = method
        self.target = target
        self.version = version
        var normalized: [String: String] = [:]
        for (name, value) in headers {
            normalized[name.lowercased()] = value
        }
        self.headers = normalized
        self.body = body
        if let mark = target.firstIndex(of: "?") {
            self.path = String(target[..<mark])
            self.query = String(target[target.index(after: mark)...])
        } else {
            self.path = target
            self.query = nil
        }
    }

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    /// Parsed `key=value&...` query parameters (percent-decoded).
    public var queryParameters: [String: String] {
        guard let query, !query.isEmpty else { return [:] }
        var parameters: [String: String] = [:]
        for pair in query.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(parts[0]).removingPercentEncoding ?? String(parts[0])
            let value = parts.count > 1 ? (String(parts[1]).removingPercentEncoding ?? String(parts[1])) : ""
            parameters[key] = value
        }
        return parameters
    }
}

/// An HTTP/1.1 response to send on a HAP connection.
public struct HAPHTTPResponse: Sendable, Equatable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public static let hapJSONContentType = "application/hap+json"
    public static let pairingTLVContentType = "application/pairing+tlv8"

    public static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 204: return "No Content"
        case 207: return "Multi-Status"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 470: return "Connection Authorization Required"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Unknown"
        }
    }

    /// Serializes the response. `204 No Content` is sent without headers or body; all other
    /// responses carry a `Content-Length`.
    public var serialized: Data {
        let reason = Self.reasonPhrase(for: status)
        if status == 204 {
            return Data("HTTP/1.1 204 No Content\r\n\r\n".utf8)
        }
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        // Content-Length is always derived from the body so a custom handler cannot send a
        // mismatched length; any user-supplied Content-Length header is ignored.
        for (name, value) in headers.sorted(by: { $0.key.lowercased() < $1.key.lowercased() }) {
            if name.lowercased() == "content-length" { continue }
            head += "\(name): \(value)\r\n"
        }
        head += "Content-Length: \(body.count)\r\n"
        head += "\r\n"
        return Data(head.utf8) + body
    }

    // MARK: Convenience responses

    public static func noContent() -> HAPHTTPResponse {
        HAPHTTPResponse(status: 204)
    }

    public static func badRequest() -> HAPHTTPResponse {
        HAPHTTPResponse(status: 400)
    }

    public static func notFound() -> HAPHTTPResponse {
        HAPHTTPResponse(status: 404)
    }

    public static func methodNotAllowed() -> HAPHTTPResponse {
        HAPHTTPResponse(status: 405)
    }

    public static func connectionAuthorizationRequired() -> HAPHTTPResponse {
        HAPHTTPResponse(status: 470)
    }

    public static func internalServerError() -> HAPHTTPResponse {
        HAPHTTPResponse(status: 500)
    }

    /// `200 OK` / `207 Multi-Status` with a JSON body.
    public static func hapJSON(_ body: Data, status: Int = 200) -> HAPHTTPResponse {
        HAPHTTPResponse(status: status, headers: ["Content-Type": hapJSONContentType], body: body)
    }

    /// A response whose body is `{"status": <status>}`.
    public static func hapStatus(_ status: HAPStatus, httpStatus: Int = 400) -> HAPHTTPResponse {
        hapJSON(Data("{\"status\":\(status.rawValue)}".utf8), status: httpStatus)
    }

    /// `200 OK` with `application/pairing+tlv8`.
    public static func tlv8(_ body: Data) -> HAPHTTPResponse {
        HAPHTTPResponse(status: 200, headers: ["Content-Type": pairingTLVContentType], body: body)
    }
}

// MARK: - Request parser

enum HAPHTTPParseResult: Equatable {
    case incomplete
    case request(HAPHTTPRequest)
    case failure
}

/// Incremental HTTP/1.1 request parser for persistent connections.
///
/// Supports `Content-Length` bodies and `Transfer-Encoding: chunked`. Requests are parsed one at a
/// time; any bytes belonging to the next pipelined request stay in the buffer.
struct HAPHTTPRequestParser {
    static let maxHeaderBytes = 64 * 1024
    static let maxBodyBytes = 4 * 1024 * 1024

    private var buffer = Data()
    private(set) var failureReason: String?

    init() {}

    var bufferedByteCount: Int { buffer.count }

    mutating func append(_ data: Data) {
        if !data.isEmpty { buffer.append(data) }
    }

    /// Removes and returns any unconsumed bytes (used when switching to encrypted framing).
    mutating func takeBufferedBytes() -> Data {
        let data = buffer
        buffer = Data()
        return data
    }

    mutating func next() -> HAPHTTPParseResult {
        let terminator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let headerRange = buffer.range(of: terminator) else {
            if buffer.count > Self.maxHeaderBytes {
                return fail("header block too large")
            }
            return .incomplete
        }

        let headData = buffer[buffer.startIndex..<headerRange.lowerBound]
        let head = String(decoding: headData, as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return fail("empty request") }
        let requestLine = lines.removeFirst()
        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return fail("malformed request line") }
        let method = String(parts[0])
        let target = String(parts[1])
        let version = String(parts[2])
        guard !method.isEmpty, method.allSatisfy({ $0.isASCII && $0.isUppercase }) else {
            return fail("malformed method")
        }
        guard target.hasPrefix("/") else { return fail("malformed request target") }
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else { return fail("unsupported HTTP version") }

        var headers: [String: String] = [:]
        var contentLengthCount = 0
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return fail("malformed header") }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return fail("empty header name") }
            if name == "content-length" {
                contentLengthCount += 1
                guard contentLengthCount == 1 else { return fail("multiple Content-Length headers") }
            }
            if let existing = headers[name] {
                headers[name] = existing + ", " + value
            } else {
                headers[name] = value
            }
        }

        let bodyStart = buffer.index(headerRange.lowerBound, offsetBy: 4)
        let bodyStartOffset = buffer.distance(from: buffer.startIndex, to: bodyStart)

        if let transferEncoding = headers["transfer-encoding"], transferEncoding.lowercased().contains("chunked") {
            let remaining = [UInt8](buffer[bodyStart...])
            switch Self.parseChunked(remaining) {
            case .incomplete:
                return .incomplete
            case .failure:
                return fail("malformed chunked body")
            case .success(let body, let consumed):
                buffer = Data(buffer.dropFirst(bodyStartOffset + consumed))
                return .request(HAPHTTPRequest(method: method, target: target, version: version, headers: headers, body: body))
            }
        }

        var contentLength = 0
        if let rawLength = headers["content-length"] {
            guard let parsed = Int(rawLength), parsed >= 0 else { return fail("malformed Content-Length") }
            guard parsed <= Self.maxBodyBytes else { return fail("request body too large") }
            contentLength = parsed
        }
        guard buffer.count - bodyStartOffset >= contentLength else { return .incomplete }
        let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
        let body = Data(buffer[bodyStart..<bodyEnd])
        buffer = Data(buffer.dropFirst(bodyStartOffset + contentLength))
        return .request(HAPHTTPRequest(method: method, target: target, version: version, headers: headers, body: body))
    }

    private mutating func fail(_ reason: String) -> HAPHTTPParseResult {
        failureReason = reason
        return .failure
    }

    private enum ChunkedResult {
        case incomplete
        case failure
        case success(Data, Int)
    }

    private static func parseChunked(_ bytes: [UInt8]) -> ChunkedResult {
        var index = 0
        var body = Data()
        while true {
            guard let lineEnd = findCRLF(bytes, from: index) else { return .incomplete }
            let line = String(decoding: bytes[index..<lineEnd], as: UTF8.self)
            let sizePart = line.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first
                .map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let size = Int(sizePart, radix: 16), size >= 0 else { return .failure }
            index = lineEnd + 2
            if size == 0 {
                // Consume optional trailers up to the terminating empty line.
                while true {
                    guard let trailerEnd = findCRLF(bytes, from: index) else { return .incomplete }
                    if trailerEnd == index {
                        return .success(body, trailerEnd + 2)
                    }
                    index = trailerEnd + 2
                }
            }
            guard size <= maxBodyBytes, body.count + size <= maxBodyBytes else { return .failure }
            guard index + size + 2 <= bytes.count else { return .incomplete }
            guard bytes[index + size] == 0x0D, bytes[index + size + 1] == 0x0A else { return .failure }
            body.append(contentsOf: bytes[index..<(index + size)])
            index += size + 2
        }
    }

    private static func findCRLF(_ bytes: [UInt8], from start: Int) -> Int? {
        guard start < bytes.count else { return nil }
        var index = start
        while index + 1 < bytes.count {
            if bytes[index] == 0x0D, bytes[index + 1] == 0x0A {
                return index
            }
            index += 1
        }
        return nil
    }
}
