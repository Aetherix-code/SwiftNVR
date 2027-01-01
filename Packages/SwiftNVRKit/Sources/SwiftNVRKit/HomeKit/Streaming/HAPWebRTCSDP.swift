import Foundation

// MARK: - Errors

/// Errors thrown while building or parsing WebRTC SDP for HKSV 17.99 cameras.
public enum HAPWebRTCSDPError: Error, Equatable, Sendable {
    /// An SDP document was malformed in a way that prevents a usable answer.
    case malformed(String)
    /// An offer had no video media section with an H.264/H.265 `rtpmap`.
    case noVideoPayloadType
}

// MARK: - Codec

/// Video codecs a WebRTC offer can advertise (HKSV 17.99: H.265 mandatory,
/// H.264 when the camera's codec string is not `265`/`hevc`).
public enum HAPWebRTCCodec: Sendable, Equatable, Hashable {
    case h264
    case h265

    /// SDP `rtpmap` encoding name.
    public var sdpName: String {
        switch self {
        case .h264: return "H264"
        case .h265: return "H265"
        }
    }

    /// SDP `fmtp` parameters. H.264 uses the high profile, level 3.1
    /// (`42e01f`) with fused-sequence-packet mode as in HAP streaming.
    /// H.265 uses the RFC 7798 parameters (main profile, level 4.0);
    /// `profile-level-id` is H.264-only and rejects HEVC offers.
    public var fmtp: String {
        switch self {
        case .h264:
            return "profile-level-id=42e01f;level-asymmetry-allowed=1;packetization-mode=1"
        case .h265:
            return "profile-space=0;profile-id=1;level-id=120"
        }
    }

    /// Maps from the 17.99 TLV video codec enum.
    public init(hksv1799 codec: HKSV1799VideoCodec) {
        self = (codec == .h265) ? .h265 : .h264
    }
}

// MARK: - Offer parameters

/// Everything `HAPWebRTCSDP.buildOffer` needs: one video tier (codec,
/// dimensions, frame rate, peak bitrate), the payload types, the local ICE
/// credentials and DTLS fingerprint, and the local ICE candidates.
public struct HAPWebRTCVideoOfferParams: Sendable, Equatable {
    public var codec: HAPWebRTCCodec
    public var width: UInt16
    public var height: UInt16
    public var fps: UInt8
    public var peakBitrateKbps: UInt32
    public var videoPT: UInt8
    public var audioPT: UInt8
    public var iceUfrag: String
    public var icePwd: String
    public var fingerprintSHA256: String
    public var candidates: [String]
    /// SSRCs announced in the `a=ssrc` lines. Zero means "generate one when
    /// building"; callers that also packetize must pass the SSRC they use,
    /// and the low sixteen bits must differ between video and audio.
    public var videoSSRC: UInt32
    public var audioSSRC: UInt32

    public init(
        codec: HAPWebRTCCodec,
        width: UInt16,
        height: UInt16,
        fps: UInt8,
        peakBitrateKbps: UInt32,
        videoPT: UInt8,
        audioPT: UInt8,
        iceUfrag: String,
        icePwd: String,
        fingerprintSHA256: String,
        candidates: [String] = [],
        videoSSRC: UInt32 = 0,
        audioSSRC: UInt32 = 0
    ) {
        self.codec = codec
        self.width = width
        self.height = height
        self.fps = fps
        self.peakBitrateKbps = peakBitrateKbps
        self.videoPT = videoPT
        self.audioPT = audioPT
        self.iceUfrag = iceUfrag
        self.icePwd = icePwd
        self.fingerprintSHA256 = fingerprintSHA256
        self.candidates = candidates
        self.videoSSRC = videoSSRC
        self.audioSSRC = audioSSRC
    }

