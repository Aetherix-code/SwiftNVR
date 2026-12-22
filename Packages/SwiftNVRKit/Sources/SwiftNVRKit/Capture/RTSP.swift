import Foundation

public enum CaptureError: Error, LocalizedError, Sendable {
    case invalidURL(String)
    case connectionClosed
    case rtspError(method: String, status: Int)
    case unsupportedStream(String)
    case decoder(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let value):
            "Invalid RTSP URL: \(value)"
        case .connectionClosed:
            "The camera closed the connection."
        case .rtspError(let method, let status):
            switch status {
            case 401, 403:
                "The camera rejected the login (RTSP \(method) \(status)). Check the username and password in the RTSP URL — special characters such as @ : / ? # must be percent-encoded (for example @ → %40)."
            case 404:
                "RTSP \(method) failed with status 404 — check the stream path in the RTSP URL."
            default:
                "RTSP \(method) failed with status \(status)."
            }
        case .unsupportedStream(let message):
            message
        case .decoder(let message):
            "Video decoder error: \(message)"
        }
    }
}

/// Parsed RTSP URL (`rtsp://user:pass@host:554/path`).
public struct RTSPURL: Sendable, Hashable {
    public let raw: String
    public let host: String
    public let port: Int
    public let path: String
    public let username: String?
    public let password: String?

    /// Lenient parser: tolerates unencoded `@` or `:` inside the password (the credentials are split
    /// at the last `@` of the authority), and percent-decodes credentials that are encoded.
    public init(_ string: String) throws {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let schemeRange = trimmed.range(of: "://") else { throw CaptureError.invalidURL(string) }
        let scheme = trimmed[..<schemeRange.lowerBound].lowercased()
        guard scheme == "rtsp" || scheme == "rtsps" else { throw CaptureError.invalidURL(string) }

        let afterScheme = trimmed[schemeRange.upperBound...]
        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        let authority = afterScheme[..<authorityEnd]
        var path = String(afterScheme[authorityEnd...])
        if path.isEmpty {
            path = "/"
        } else if !path.hasPrefix("/") {
            path = "/" + path
        }

        var username: String?
        var password: String?
        var hostPort = authority
        if let at = authority.lastIndex(of: "@") {
            let credentials = authority[..<at]
            hostPort = authority[authority.index(after: at)...]
            if let colon = credentials.firstIndex(of: ":") {
                username = Self.decode(credentials[..<colon])
                password = Self.decode(credentials[credentials.index(after: colon)...])
            } else {
                username = Self.decode(credentials)
            }
        }

        var host = String(hostPort).trimmingCharacters(in: .whitespaces)
        var port = scheme == "rtsps" ? 322 : 554
        if host.hasPrefix("[") {
            // IPv6 literal: [::1]:554
            if let close = host.firstIndex(of: "]") {
                let remainder = host[host.index(after: close)...]
                if remainder.hasPrefix(":"), let parsed = Int(remainder.dropFirst()) {
                    port = parsed
                }
                host = String(host[...close])
            }
        } else if let colon = host.lastIndex(of: ":"), let parsed = Int(host[host.index(after: colon)...]) {
            port = parsed
            host = String(host[..<colon])
        }
        guard !host.isEmpty, (1...65535).contains(port) else { throw CaptureError.invalidURL(string) }

        self.raw = trimmed
        self.host = host
        self.port = port
        self.path = path
        self.username = username
        self.password = password
    }

    private static func decode(_ substring: Substring) -> String {
        let raw = String(substring)
        return raw.removingPercentEncoding ?? raw
    }

    /// `rtsp://host[:port]/path` without credentials — used in RTSP request lines.
    public var baseURL: String {
        port == 554 ? "rtsp://\(host)\(path)" : "rtsp://\(host):\(port)\(path)"
    }

    public var authorization: String? {
        guard let username else { return nil }
        let credentials = "\(username):\(password ?? "")"
        return "Basic " + Data(credentials.utf8).base64EncodedString()
    }
}

/// Video stream details parsed from an SDP description.
public struct RTSPStreamInfo: Sendable, Hashable {
    public var control: String?
    public var payloadType: Int
    public var clockRate: Int
    public var sps: [Data]
    public var pps: [Data]
    public var width: Int?
    public var height: Int?

