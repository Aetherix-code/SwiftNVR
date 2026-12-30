import Foundation

public enum CaptureError: Error, LocalizedError, Sendable {
    case invalidURL(String)
    case connectionClosed
    case rtspError(method: String, status: Int)
    case rtspTimeout(method: String)
    case unsupportedStream(String)
    case decoder(String)
    case tlsCertificateCaptureFailed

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
        case .rtspTimeout(let method):
            "RTSP \(method) timed out — the camera did not respond."
        case .unsupportedStream(let message):
            message
        case .decoder(let message):
            "Video decoder error: \(message)"
        case .tlsCertificateCaptureFailed:
            "Could not read the camera's TLS certificate."
        }
    }
}

/// Parsed RTSP or RTSPS URL (`rtsp://user:pass@host:554/path`).
public struct RTSPURL: Sendable, Hashable {
    public let raw: String
    public let isTLS: Bool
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
        self.isTLS = scheme == "rtsps"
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

    /// `rtsp://host[:port]/path` or `rtsps://host[:port]/path` without credentials — used in RTSP request lines.
    public var baseURL: String {
        let scheme = isTLS ? "rtsps" : "rtsp"
        let defaultPort = isTLS ? 322 : 554
        return port == defaultPort ? "\(scheme)://\(host)\(path)" : "\(scheme)://\(host):\(port)\(path)"
    }

    public var authorization: String? {
        guard let username else { return nil }
        let credentials = "\(username):\(password ?? "")"
        return "Basic " + Data(credentials.utf8).base64EncodedString()
    }
}

/// Video codec of an RTSP stream parsed from an SDP description.
public enum RTSPVideoCodec: String, Sendable, Hashable {
    case h264
    case hevc
}

/// Alias for the video codec of a parsed SDP video track.
public typealias VideoCodec = RTSPVideoCodec

/// AAC audio track details parsed from an SDP description.
public enum RTSPAudioCodec: String, Sendable, Hashable {
    case aac
    case pcma
    case pcmu
    case opus
}

/// Codec of an audio track whose parameters can build a CMAF pass-through audio track.
/// Only Opus and AAC are captured this way; G.711 tracks are decoded, not passed through.
public enum CameraAudioCodec: String, Sendable, Hashable {
    case opus
    case aac
}

/// Parameters needed to build a CMAF pass-through audio track, captured from SDP at
/// `DESCRIBE` time (full pass-through wiring happens later; this is the capture record).
///
/// - Opus (RFC 7587): `clockRate` is the RTP clock rate (48000) and `channels` comes from
///   the `rtpmap` encoding name (`opus/48000/2`), defaulting to 1.
/// - AAC (MPEG4-GENERIC): `audioSpecificConfig` holds the `config=` fmtp bytes and
///   `channels` is derived from `rtpmap` or the AudioSpecificConfig itself.
public struct CameraAudioCodecInfo: Sendable, Equatable, Hashable {
    public let codec: CameraAudioCodec
    public let payloadType: Int
    public let clockRate: Int
    public let channels: Int
    /// AAC AudioSpecificConfig bytes from `config=` in the fmtp line; `nil` for Opus.
    public let audioSpecificConfig: Data?

    public init(
        codec: CameraAudioCodec,
        payloadType: Int,
        clockRate: Int,
        channels: Int,
        audioSpecificConfig: Data? = nil
    ) {
        self.codec = codec
        self.payloadType = payloadType
        self.clockRate = clockRate
        self.channels = max(1, channels)
        self.audioSpecificConfig = audioSpecificConfig
    }

    /// Sample rate of the codec stream (same value as `clockRate`).
    public var sampleRate: Int { clockRate }

    /// AAC `config=` bytes; alias for `audioSpecificConfig` (always `nil` for Opus).
    public var config: Data? { audioSpecificConfig }

    public var isOpus: Bool { codec == .opus }
    public var isAAC: Bool { codec == .aac }

    /// Builds the capture record from a parsed audio track, or `nil` for codecs that are
    /// decoded rather than passed through (G.711).
    public init?(audio: RTSPAudioInfo) {
        switch audio.codec {
        case .opus:
            self.init(codec: .opus, payloadType: audio.payloadType, clockRate: audio.clockRate, channels: audio.channels)
        case .aac:
            self.init(codec: .aac, payloadType: audio.payloadType, clockRate: audio.clockRate, channels: audio.channels, audioSpecificConfig: audio.config)
        case .pcma, .pcmu:
            return nil
        }
    }

    /// Muxer configuration for an Opus track, or `nil` when this is not Opus (or has a
    /// channel count the family-0 `dOps` configuration cannot express).
    public var opusConfiguration: OpusAudioConfiguration? {
        guard codec == .opus, (1...2).contains(channels) else { return nil }
        return OpusAudioConfiguration(inputSampleRate: clockRate, channels: channels)
    }