    /// Builds offer parameters from a supported-stream tier. `HKSV1799VideoStreamTier`
    /// carries only a target (average) bitrate, so `peakBitrateKbps` defaults to it.
    public init(
        tier: HKSV1799VideoStreamTier,
        codec: HAPWebRTCCodec,
        videoPT: UInt8 = HKSV1799Identifiers.videoPayloadType,
        audioPT: UInt8 = HKSV1799Identifiers.audioPayloadType,
        peakBitrateKbps: UInt32? = nil,
        iceUfrag: String,
        icePwd: String,
        fingerprintSHA256: String,
        candidates: [String] = [],
        videoSSRC: UInt32 = 0,
        audioSSRC: UInt32 = 0
    ) {
        self.init(
            codec: codec,
            width: tier.width,
            height: tier.height,
            fps: tier.frameRate,
            peakBitrateKbps: peakBitrateKbps ?? tier.targetBitrateKbps,
            videoPT: videoPT,
            audioPT: audioPT,
            iceUfrag: iceUfrag,
            icePwd: icePwd,
            fingerprintSHA256: fingerprintSHA256,
            candidates: candidates,
            videoSSRC: videoSSRC,
            audioSSRC: audioSSRC
        )
    }
}

// MARK: - Parsed answer

/// One ICE candidate found in a parsed answer, with the media section it
/// belongs to (by `a=mid:` when present, and always by m-line index).
public struct HAPWebRTCRemoteCandidate: Sendable, Equatable, Hashable {
    /// Candidate value after `a=candidate:` (no `candidate:` prefix).
    public var candidate: String
    public var mid: String?
    public var mLineIndex: Int

    public init(candidate: String, mid: String? = nil, mLineIndex: Int) {
        self.candidate = candidate
        self.mid = mid
        self.mLineIndex = mLineIndex
    }

    /// The HAP TLV representation carried next to a Provide Answer write.
    public var iceCandidate: HKSV1799IceCandidate {
        HKSV1799IceCandidate(
            candidate: candidate,
            sdpMid: mid,
            sdpMLineIndex: UInt16(clamping: mLineIndex)
        )
    }
}

/// What a parsed answer says about the offered media sections.
public enum HAPWebRTCAnswerStatus: Sendable, Equatable {
    /// Both sections (or at least video) have a non-zero port.
    case ok
    /// The video section was rejected with port 0.
    case videoRejected
    /// The audio section was rejected with port 0.
    case audioRejected
    /// Both sections were rejected with port 0.
    case allRejected
    /// The SDP had no media sections at all.
    case noMedia
}

/// Result of `HAPWebRTCSDP.parseAnswer(_:)`: the payload types adopted from
/// the answer, the remote DTLS fingerprint and ICE credentials, every remote
/// ICE candidate, and whether the answer is usable.
public struct HAPWebRTCParsedAnswer: Sendable, Equatable {
    public var videoPT: UInt8?
    /// Codec of the selected video payload type, when it is H.264/H.265.
    public var videoCodec: HAPWebRTCCodec?
    public var audioPT: UInt8?
    public var videoMid: String?
    public var audioMid: String?
    public var fingerprintSHA256: String?
    public var iceUfrag: String?
    public var icePwd: String?
    public var candidates: [HAPWebRTCRemoteCandidate]
    public var status: HAPWebRTCAnswerStatus

    public init(
        videoPT: UInt8? = nil,
        videoCodec: HAPWebRTCCodec? = nil,
        audioPT: UInt8? = nil,
        videoMid: String? = nil,
        audioMid: String? = nil,
        fingerprintSHA256: String? = nil,
        iceUfrag: String? = nil,
        icePwd: String? = nil,
        candidates: [HAPWebRTCRemoteCandidate] = [],
        status: HAPWebRTCAnswerStatus = .noMedia
    ) {
        self.videoPT = videoPT
        self.videoCodec = videoCodec
        self.audioPT = audioPT
        self.videoMid = videoMid
        self.audioMid = audioMid
        self.fingerprintSHA256 = fingerprintSHA256
        self.iceUfrag = iceUfrag
        self.icePwd = icePwd
        self.candidates = candidates
        self.status = status
    }

