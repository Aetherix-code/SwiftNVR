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

/// AAC audio track details parsed from an SDP description.
public enum RTSPAudioCodec: String, Sendable, Hashable {
    case aac
    case pcma
    case pcmu
}

public struct RTSPAudioInfo: Sendable, Hashable {
    public var control: String?
    public var payloadType: Int
    public var clockRate: Int
    public var channels: Int
    /// AudioSpecificConfig bytes from `config=` in the MPEG4-GENERIC fmtp line.
    public var config: Data?
    public var sizeLength: Int
    public var indexLength: Int
    public var indexDeltaLength: Int
    /// Audio codec: AAC (MPEG4-GENERIC/AAC-hbr) or G.711 (PCMA/PCMU, used by TP-Link/Tapo).
    public var codec: RTSPAudioCodec

    public init(
        control: String? = nil,
        payloadType: Int,
        clockRate: Int = 16000,
        channels: Int = 1,
        config: Data? = nil,
        sizeLength: Int = 13,
        indexLength: Int = 3,
        indexDeltaLength: Int = 3,
        codec: RTSPAudioCodec = .aac
    ) {
        self.control = control
        self.payloadType = payloadType
        self.clockRate = clockRate
        self.channels = channels
        self.config = config
        self.sizeLength = sizeLength
        self.indexLength = indexLength
        self.indexDeltaLength = indexDeltaLength
        self.codec = codec
    }
}

/// Video codec carried by an RTSP stream.
public enum RTSPVideoCodec: String, Sendable, Hashable {
    case h264
    case h265

    public var displayName: String {
        switch self {
        case .h264: "H.264"
        case .h265: "H.265"
        }
    }
}

/// Video stream details parsed from an SDP description (plus the AAC audio track, if present).
public struct RTSPStreamInfo: Sendable, Hashable {
    public var control: String?
    public var payloadType: Int
    public var clockRate: Int
    public var codec: RTSPVideoCodec
    public var vps: [Data]
    public var sps: [Data]
    public var pps: [Data]
    public var width: Int?
    public var height: Int?
    public var audio: RTSPAudioInfo?
    /// True when the SDP declared a nonzero `sprop-max-don-diff` (RFC 7798 DONL/DOND interleaving).
    public var usesDONL: Bool

    public init(
        control: String? = nil,
        payloadType: Int,
        clockRate: Int = 90000,
        codec: RTSPVideoCodec = .h264,
        vps: [Data] = [],
        sps: [Data] = [],
        pps: [Data] = [],
        width: Int? = nil,
        height: Int? = nil,
        audio: RTSPAudioInfo? = nil,
        usesDONL: Bool = false
    ) {
        self.control = control
        self.payloadType = payloadType
        self.clockRate = clockRate
        self.codec = codec
        self.vps = vps
        self.sps = sps
        self.pps = pps
        self.width = width
        self.height = height
        self.audio = audio
        self.usesDONL = usesDONL
    }
}