    /// Muxer configuration for an AAC track, or `nil` when this is not AAC.
    public var aacConfiguration: AACAudioConfiguration? {
        guard codec == .aac else { return nil }
        return AACAudioConfiguration(sampleRate: clockRate, channels: channels, audioSpecificConfig: audioSpecificConfig)
    }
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

/// One SDP video track (H.264 or HEVC) with the parameters needed to depacketize and
/// decode it. Produced from `RTSPStreamInfo.videoTrack` for consumers that should not
/// need to know the flattened `sps`/`pps`/`vps` fields.
public struct VideoTrackDescription: Sendable, Hashable {
    public var codec: RTSPVideoCodec
    public var payloadType: Int
    public var clockRate: Int
    public var control: String?
    public var width: Int?
    public var height: Int?
    /// Parameter-set NAL units in SDP order: H.264 `[SPS…, PPS…]`, HEVC `[VPS, SPS, PPS]`.
    public var parameterSets: [Data]
    /// HEVC VPS NAL units (empty for H.264).
    public var vps: [Data]
    public var sps: [Data]
    public var pps: [Data]
    /// fmtp `packetization-mode` (0 = non-interleaved, 1 = one NAL unit per packet).
    public var packetizationMode: Int?
    /// HEVC fmtp `profile-id` / `level-id` (hex in SDP), when present.
    public var profileID: UInt32?
    public var levelID: UInt32?
    /// HEVC fmtp `min-ltr` / `max-hrd-cpb`, when present.
    public var minLTR: Int?
    public var maxHRDCPB: Int?
    /// HEVC fmtp `sprop-max-don-diff`, when present (default 0).
    public var maxDONDiff: Int?

    public init(
        codec: RTSPVideoCodec = .h264,
        payloadType: Int,
        clockRate: Int = 90000,
        control: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        parameterSets: [Data] = [],
        vps: [Data] = [],
        sps: [Data] = [],
        pps: [Data] = [],
        packetizationMode: Int? = nil,
        profileID: UInt32? = nil,
        levelID: UInt32? = nil,
        minLTR: Int? = nil,
        maxHRDCPB: Int? = nil,
        maxDONDiff: Int? = nil
    ) {
        self.codec = codec
        self.payloadType = payloadType
        self.clockRate = clockRate
        self.control = control
        self.width = width
        self.height = height
        self.parameterSets = parameterSets
        self.vps = vps
        self.sps = sps
        self.pps = pps
        self.packetizationMode = packetizationMode
        self.profileID = profileID
        self.levelID = levelID
        self.minLTR = minLTR
        self.maxHRDCPB = maxHRDCPB
        self.maxDONDiff = maxDONDiff
    }

    /// True when this is an HEVC (H.265) track.
    public var isHEVC: Bool { codec == .hevc }
}

/// Video stream details parsed from an SDP description (plus the audio track, if present).
public struct RTSPStreamInfo: Sendable, Hashable {
    public var control: String?
    public var payloadType: Int
    public var clockRate: Int
    public var sps: [Data]
    public var pps: [Data]
    /// HEVC VPS NAL units (empty for H.264 tracks).
    public var vps: [Data]
    /// Video codec: H.264 (default) or HEVC.
    public var codec: RTSPVideoCodec
    /// Parameter-set NAL units in SDP order: H.264 `[SPS…, PPS…]`, HEVC `[VPS, SPS, PPS]`.
    public var parameterSets: [Data]
    /// fmtp `packetization-mode`, when present.
    public var packetizationMode: Int?
    /// HEVC fmtp `profile-id` / `level-id` (hex in SDP), when present.
    public var profileID: UInt32?
    public var levelID: UInt32?
    /// HEVC fmtp `min-ltr` / `max-hrd-cpb`, when present.
    public var minLTR: Int?
    public var maxHRDCPB: Int?
    /// HEVC fmtp `sprop-max-don-diff`, when present (default 0).
    public var maxDONDiff: Int?
    public var width: Int?
    public var height: Int?
    public var audio: RTSPAudioInfo?