    /// Whether the answer selected a video payload type on a non-rejected
    /// video section. Audio is optional: an answer that rejects only audio
    /// still yields a usable video session.
    public var isUsable: Bool {
        videoPT != nil && status != .videoRejected && status != .allRejected && status != .noMedia
    }
}

// MARK: - SDP

/// Builds the accessory's WebRTC offer and answers a controller's re-offer,
/// and parses controller answers. The shape follows HAP-python
/// `pyhap/media/sdp.py`: a `sendonly`, BUNDLEd H.264/H.265 video plus Opus
/// audio session over `UDP/TLS/RTP/SAVPF`, `ice-lite`, all candidates inline
/// (no trickle), and an `a=rid:1 send` restriction carrying the tier's
/// dimensions, frame rate and peak bitrate. Unknown SDP lines are ignored
/// when parsing.
public enum HAPWebRTCSDP {
    /// Video clock rate (90 kHz).
    public static let videoClockRate = 90_000
    /// Audio clock rate (48 kHz, RFC 7587).
    public static let audioClockRate = 48_000
    /// Video mid of the offer.
    public static let videoMid = "0"
    /// Audio mid of the offer.
    public static let audioMid = "1"
    /// RID identifier of the offer.
    public static let rid = "1"

    // MARK: Offer

    /// Builds an SDP offer for `params`, in the form the away-viewing relay
    /// accepts: one video section with `a=ssrc`, `a=rid` + `a=simulcast`,
    /// RTP feedback, `rtcp-mux` and `sdes` header extensions, then one audio
    /// section. Candidates go in the video section; H.265 carries no `fmtp`.
    public static func buildOffer(params: HAPWebRTCVideoOfferParams) -> String {
        var lines: [String] = [
            "v=0",
            "o=- \(HAPCrypto.randomBytes(8).map { String(format: "%02x", $0) }.joined()) 2 IN IP4 127.0.0.1",
            "s=-",
            "t=0 0",
            "a=group:BUNDLE \(videoMid) \(audioMid)",
            "a=ice-lite",
            "a=ice-ufrag:\(params.iceUfrag)",
            "a=ice-pwd:\(params.icePwd)",
            "a=fingerprint:sha-256 \(params.fingerprintSHA256)",
            "a=setup:actpass",
            "a=rtcp-mux",
        ]
        lines.append(contentsOf: videoSection(params: params, payloadType: params.videoPT, isAnswer: false))
        lines.append(contentsOf: audioSection(params: params, payloadType: params.audioPT, isAnswer: false))
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    /// Convenience offer builder from a supported-stream tier.
    public static func buildOffer(
        tier: HKSV1799VideoStreamTier,
        codec: HAPWebRTCCodec,
        videoPT: UInt8 = HKSV1799Identifiers.videoPayloadType,
        audioPT: UInt8 = HKSV1799Identifiers.audioPayloadType,
        peakBitrateKbps: UInt32? = nil,
        iceUfrag: String,
        icePwd: String,
        fingerprintSHA256: String,
        candidates: [String] = [],
        videoSSRC: UInt32 = 0,
        audioSSRC: UInt32 = 0
    ) -> String {
        buildOffer(params: HAPWebRTCVideoOfferParams(
            tier: tier,
            codec: codec,
            videoPT: videoPT,
            audioPT: audioPT,
            peakBitrateKbps: peakBitrateKbps,
            iceUfrag: iceUfrag,
            icePwd: icePwd,
            fingerprintSHA256: fingerprintSHA256,
            candidates: candidates,
            videoSSRC: videoSSRC,
            audioSSRC: audioSSRC
        ))
    }

    // MARK: Answer to a re-offer

    /// Answers a controller's re-offer section by section: the camera's own
    /// video and audio sections stay send-only, and sections the controller
    /// added for its viewers are received (or left inactive). Throws
    /// `HAPWebRTCSDPError.noVideoPayloadType` when the offer has no usable
    /// video `rtpmap`.
    public static func buildAnswer(offer: String, params input: HAPWebRTCVideoOfferParams) throws -> String {
        var params = input
        let parsed = parseAnswer(offer)
        guard let videoPT = parsed.videoPT else { throw HAPWebRTCSDPError.noVideoPayloadType }
        params.codec = parsed.videoCodec ?? params.codec
        var sections: [[String]] = []
        for line in offer.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n").map(String.init) {
            if line.hasPrefix("m=") {
                sections.append([line])
            } else if !sections.isEmpty {
                sections[sections.count - 1].append(line)
            }
        }
        var mids: [String] = []
        var media: [String] = []
        for (index, section) in sections.enumerated() {
            let mid = section.first { $0.hasPrefix("a=mid:") }.map { String($0.dropFirst(6)) } ?? String(index)
            mids.append(mid)
            if mid == videoMid {
                media.append(contentsOf: videoSection(params: params, payloadType: videoPT, isAnswer: false))
            } else if mid == audioMid {
                media.append(contentsOf: audioSection(params: params, payloadType: parsed.audioPT ?? params.audioPT, isAnswer: false))
            } else {
                let parts = section[0].split(separator: " ").map(String.init)
                let payloadTypes = parts.dropFirst(3)
                media.append(parts.joined(separator: " "))
                media.append("c=IN IP4 0.0.0.0")
                media.append("a=mid:\(mid)")
                media.append(section.contains("a=sendonly") || section.contains("a=sendrecv") ? "a=recvonly" : "a=inactive")
                media.append("a=rtcp-mux")
                media.append(contentsOf: section.filter { line in
                    payloadTypes.contains { line.hasPrefix("a=rtpmap:\($0) ") || line.hasPrefix("a=fmtp:\($0) ") }
                })
            }
        }
        let header = [
            "v=0",
            "o=- \(HAPCrypto.randomBytes(8).map { String(format: "%02x", $0) }.joined()) 2 IN IP4 127.0.0.1",
            "s=-",
            "t=0 0",
            "a=group:BUNDLE \(mids.joined(separator: " "))",
            "a=ice-lite",
            "a=ice-ufrag:\(params.iceUfrag)",
            "a=ice-pwd:\(params.icePwd)",
            "a=fingerprint:sha-256 \(params.fingerprintSHA256)",
            // The camera stays the DTLS server of the established transport.
            "a=setup:passive",
            "a=rtcp-mux",
        ]
        return (header + media).joined(separator: "\r\n") + "\r\n"
    }