enum SDPParser {
    /// Finds the first supported H.264 or H.265 video track and (when present) the audio track.
    /// Each `m=video` section is parsed independently so attributes never leak across tracks that
    /// reuse the same dynamic payload type (commonly 96).
    static func parse(_ sdp: String) -> RTSPStreamInfo? {
        enum Section { case none, video, audio }

        struct VideoTrack {
            var control: String?
            var rtpmap: [Int: (codec: RTSPVideoCodec, clockRate: Int)] = [:]
            var fmtpByPT: [Int: [String: String]] = [:]
            var framesizeByPT: [Int: (width: Int, height: Int)] = [:]
            var orderedPayloadTypes: [Int] = []
        }

        var section: Section = .none
        var videoTracks: [VideoTrack] = []

        var audioPayloadType: Int?
        var audioCodec: RTSPAudioCodec = .aac
        var audioClockRate = 16000
        var audioChannels: Int?
        var audioControl: String?
        var audioConfig: Data?
        var audioSizeLength = 13
        var audioIndexLength = 3
        var audioIndexDeltaLength = 3

        for rawLine in sdp.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("m=") {
                if line.hasPrefix("m=video") {
                    section = .video
                    videoTracks.append(VideoTrack())
                } else if line.hasPrefix("m=audio") {
                    section = .audio
                    // Only expose an audio track once a supported AAC rtpmap is seen below.
                    // Otherwise a G.711/PCMA track (e.g. TP-LINK main stream) would be treated
                    // as AAC with the wrong payload type, clock rate and no config.
                    audioPayloadType = nil
                } else {
                    section = .none
                }
                continue
            }

            switch section {
            case .video:
                guard !videoTracks.isEmpty else { continue }
                let trackIndex = videoTracks.count - 1
                if line.hasPrefix("a=control:") {
                    videoTracks[trackIndex].control = String(line.dropFirst("a=control:".count))
                } else if line.hasPrefix("a=rtpmap:") {
                    // a=rtpmap:96 H264/90000 or a=rtpmap:96 H265/90000
                    let value = String(line.dropFirst("a=rtpmap:".count))
                    let parts = value.split(separator: " ")
                    guard parts.count >= 2, let pt = Int(parts[0]), (0...127).contains(pt) else { continue }
                    let codecParts = parts[1].split(separator: "/")
                    guard let name = codecParts.first?.uppercased() else { continue }
                    let matched: RTSPVideoCodec?
                    if name.hasPrefix("H264") {
                        matched = .h264
                    } else if name.hasPrefix("H265") || name.hasPrefix("HEVC") {
                        matched = .h265
                    } else {
                        matched = nil
                    }
                    guard let matched else { continue }
                    let clockRate = codecParts.count >= 2 ? (Int(codecParts[1]) ?? 90000) : 90000
                    if videoTracks[trackIndex].rtpmap[pt] == nil {
                        videoTracks[trackIndex].orderedPayloadTypes.append(pt)
                    }
                    videoTracks[trackIndex].rtpmap[pt] = (matched, clockRate)
                } else if line.hasPrefix("a=fmtp:") {
                    let value = String(line.dropFirst("a=fmtp:".count))
                    let parts = value.split(separator: " ", maxSplits: 1).map(String.init)
                    guard parts.count == 2, let pt = Int(parts[0]) else { continue }
                    var params = videoTracks[trackIndex].fmtpByPT[pt] ?? [:]
                    for rawParameter in parts[1].split(separator: ";") {
                        let parameter = rawParameter.trimmingCharacters(in: .whitespaces)
                        let kv = parameter.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                        guard kv.count == 2 else { continue }
                        params[kv[0].lowercased()] = kv[1]
                    }
                    videoTracks[trackIndex].fmtpByPT[pt] = params
                } else if line.hasPrefix("a=framesize:") {
                    // a=framesize:96 1920-1080
                    let parts = line.dropFirst("a=framesize:".count).split(separator: " ")
                    guard parts.count >= 2, let pt = Int(parts[0]) else { continue }
                    let size = parts[1].split(separator: "-")
                    guard size.count == 2, let w = Int(size[0]), let h = Int(size[1]) else { continue }
                    videoTracks[trackIndex].framesizeByPT[pt] = (w, h)
                }

            case .audio:
                if line.hasPrefix("a=control:") {
                    audioControl = String(line.dropFirst("a=control:".count))
                } else if line.hasPrefix("a=rtpmap:") {
                    // a=rtpmap:97 MPEG4-GENERIC/16000[/1]
                    let value = String(line.dropFirst("a=rtpmap:".count))
                    let parts = value.split(separator: " ")
                    guard parts.count >= 2, let pt = Int(parts[0]) else { continue }
                    let codec = parts[1].split(separator: "/")
                    guard let name = codec.first?.uppercased() else { continue }
                    if name == "MPEG4-GENERIC" || name == "AAC-HBR" {
                        audioCodec = .aac
                        audioPayloadType = pt
                        if codec.count >= 2, let rate = Int(codec[1]) { audioClockRate = rate }
                        if codec.count >= 3, let ch = Int(codec[2]) { audioChannels = ch }
                    } else if name == "PCMA" || name == "PCMU" {
                        audioCodec = name == "PCMA" ? .pcma : .pcmu
                        audioPayloadType = pt
                        audioClockRate = codec.count >= 2 ? Int(codec[1]) ?? 8000 : 8000
                        audioChannels = 1
                    } else {
                        continue
                    }
                } else if line.hasPrefix("a=fmtp:") {
                    let value = String(line.dropFirst("a=fmtp:".count))
                    let parts = value.split(separator: " ", maxSplits: 1).map(String.init)
                    guard parts.count == 2 else { continue }
                    for rawParameter in parts[1].split(separator: ";") {
                        let parameter = rawParameter.trimmingCharacters(in: .whitespaces)
                        let kv = parameter.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                        guard kv.count == 2 else { continue }
                        switch kv[0].lowercased() {
                        case "config": audioConfig = Data(hexString: kv[1])
                        case "sizelength": audioSizeLength = Int(kv[1]) ?? audioSizeLength
                        case "indexlength": audioIndexLength = Int(kv[1]) ?? audioIndexLength
                        case "indexdeltalength": audioIndexDeltaLength = Int(kv[1]) ?? audioIndexDeltaLength
                        default: break
                        }
                    }
                }

            case .none:
                break
            }
        }