    public init(
        control: String? = nil,
        payloadType: Int,
        clockRate: Int = 90000,
        sps: [Data] = [],
        pps: [Data] = [],
        vps: [Data] = [],
        codec: RTSPVideoCodec = .h264,
        parameterSets: [Data] = [],
        packetizationMode: Int? = nil,
        profileID: UInt32? = nil,
        levelID: UInt32? = nil,
        minLTR: Int? = nil,
        maxHRDCPB: Int? = nil,
        maxDONDiff: Int? = nil,
        width: Int? = nil,
        height: Int? = nil,
        audio: RTSPAudioInfo? = nil
    ) {
        self.control = control
        self.payloadType = payloadType
        self.clockRate = clockRate
        self.sps = sps
        self.pps = pps
        self.vps = vps
        self.codec = codec
        self.parameterSets = parameterSets.isEmpty ? (codec == .hevc ? vps + sps + pps : sps + pps) : parameterSets
        self.packetizationMode = packetizationMode
        self.profileID = profileID
        self.levelID = levelID
        self.minLTR = minLTR
        self.maxHRDCPB = maxHRDCPB
        self.maxDONDiff = maxDONDiff
        self.width = width
        self.height = height
        self.audio = audio
    }

    /// The video track as a `VideoTrackDescription`.
    public var videoTrack: VideoTrackDescription {
        VideoTrackDescription(
            codec: codec,
            payloadType: payloadType,
            clockRate: clockRate,
            control: control,
            width: width,
            height: height,
            parameterSets: parameterSets,
            vps: vps,
            sps: sps,
            pps: pps,
            packetizationMode: packetizationMode,
            profileID: profileID,
            levelID: levelID,
            minLTR: minLTR,
            maxHRDCPB: maxHRDCPB,
            maxDONDiff: maxDONDiff
        )
    }

    /// Audio pass-through capture (Opus/AAC only), derived from `audio`; `nil` when the
    /// stream has no audio track or the codec is decoded rather than passed through.
    public var audioCodecInfo: CameraAudioCodecInfo? {
        audio.flatMap(CameraAudioCodecInfo.init(audio:))
    }
}

enum SDPParser {
    /// Finds the first H.264 or H.265 video track and (when present) a supported audio
    /// track (AAC, Opus or G.711).
    static func parse(_ sdp: String) -> RTSPStreamInfo? {
        enum Section { case none, video, audio }

        var section: Section = .none
        var payloadType: Int?
        var videoCodec: RTSPVideoCodec?
        var clockRate = 90000
        var control: String?
        var vps: [Data] = []
        var sps: [Data] = []
        var pps: [Data] = []
        var parameterSets: [Data] = []
        var packetizationMode: Int?
        var profileID: UInt32?
        var levelID: UInt32?
        var minLTR: Int?
        var maxHRDCPB: Int?
        var maxDONDiff: Int?
        var width: Int?
        var height: Int?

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
                    if videoCodec == nil, let last = line.split(separator: " ").last, let pt = Int(last) { payloadType = pt }
                } else if line.hasPrefix("m=audio") {
                    section = .audio
                    // Only expose an audio track once a supported rtpmap is seen below.
                    // Otherwise an unsupported track (e.g. TP-LINK G.711 before its rtpmap)
                    // would be treated as AAC with the wrong payload type, clock rate and
                    // no config.
                    audioPayloadType = nil
                } else {
                    section = .none
                }
                continue
            }