    // MARK: Parsing

    /// Parses a controller answer. Unknown lines are tolerated; media-level
    /// ICE/fingerprint attributes fall back to session-level values, and
    /// session-level values fall back to the first media-level occurrence.
    public static func parseAnswer(_ sdp: String) -> HAPWebRTCParsedAnswer {
        struct Section {
            var kind: String = ""
            var port: Int = 0
            var mid: String?
            var rtpmap: [UInt8: (codec: String, clockRate: Int)] = [:]
            var candidates: [String] = []
        }
        var sections: [Section] = []
        var sessionUfrag: String?
        var sessionPwd: String?
        var sessionFingerprint: String?
        var sectionUfrag: String?
        var sectionPwd: String?
        var sectionFingerprint: String?
        var current: Int?

        for rawLine in sdp.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            if line.hasPrefix("m=") {
                let parts = line.dropFirst(2).split(separator: " ", omittingEmptySubsequences: true)
                guard parts.count >= 3, let port = Int(parts[1].split(separator: "/").first ?? "") else { continue }
                var section = Section()
                section.kind = String(parts[0]).lowercased()
                section.port = port
                sections.append(section)
                current = sections.count - 1
                continue
            }
            guard line.hasPrefix("a=") else { continue }
            let body = line.dropFirst(2)
            guard let colon = body.firstIndex(of: ":") else { continue }
            let name = String(body[..<colon])
            let value = String(body[body.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            switch name {
            case "ice-ufrag":
                if current == nil { sessionUfrag = value } else { sectionUfrag = sectionUfrag ?? value }
            case "ice-pwd":
                if current == nil { sessionPwd = value } else { sectionPwd = sectionPwd ?? value }
            case "fingerprint":
                let parts = value.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
                guard parts.count == 2, parts[0].lowercased() == "sha-256" else { continue }
                if current == nil { sessionFingerprint = String(parts[1]) } else { sectionFingerprint = sectionFingerprint ?? String(parts[1]) }
            case "mid":
                if let index = current { sections[index].mid = value }
            case "candidate":
                if let index = current { sections[index].candidates.append(value) }
            case "rtpmap":
                guard let index = current else { continue }
                let parts = value.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
                guard parts.count == 2, let pt = UInt8(parts[0]) else { continue }
                let codecParts = parts[1].split(separator: "/")
                guard let codec = codecParts.first, codecParts.count >= 2, let clock = Int(codecParts[1]) else { continue }
                sections[index].rtpmap[pt] = (String(codec), clock)
            default:
                break // Tolerate unknown attributes.
            }
        }

        func firstPT(in section: Section, codec: String, clockRate: Int) -> UInt8? {
            for (pt, mapping) in section.rtpmap.sorted(by: { $0.key < $1.key }) {
                if mapping.codec.lowercased() == codec.lowercased() && mapping.clockRate == clockRate {
                    return pt
                }
            }
            return nil
        }

        var videoPT: UInt8?
        var videoCodec: HAPWebRTCCodec?
        var audioPT: UInt8?
        var videoMid: String?
        var audioMid: String?
        var candidates: [HAPWebRTCRemoteCandidate] = []
        var videoRejected = false
        var audioRejected = false
        for (index, section) in sections.enumerated() {
            for candidate in section.candidates {
                candidates.append(HAPWebRTCRemoteCandidate(candidate: candidate, mid: section.mid, mLineIndex: index))
            }
            switch section.kind {
            case "video":
                if videoPT == nil {
                    videoMid = section.mid
                    if section.port == 0 {
                        videoRejected = true
                    } else if let pt = firstPT(in: section, codec: "h265", clockRate: videoClockRate)
                        ?? firstPT(in: section, codec: "h264", clockRate: videoClockRate) {
                        videoPT = pt
                        videoCodec = section.rtpmap[pt]?.codec.lowercased() == "h264" ? .h264 : .h265
                    }
                }
            case "audio":
                if audioPT == nil {
                    audioMid = section.mid
                    if section.port == 0 {
                        audioRejected = true
                    } else if let pt = firstPT(in: section, codec: "opus", clockRate: audioClockRate) {
                        audioPT = pt
                    }
                }
            default:
                break
            }
        }

        let status: HAPWebRTCAnswerStatus
        if sections.isEmpty {
            status = .noMedia
        } else if videoRejected && audioRejected {
            status = .allRejected
        } else if videoRejected {
            status = .videoRejected
        } else if audioRejected {
            status = .audioRejected
        } else {
            status = .ok
        }

        return HAPWebRTCParsedAnswer(
            videoPT: videoPT,
            videoCodec: videoCodec,
            audioPT: audioPT,
            videoMid: videoMid,
            audioMid: audioMid,
            fingerprintSHA256: sessionFingerprint ?? sectionFingerprint,
            iceUfrag: sessionUfrag ?? sectionUfrag,
            icePwd: sessionPwd ?? sectionPwd,
            candidates: candidates,
            status: status
        )
    }

    // MARK: Sections

    private static func candidateLines(_ candidates: [String]) -> [String] {
        var lines: [String] = []
        for candidate in candidates {
            let value = candidate
                .trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "a=candidate:", with: "")
                .replacingOccurrences(of: "candidate:", with: "")
            guard !value.isEmpty, !value.contains("\r"), !value.contains("\n") else { continue }
            lines.append("a=candidate:\(value)")
        }
        if !lines.isEmpty { lines.append("a=end-of-candidates") }
        return lines
    }