        guard let selectedTrack = videoTracks.first(where: { !$0.orderedPayloadTypes.isEmpty }),
              let payloadType = selectedTrack.orderedPayloadTypes.first,
              let videoMeta = selectedTrack.rtpmap[payloadType] else {
            return nil
        }

        var vps: [Data] = []
        var sps: [Data] = []
        var pps: [Data] = []
        var usesDONL = false
        if let params = selectedTrack.fmtpByPT[payloadType] {
            switch videoMeta.codec {
            case .h264:
                if let raw = params["sprop-parameter-sets"] {
                    let sets = raw.split(separator: ",").compactMap { Data(base64Encoded: String($0)) }
                    if let first = sets.first { sps = [first] }
                    if sets.count > 1 { pps = Array(sets[1...]) }
                }
            case .h265:
                if let raw = params["sprop-max-don-diff"], let donDiff = Int(raw), donDiff > 0 {
                    usesDONL = true
                }
                if let raw = params["sprop-vps"] {
                    vps = raw.split(separator: ",").compactMap { Data(base64Encoded: String($0)) }
                }
                if let raw = params["sprop-sps"] {
                    sps = raw.split(separator: ",").compactMap { Data(base64Encoded: String($0)) }
                }
                if let raw = params["sprop-pps"] {
                    pps = raw.split(separator: ",").compactMap { Data(base64Encoded: String($0)) }
                }
            }
        }
        let framesize = selectedTrack.framesizeByPT[payloadType]

        var audio: RTSPAudioInfo?
        if let audioPayloadType {
            let channels = audioChannels ?? audioConfig.flatMap(Self.channelCount(fromAudioSpecificConfig:)) ?? 1
            audio = RTSPAudioInfo(
                control: audioControl,
                payloadType: audioPayloadType,
                clockRate: audioClockRate,
                channels: channels,
                config: audioConfig,
                sizeLength: audioSizeLength,
                indexLength: audioIndexLength,
                indexDeltaLength: audioIndexDeltaLength,
                codec: audioCodec
            )
        }
        return RTSPStreamInfo(
            control: selectedTrack.control,
            payloadType: payloadType,
            clockRate: videoMeta.clockRate,
            codec: videoMeta.codec,
            vps: vps,
            sps: sps,
            pps: pps,
            width: framesize?.width,
            height: framesize?.height,
            audio: audio,
            usesDONL: usesDONL
        )
    }

    /// Reads the channel configuration from an AudioSpecificConfig (ISO 14496-3).
    static func channelCount(fromAudioSpecificConfig config: Data) -> Int? {
        let bytes = [UInt8](config)
        guard bytes.count >= 2 else { return nil }
        let bits = Int(bytes[0]) << 8 | Int(bytes[1])
        var objectType = (bits >> 11) & 0x1F
        var channelConfig: Int
        if objectType == 31 {
            guard bytes.count >= 3 else { return nil }
            let bits24 = bits << 8 | Int(bytes[2])
            objectType = 32 + ((bits24 >> 17) & 0x1F)
            channelConfig = (bits24 >> 11) & 0x0F
        } else {
            channelConfig = (bits >> 7) & 0x0F
        }
        switch channelConfig {
        case 1: return 1
        case 2: return 2
        case 3: return 3
        case 4: return 4
        case 5: return 5
        case 6: return 6
        case 7: return 8
        default: return nil
        }
    }
}

extension Data {
    init?(hexString: String) {
        let trimmed = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count % 2 == 0 else { return nil }
        var data = Data(capacity: trimmed.count / 2)
        var index = trimmed.startIndex
        while index < trimmed.endIndex {
            let next = trimmed.index(index, offsetBy: 2)
            guard let byte = UInt8(trimmed[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        self = data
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