    public init(
        control: String? = nil,
        payloadType: Int,
        clockRate: Int = 90000,
        sps: [Data] = [],
        pps: [Data] = [],
        width: Int? = nil,
        height: Int? = nil
    ) {
        self.control = control
        self.payloadType = payloadType
        self.clockRate = clockRate
        self.sps = sps
        self.pps = pps
        self.width = width
        self.height = height
    }
}

enum SDPParser {
    /// Finds the first H.264 video track and extracts its control URL and parameter sets.
    static func parse(_ sdp: String) -> RTSPStreamInfo? {
        var inVideo = false
        var payloadType: Int?
        var clockRate = 90000
        var control: String?
        var sps: [Data] = []
        var pps: [Data] = []
        var width: Int?
        var height: Int?

        for rawLine in sdp.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("m=") {
                inVideo = line.hasPrefix("m=video")
                if inVideo, let last = line.split(separator: " ").last, let pt = Int(last) {
                    payloadType = pt
                }
                continue
            }
            guard inVideo else { continue }

            if line.hasPrefix("a=control:") {
                control = String(line.dropFirst("a=control:".count))
            } else if line.hasPrefix("a=rtpmap:") {
                // a=rtpmap:96 H264/90000
                let value = String(line.dropFirst("a=rtpmap:".count))
                let parts = value.split(separator: " ")
                guard parts.count >= 2, let pt = Int(parts[0]) else { continue }
                let codec = parts[1].split(separator: "/")
                guard codec.first?.uppercased().hasPrefix("H264") == true else { continue }
                payloadType = pt
                if codec.count >= 2, let rate = Int(codec[1]) { clockRate = rate }
            } else if line.hasPrefix("a=fmtp:") {
                let value = String(line.dropFirst("a=fmtp:".count))
                let parts = value.split(separator: " ", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                for rawParameter in parts[1].split(separator: ";") {
                    let parameter = rawParameter.trimmingCharacters(in: .whitespaces)
                    let kv = parameter.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    guard kv.count == 2, kv[0] == "sprop-parameter-sets" else { continue }
                    let sets = kv[1].split(separator: ",").compactMap { Data(base64Encoded: String($0)) }
                    if let first = sets.first { sps = [first] }
                    if sets.count > 1 { pps = Array(sets[1...]) }
                }
            } else if line.hasPrefix("a=framesize:") {
                // a=framesize:96 1920-1080
                if let size = line.split(separator: " ").last?.split(separator: "-"), size.count == 2,
                   let w = Int(size[0]), let h = Int(size[1]) {
                    width = w
                    height = h
                }
            }
        }

        guard let payloadType else { return nil }
        return RTSPStreamInfo(control: control, payloadType: payloadType, clockRate: clockRate, sps: sps, pps: pps, width: width, height: height)
    }
}

struct RTSPResponse: Sendable {
    var statusCode: Int
    var headers: [String: String]
    /// Every `WWW-Authenticate` header value, in order (a camera may offer Digest and Basic).
    var authenticateChallenges: [String]
    var body: Data
}

struct RTSPHead: Sendable {
    var statusCode: Int
    var headers: [String: String]
    var authenticateChallenges: [String]
}

enum RTSPMessage {
    static func request(method: String, url: String, cseq: Int, headers: [String: String] = [:], authorization: String? = nil) -> Data {
        var lines = ["\(method) \(url) RTSP/1.0", "CSeq: \(cseq)", "User-Agent: SwiftNVR/0.1"]
        if let authorization {
            lines.append("Authorization: \(authorization)")
        }
        for key in headers.keys.sorted() {
            lines.append("\(key): \(headers[key]!)")
        }
        lines.append("")
        lines.append("")
        return Data(lines.joined(separator: "\r\n").utf8)
    }

    /// Parses the status line and headers of an RTSP response head (without the trailing blank line).
    static func parseHead(_ text: String) -> RTSPHead {
        var lines = text.components(separatedBy: "\r\n")
        let statusLine = lines.first ?? ""
        if !lines.isEmpty { lines.removeFirst() }
        var headers: [String: String] = [:]
        var challenges: [String] = []
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
            if key == "www-authenticate" {
                challenges.append(value)
            }
        }
        let statusCode = Int(statusLine.split(separator: " ").dropFirst().first ?? "") ?? 0
        return RTSPHead(statusCode: statusCode, headers: headers, authenticateChallenges: challenges)
    }
}