    private static func videoSection(params: HAPWebRTCVideoOfferParams, payloadType: UInt8, isAnswer: Bool) -> [String] {
        var lines: [String] = [
            "m=video 9 UDP/TLS/RTP/SAVPF \(payloadType)",
            "c=IN IP4 0.0.0.0",
            "a=mid:\(videoMid)",
            isAnswer ? "a=recvonly" : "a=sendonly",
            "a=rtcp-mux",
            "a=rtpmap:\(payloadType) \(params.codec.sdpName)/\(videoClockRate)",
        ]
        if params.codec == .h264 {
            lines.append("a=fmtp:\(payloadType) \(params.codec.fmtp)")
        }
        lines.append(contentsOf: [
            "a=rtcp-fb:\(payloadType) nack",
            "a=rtcp-fb:\(payloadType) nack pli",
            "a=rtcp-fb:\(payloadType) ccm fir",
            "a=extmap:1 urn:ietf:params:rtp-hdrext:sdes:mid",
            "a=extmap:2 urn:ietf:params:rtp-hdrext:sdes:rtp-stream-id",
            isAnswer
                ? "a=rid:\(rid) recv"
                : "a=rid:\(rid) send max-width=\(params.width);max-height=\(params.height);max-fps=\(params.fps);max-br=\(params.peakBitrateKbps * 1000)",
            isAnswer ? "a=simulcast:recv \(rid)" : "a=simulcast:send \(rid)",
            "a=ssrc:\(params.videoSSRC == 0 ? HAPRTPRandom.uint32() : params.videoSSRC) cname:camera",
        ])
        if !isAnswer {
            lines.append(contentsOf: candidateLines(params.candidates))
        }
        return lines
    }