            switch section {
            case .video:
                if line.hasPrefix("a=control:") {
                    control = String(line.dropFirst("a=control:".count))
                } else if line.hasPrefix("a=rtpmap:") {
                    // a=rtpmap:96 H264/90000  or  a=rtpmap:96 H265/90000
                    let value = String(line.dropFirst("a=rtpmap:".count))
                    let parts = value.split(separator: " ")
                    guard parts.count >= 2, let pt = Int(parts[0]) else { continue }
                    let codec = parts[1].split(separator: "/")
                    guard let name = codec.first?.uppercased() else { continue }
                    // First supported video track wins.
                    guard videoCodec == nil else { continue }
                    if name.hasPrefix("H264") {
                        videoCodec = .h264
                        payloadType = pt
                        if codec.count >= 2, let rate = Int(codec[1]) { clockRate = rate }
                    } else if name.hasPrefix("H265") || name.hasPrefix("H.265") {
                        videoCodec = .hevc
                        payloadType = pt
                        if codec.count >= 2, let rate = Int(codec[1]) { clockRate = rate }
                    } else {
                        continue
                    }
                } else if line.hasPrefix("a=fmtp:") {
                    let value = String(line.dropFirst("a=fmtp:".count))
                    let parts = value.split(separator: " ", maxSplits: 1).map(String.init)
                    guard parts.count == 2 else { continue }
                    // fmtp lines for other payload types belong to other tracks.
                    if let payloadType, Int(parts[0]) != payloadType { continue }
                    for rawParameter in parts[1].split(separator: ";") {
                        let parameter = rawParameter.trimmingCharacters(in: .whitespaces)
                        let kv = parameter.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                        guard kv.count == 2 else { continue }
                        switch kv[0].lowercased() {
                        case "packetization-mode":
                            packetizationMode = Int(kv[1])
                        case "sprop-parameter-sets":
                            // H.264: SPS, PPS (possibly more PPS entries).
                            let sets = kv[1].split(separator: ",").compactMap { Data(base64Encoded: String($0)) }
                            if videoCodec == .h264 {
                                if let first = sets.first { sps = [first] }
                                if sets.count > 1 { pps = Array(sets[1...]) }
                                parameterSets = sets
                            } else if videoCodec == .hevc {
                                // Some HEVC cameras use the H.264 key name for VPS/SPS/PPS.
                                applyHEVCInlineParameterSets(sets, vps: &vps, sps: &sps, pps: &pps, parameterSets: &parameterSets)
                            }
                        case "sprop-parameter-sets-inline":
                            // HEVC (RFC 7798): VPS, SPS, PPS in that order.
                            let sets = kv[1].split(separator: ",").compactMap { Data(base64Encoded: String($0)) }
                            applyHEVCInlineParameterSets(sets, vps: &vps, sps: &sps, pps: &pps, parameterSets: &parameterSets)
                        case "profile-id":
                            profileID = UInt32(kv[1], radix: 16)
                        case "level-id":
                            levelID = UInt32(kv[1], radix: 16)
                        case "min-ltr":
                            minLTR = Int(kv[1])
                        case "max-hrd-cpb":
                            maxHRDCPB = Int(kv[1])
                        case "sprop-max-don-diff":
                            maxDONDiff = Int(kv[1])
                        default:
                            break
                        }
                    }
                } else if line.hasPrefix("a=framesize:") {
                    // a=framesize:96 1920-1080
                    if let size = line.split(separator: " ").last?.split(separator: "-"), size.count == 2,
                       let w = Int(size[0]), let h = Int(size[1]) {
                        width = w
                        height = h
                    }
                }

            case .audio:
                if line.hasPrefix("a=control:") {
                    audioControl = String(line.dropFirst("a=control:".count))
                } else if line.hasPrefix("a=rtpmap:") {
                    // a=rtpmap:97 MPEG4-GENERIC/16000[/1]  a=rtpmap:97 opus/48000/2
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
                    } else if name == "OPUS" {
                        // RFC 7587: clock rate is always 48000; channels (1 or 2) is the
                        // third component when present.
                        audioCodec = .opus
                        audioPayloadType = pt
                        audioClockRate = codec.count >= 2 ? Int(codec[1]) ?? 48000 : 48000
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

        guard let payloadType, let videoCodec else { return nil }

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
            control: control,
            payloadType: payloadType,
            clockRate: clockRate,
            sps: sps,
            pps: pps,
            vps: vps,
            codec: videoCodec,
            parameterSets: parameterSets,
            packetizationMode: packetizationMode,
            profileID: profileID,
            levelID: levelID,
            minLTR: minLTR,
            maxHRDCPB: maxHRDCPB,
            maxDONDiff: maxDONDiff,
            width: width,
            height: height,
            audio: audio
        )
    }

    /// Splits an inline HEVC parameter-set list into VPS/SPS/PPS, preferring the NAL
    /// unit type in each entry (32/33/34) and falling back to list position
    /// (VPS, SPS, PPS) when the header cannot be trusted.
    private static func applyHEVCInlineParameterSets(
        _ sets: [Data],
        vps: inout [Data],
        sps: inout [Data],
        pps: inout [Data],
        parameterSets: inout [Data]
    ) {
        guard !sets.isEmpty else { return }
        var parsedVPS: Data?
        var parsedSPS: Data?
        var parsedPPS: Data?
        for set in sets {
            guard let first = set.first else { continue }
            switch (first >> 1) & 0x3F {
            case 32 where parsedVPS == nil: parsedVPS = set
            case 33 where parsedSPS == nil: parsedSPS = set
            case 34 where parsedPPS == nil: parsedPPS = set
            default: break
            }
        }
        if parsedVPS != nil || parsedSPS != nil || parsedPPS != nil {
            if let parsedVPS { vps = [parsedVPS] }
            if let parsedSPS { sps = [parsedSPS] }
            if let parsedPPS { pps = [parsedPPS] }
        } else if sets.count >= 3 {
            vps = [sets[0]]
            sps = [sets[1]]
            pps = [sets[2]]
        } else {
            // Fewer than three entries and no usable headers: keep order as given.
            vps = sets.prefix(1).map { [$0] }.first ?? []
            if sets.count > 1 { sps = [sets[1]] }
            if sets.count > 2 { pps = [sets[2]] }
        }
        parameterSets = sets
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

public extension Data {
    public init?(hexString: String) {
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

    /// Lowercase hex representation (e.g. a SHA-256 fingerprint).
    public var hexString: String {
        map { String(format: "%02x", $0) }.joined()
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