    private static func audioSection(params: HAPWebRTCVideoOfferParams, payloadType: UInt8, isAnswer: Bool) -> [String] {
        [
            "m=audio 9 UDP/TLS/RTP/SAVPF \(payloadType)",
            "c=IN IP4 0.0.0.0",
            "a=mid:\(audioMid)",
            isAnswer ? "a=recvonly" : "a=sendonly",
            "a=rtcp-mux",
            "a=rtpmap:\(payloadType) opus/\(audioClockRate)",
            "a=fmtp:\(payloadType) minptime=20;useinbandfec=0",
            "a=extmap:1 urn:ietf:params:rtp-hdrext:sdes:mid",
            "a=extmap:2 urn:ietf:params:rtp-hdrext:sdes:rtp-stream-id",
            "a=ssrc:\(params.audioSSRC == 0 ? HAPRTPRandom.uint32() : params.audioSSRC) cname:camera",
        ]
    }
}

// MARK: - ICE candidates

/// Host ICE candidate generation (RFC 5245 section 4.1.1.1 foundations).
/// Pure: the caller supplies the local address(es) and port; no socket
/// probing is done here.
public enum HAPWebRTCICE {
    /// IPv4 host foundation (0x7F000001, as in RFC 5245's example).
    public static let ipv4HostFoundation = 2_130_706_431
    /// IPv6 host foundation.
    public static let ipv6HostFoundation = 1_694_498_815

    /// One host candidate line (with `candidate:` prefix) for `localAddress`.
    public static func gatherHostCandidates(localAddress: String, port: UInt16) -> [String] {
        gatherHostCandidates(localAddresses: [localAddress], port: port)
    }

    /// One host candidate line per local address, in the order given.
    public static func gatherHostCandidates(localAddresses: [String], port: UInt16) -> [String] {
        localAddresses.compactMap { address in
            let trimmed = address.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }
            let foundation = trimmed.contains(":") ? ipv6HostFoundation : ipv4HostFoundation
            return "candidate:1 1 UDP \(foundation) \(trimmed) \(port) typ host"
        }
    }
}
