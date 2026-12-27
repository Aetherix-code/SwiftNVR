import Foundation

// MARK: - TLV tags

/// TLV8 type tags used by the legacy `CameraRTPStreamManagement` streaming characteristics
/// (HAP spec sections 9.91, 9.92, 9.101 and 11.6).
///
/// Multi-byte integers are little-endian on the wire. Nested TLVs are regular TLV8 blobs stored
/// as the value of their parent item.
public enum HAPLegacyStreamingTLV {
    // Setup Endpoints (characteristic 0x118), request and response share tags 0x01 and 0x03...0x05.
    public static let sessionID: UInt8 = 0x01
    public static let setupStatus: UInt8 = 0x02
    public static let address: UInt8 = 0x03
    public static let videoSRTPParameters: UInt8 = 0x04
    public static let audioSRTPParameters: UInt8 = 0x05
    public static let videoSSRC: UInt8 = 0x06
    public static let audioSSRC: UInt8 = 0x07

    // Address (nested TLV, same layout for Controller Address and Accessory Address).
    public static let addressIPVersion: UInt8 = 0x01
    public static let addressIPAddress: UInt8 = 0x02
    public static let addressVideoRTPPort: UInt8 = 0x03
    public static let addressAudioRTPPort: UInt8 = 0x04

    // SRTP parameters (nested TLV).
    public static let srtpCryptoSuite: UInt8 = 0x01
    public static let srtpMasterKey: UInt8 = 0x02
    public static let srtpMasterSalt: UInt8 = 0x03

    // Selected RTP Stream Configuration (characteristic 0x117).
    public static let sessionControl: UInt8 = 0x01
    public static let selectedVideoParameters: UInt8 = 0x02
    public static let selectedAudioParameters: UInt8 = 0x03

    // Session Control (nested TLV).
    public static let sessionControlSessionID: UInt8 = 0x01
    public static let sessionControlCommand: UInt8 = 0x02

    // Selected Video Parameters (nested TLV).
    public static let videoCodecType: UInt8 = 0x01
    public static let videoCodecParameters: UInt8 = 0x02
    public static let videoAttributes: UInt8 = 0x03
    public static let videoRTPParameters: UInt8 = 0x04

    // Video Codec Parameters (nested TLV).
    public static let videoCodecProfileID: UInt8 = 0x01
    public static let videoCodecLevel: UInt8 = 0x02
    public static let videoCodecPacketizationMode: UInt8 = 0x03
    public static let videoCodecCVOEnabled: UInt8 = 0x04
    public static let videoCodecCVOID: UInt8 = 0x05

    // Video Attributes (nested TLV).
    public static let videoWidth: UInt8 = 0x01
    public static let videoHeight: UInt8 = 0x02
    public static let videoFrameRate: UInt8 = 0x03

    // Selected Audio Parameters (nested TLV).
    public static let audioCodecType: UInt8 = 0x01
    public static let audioCodecParameters: UInt8 = 0x02
    public static let audioRTPParameters: UInt8 = 0x03
    public static let audioComfortNoise: UInt8 = 0x04

    // Audio Codec Parameters (nested TLV).
    public static let audioChannelCount: UInt8 = 0x01
    public static let audioBitrateMode: UInt8 = 0x02
    public static let audioSampleRate: UInt8 = 0x03
    public static let audioPacketTime: UInt8 = 0x04

    // Video and Audio RTP Parameters (nested TLV). Tag 0x05 is video-only, 0x06 audio-only.
    public static let rtpPayloadType: UInt8 = 0x01
    public static let rtpSSRC: UInt8 = 0x02
    public static let rtpMaximumBitrate: UInt8 = 0x03
    public static let rtpMinimumRTCPInterval: UInt8 = 0x04
    public static let rtpMaximumMTU: UInt8 = 0x05
    public static let rtpComfortNoisePayloadType: UInt8 = 0x06

    // Streaming Status (characteristic 0x120).
    public static let streamingStatus: UInt8 = 0x01
}

// MARK: - Errors

/// Malformed or incomplete legacy streaming TLVs.
public enum HAPLegacyStreamingProtocolError: Error, Equatable, Sendable {
    /// The outer or a nested value was not valid TLV8.
    case malformedTLV
    /// A required item was not present (or was present but empty).
    case missingField(String, tag: UInt8)
    /// An item had a value outside the protocol's defined range.
    case invalidField(String, tag: UInt8)
    /// An item's value had an unexpected byte count.
    case invalidLength(field: String, expected: Int, actual: Int)
}

// MARK: - Simple enumerations

/// IP address version in the address TLV.
public enum HAPLegacyIPVersion: UInt8, Sendable, Equatable {
    case ipv4 = 0
    case ipv6 = 1
}

/// Status in the accessory's Setup Endpoints read response.
public enum HAPLegacySetupStatus: UInt8, Sendable, Equatable {
    case success = 0
    case busy = 1
    case error = 2
}

/// Value of the `StreamingStatus` characteristic.
public enum HAPLegacyStreamingState: UInt8, Sendable, Equatable {
    case available = 0
    case inUse = 1
    case unavailable = 2
}

/// Session Control command in `SelectedRTPStreamConfiguration`.
public enum HAPLegacyStreamCommand: UInt8, Sendable, Equatable {
    case end = 0
    case start = 1
    case suspend = 2
    case resume = 3
    case reconfigure = 4
}

// MARK: - Address

/// Controller or accessory address TLV (ip version, textual IP address, video/audio RTP ports).
public struct HAPLegacyEndpointAddress: Sendable, Equatable {
    public var ipVersion: HAPLegacyIPVersion
    /// Numeric IPv4 or IPv6 address in textual form (e.g. `"192.168.1.20"` or `"fd00::1"`).
    public var address: String
    /// Port receiving the video RTP stream.
    public var videoRTPPort: UInt16
    /// Port receiving the audio RTP stream. Must be present even if audio and video share a port.
    public var audioRTPPort: UInt16

    public init(ipVersion: HAPLegacyIPVersion, address: String, videoRTPPort: UInt16, audioRTPPort: UInt16) {
        self.ipVersion = ipVersion
        self.address = address
        self.videoRTPPort = videoRTPPort
        self.audioRTPPort = audioRTPPort
    }

    /// Creates an address, inferring the IP version from the textual address (":" means IPv6).
    public init(address: String, videoRTPPort: UInt16, audioRTPPort: UInt16) {
        self.init(
            ipVersion: address.contains(":") ? .ipv6 : .ipv4,
            address: address,
            videoRTPPort: videoRTPPort,
            audioRTPPort: audioRTPPort
        )
    }

    public var isIPv6: Bool { ipVersion == .ipv6 }

    /// Nested TLV8 value: `0x01` IP version (1 byte), `0x02` IP address (UTF-8 string),
    /// `0x03` video RTP port (uint16 LE), `0x04` audio RTP port (uint16 LE).
    public var encodedTLV: Data {
        TLV8([
            TLV8.Item(type: HAPLegacyStreamingTLV.addressIPVersion, value: Data([ipVersion.rawValue])),
            TLV8.Item(type: HAPLegacyStreamingTLV.addressIPAddress, string: address),
            TLV8.Item(type: HAPLegacyStreamingTLV.addressVideoRTPPort, value: littleEndian(videoRTPPort)),
            TLV8.Item(type: HAPLegacyStreamingTLV.addressAudioRTPPort, value: littleEndian(audioRTPPort)),
        ]).encoded
    }

    public init(tlv data: Data) throws {
        let tlv = try decodeTLV(data)
        let versionByte = try requiredByte(tlv, HAPLegacyStreamingTLV.addressIPVersion, "IP address version")
        guard let version = HAPLegacyIPVersion(rawValue: versionByte) else {
            throw HAPLegacyStreamingProtocolError.invalidField("IP address version", tag: HAPLegacyStreamingTLV.addressIPVersion)
        }
        let addressData = try required(tlv, HAPLegacyStreamingTLV.addressIPAddress, "IP address")
        guard let address = String(data: addressData, encoding: .utf8), !address.isEmpty else {
            throw HAPLegacyStreamingProtocolError.invalidField("IP address", tag: HAPLegacyStreamingTLV.addressIPAddress)
        }
        let videoPort = try requiredUInt16(tlv, HAPLegacyStreamingTLV.addressVideoRTPPort, "Video RTP port")
        let audioPort = try requiredUInt16(tlv, HAPLegacyStreamingTLV.addressAudioRTPPort, "Audio RTP port")
        self.init(ipVersion: version, address: address, videoRTPPort: videoPort, audioRTPPort: audioPort)
    }
}

// MARK: - SRTP parameters

/// SRTP parameters TLV: crypto suite, master key and master salt for one stream.
public struct HAPLegacySRTPParameters: Sendable, Equatable {
    public var cryptoSuite: HAPSRTPCryptoSuite
    /// 16 bytes for AES_CM_128_HMAC_SHA1_80; empty when the suite is disabled.
    public var masterKey: Data
    /// 14 bytes for AES_CM_128_HMAC_SHA1_80; empty when the suite is disabled.
    public var masterSalt: Data

    public init(cryptoSuite: HAPSRTPCryptoSuite = .aesCM128HMACSHA1_80, masterKey: Data, masterSalt: Data) {
        self.cryptoSuite = cryptoSuite
        self.masterKey = masterKey
        self.masterSalt = masterSalt
    }

    /// Fresh random AES_CM_128_HMAC_SHA1_80 key material (16-byte key, 14-byte salt).
    public static func random() -> HAPLegacySRTPParameters {
        HAPLegacySRTPParameters(
            cryptoSuite: .aesCM128HMACSHA1_80,
            masterKey: HAPCrypto.randomBytes(HAPSRTPKeys.masterKeyLength),
            masterSalt: HAPCrypto.randomBytes(HAPSRTPKeys.masterSaltLength)
        )
    }

    /// SRTP session keys for this parameter set, or nil when SRTP is disabled or key material is
    /// missing/malformed.
    public var srtpKeys: HAPSRTPKeys? {
        try? HAPSRTPKeys(masterKey: masterKey, masterSalt: masterSalt, cryptoSuite: cryptoSuite)
    }

    /// Nested TLV8 value: `0x01` crypto suite (1 byte), `0x02` master key, `0x03` master salt.
    /// A disabled suite encodes empty key and salt items as required by the HAP specification.
    public var encodedTLV: Data {
        var items: [TLV8.Item] = [
            TLV8.Item(type: HAPLegacyStreamingTLV.srtpCryptoSuite, value: Data([cryptoSuite.rawValue])),
        ]
        if cryptoSuite == .disabled {
            items.append(TLV8.Item(type: HAPLegacyStreamingTLV.srtpMasterKey, value: Data()))
            items.append(TLV8.Item(type: HAPLegacyStreamingTLV.srtpMasterSalt, value: Data()))
        } else {
            items.append(TLV8.Item(type: HAPLegacyStreamingTLV.srtpMasterKey, value: masterKey))
            items.append(TLV8.Item(type: HAPLegacyStreamingTLV.srtpMasterSalt, value: masterSalt))
        }
        return TLV8(items).encoded
    }

    public init(tlv data: Data) throws {
        let tlv = try decodeTLV(data)
        let suiteByte = try requiredByte(tlv, HAPLegacyStreamingTLV.srtpCryptoSuite, "SRTP crypto suite")
        guard let suite = HAPSRTPCryptoSuite(rawValue: suiteByte) else {
            throw HAPLegacyStreamingProtocolError.invalidField("SRTP crypto suite", tag: HAPLegacyStreamingTLV.srtpCryptoSuite)
        }
        let key = tlv.value(ofType: HAPLegacyStreamingTLV.srtpMasterKey) ?? Data()
        let salt = tlv.value(ofType: HAPLegacyStreamingTLV.srtpMasterSalt) ?? Data()
        self.init(cryptoSuite: suite, masterKey: key, masterSalt: salt)
    }
}

// MARK: - Setup Endpoints

/// Controller write to `SetupEndpoints` (characteristic `0x118`).
///
/// Top-level TLV8:
/// - `0x01` Session ID (16-byte UUID)
/// - `0x03` Controller Address (``HAPLegacyEndpointAddress``)
/// - `0x04` SRTP Parameters for Video (``HAPLegacySRTPParameters``)
/// - `0x05` SRTP Parameters for Audio (``HAPLegacySRTPParameters``)
public struct HAPLegacySetupEndpointsRequest: Sendable, Equatable {
    public var sessionID: UUID
    public var controllerAddress: HAPLegacyEndpointAddress
    public var videoSRTP: HAPLegacySRTPParameters
    public var audioSRTP: HAPLegacySRTPParameters

    public init(
        sessionID: UUID,
        controllerAddress: HAPLegacyEndpointAddress,
        videoSRTP: HAPLegacySRTPParameters,
        audioSRTP: HAPLegacySRTPParameters
    ) {
        self.sessionID = sessionID
        self.controllerAddress = controllerAddress
        self.videoSRTP = videoSRTP
        self.audioSRTP = audioSRTP
    }

    public var encodedTLV: Data {
        TLV8([
            TLV8.Item(type: HAPLegacyStreamingTLV.sessionID, value: sessionID.hapBytes),
            TLV8.Item(type: HAPLegacyStreamingTLV.address, value: controllerAddress.encodedTLV),
            TLV8.Item(type: HAPLegacyStreamingTLV.videoSRTPParameters, value: videoSRTP.encodedTLV),
            TLV8.Item(type: HAPLegacyStreamingTLV.audioSRTPParameters, value: audioSRTP.encodedTLV),
        ]).encoded
    }

    public init(tlv data: Data) throws {
        let tlv = try decodeTLV(data)
        let sessionData = try required(tlv, HAPLegacyStreamingTLV.sessionID, "Session ID")
        guard let sessionID = UUID(hapBytes: sessionData) else {
            throw HAPLegacyStreamingProtocolError.invalidLength(field: "Session ID", expected: 16, actual: sessionData.count)
        }
        let addressData = try required(tlv, HAPLegacyStreamingTLV.address, "Controller Address")
        let videoData = try required(tlv, HAPLegacyStreamingTLV.videoSRTPParameters, "SRTP Parameters for Video")
        let audioData = try required(tlv, HAPLegacyStreamingTLV.audioSRTPParameters, "SRTP Parameters for Audio")
        self.init(
            sessionID: sessionID,
            controllerAddress: try HAPLegacyEndpointAddress(tlv: addressData),
            videoSRTP: try HAPLegacySRTPParameters(tlv: videoData),
            audioSRTP: try HAPLegacySRTPParameters(tlv: audioData)
        )
    }
}

/// Accessory read response for `SetupEndpoints` (characteristic `0x118`).
///
/// Top-level TLV8:
/// - `0x01` Session ID (16 bytes; omitted when no write has been received yet)
/// - `0x02` Status (1 byte: 0 success, 1 busy, 2 error)
/// - `0x03` Accessory Address (same layout as the controller address)
/// - `0x04` SRTP Parameters for Video (accessory-generated key and salt)
/// - `0x05` SRTP Parameters for Audio (accessory-generated key and salt)
/// - `0x06` SynchronizationSource for Video (uint32 LE)
/// - `0x07` SynchronizationSource for Audio (uint32 LE)
///
/// A refusal carries only the Session ID (when known) and the status.
public struct HAPLegacySetupEndpointsResponse: Sendable, Equatable {
    public var sessionID: UUID?
    public var status: HAPLegacySetupStatus
    public var accessoryAddress: HAPLegacyEndpointAddress?
    public var videoSRTP: HAPLegacySRTPParameters?
    public var audioSRTP: HAPLegacySRTPParameters?
    public var videoSSRC: UInt32?
    public var audioSSRC: UInt32?

    public init(
        sessionID: UUID?,
        status: HAPLegacySetupStatus,
        accessoryAddress: HAPLegacyEndpointAddress? = nil,
        videoSRTP: HAPLegacySRTPParameters? = nil,
        audioSRTP: HAPLegacySRTPParameters? = nil,
        videoSSRC: UInt32? = nil,
        audioSSRC: UInt32? = nil
    ) {
        self.sessionID = sessionID
        self.status = status
        self.accessoryAddress = accessoryAddress
        self.videoSRTP = videoSRTP
        self.audioSRTP = audioSRTP
        self.videoSSRC = videoSSRC
        self.audioSSRC = audioSSRC
    }

    /// Read response before any controller write: `Status = Error` with no session identifier.
    public static let notConfigured = HAPLegacySetupEndpointsResponse(sessionID: nil, status: .error)

    /// Builds the accessory's successful reply to a controller's `SetupEndpoints` request.
    ///
    /// Fresh random SRTP key material (16-byte key + 14-byte salt per stream) and random 32-bit
    /// SSRCs are generated unless explicit values are supplied. The controller uses the SRTP
    /// parameters from this read response to decrypt the accessory's video and audio streams
    /// (and may use them for talkback in the other direction), so the streamer must protect its
    /// packets with exactly the keys returned here. Some camera implementations (HAP-python,
    /// homebridge-camera-ffmpeg) instead echo the controller's request key material; pass
    /// `videoSRTP: request.videoSRTP, audioSRTP: request.audioSRTP` to do the same.
    ///
    /// The controller's address and ports are echoed when `accessoryAddress` is nil: that suits
    /// send-only accessories that never listen for controller RTCP or talkback. An accessory
    /// that does receive RTCP or talkback (homebridge-camera-ffmpeg returns its local return
    /// ports) should pass its own address and listening ports here; the IP version must match the
    /// controller address version.
    ///
    /// Remember to configure the streamer with the returned ``videoSSRC`` and ``audioSSRC`` and
    /// with ``videoSRTP``/``audioSRTP`` key material so RTP packets use the negotiated values.
    public static func respond(
        to request: HAPLegacySetupEndpointsRequest,
        accessoryAddress: HAPLegacyEndpointAddress? = nil,
        videoSRTP: HAPLegacySRTPParameters? = nil,
        audioSRTP: HAPLegacySRTPParameters? = nil,
        videoSSRC: UInt32? = nil,
        audioSSRC: UInt32? = nil
    ) -> HAPLegacySetupEndpointsResponse {
        let echoed = HAPLegacyEndpointAddress(
            ipVersion: request.controllerAddress.ipVersion,
            address: request.controllerAddress.address,
            videoRTPPort: request.controllerAddress.videoRTPPort,
            audioRTPPort: request.controllerAddress.audioRTPPort
        )
        return HAPLegacySetupEndpointsResponse(
            sessionID: request.sessionID,
            status: .success,
            accessoryAddress: accessoryAddress ?? echoed,
            videoSRTP: videoSRTP ?? .random(),
            audioSRTP: audioSRTP ?? .random(),
            videoSSRC: videoSSRC ?? HAPRTPRandom.uint32(),
            audioSSRC: audioSSRC ?? HAPRTPRandom.uint32()
        )
    }

    /// Builds a refusal reply carrying the session ID and `Busy` or `Error`.
    public static func refuse(
        _ request: HAPLegacySetupEndpointsRequest,
        status: HAPLegacySetupStatus = .busy
    ) -> HAPLegacySetupEndpointsResponse {
        HAPLegacySetupEndpointsResponse(sessionID: request.sessionID, status: status)
    }

    /// Encodes the present fields in HAP tag order.
    public var encodedTLV: Data {
        var items: [TLV8.Item] = []
        if let sessionID {
            items.append(TLV8.Item(type: HAPLegacyStreamingTLV.sessionID, value: sessionID.hapBytes))
        }
        items.append(TLV8.Item(type: HAPLegacyStreamingTLV.setupStatus, value: Data([status.rawValue])))
        if let accessoryAddress {
            items.append(TLV8.Item(type: HAPLegacyStreamingTLV.address, value: accessoryAddress.encodedTLV))
        }
        if let videoSRTP {
            items.append(TLV8.Item(type: HAPLegacyStreamingTLV.videoSRTPParameters, value: videoSRTP.encodedTLV))
        }
        if let audioSRTP {
            items.append(TLV8.Item(type: HAPLegacyStreamingTLV.audioSRTPParameters, value: audioSRTP.encodedTLV))
        }
        if let videoSSRC {
            items.append(TLV8.Item(type: HAPLegacyStreamingTLV.videoSSRC, value: littleEndian(videoSSRC)))
        }
        if let audioSSRC {
            items.append(TLV8.Item(type: HAPLegacyStreamingTLV.audioSSRC, value: littleEndian(audioSSRC)))
        }
        return TLV8(items).encoded
    }

    public init(tlv data: Data) throws {
        let tlv = try decodeTLV(data)
        let statusByte = try requiredByte(tlv, HAPLegacyStreamingTLV.setupStatus, "Status")
        guard let status = HAPLegacySetupStatus(rawValue: statusByte) else {
            throw HAPLegacyStreamingProtocolError.invalidField("Status", tag: HAPLegacyStreamingTLV.setupStatus)
        }
        let sessionID: UUID?
        if let sessionData = tlv.value(ofType: HAPLegacyStreamingTLV.sessionID) {
            guard let parsed = UUID(hapBytes: sessionData) else {
                throw HAPLegacyStreamingProtocolError.invalidLength(field: "Session ID", expected: 16, actual: sessionData.count)
            }
            sessionID = parsed
        } else {
            sessionID = nil
        }
        let accessoryAddress = try tlv.value(ofType: HAPLegacyStreamingTLV.address).map { try HAPLegacyEndpointAddress(tlv: $0) }
        let videoSRTP = try tlv.value(ofType: HAPLegacyStreamingTLV.videoSRTPParameters).map { try HAPLegacySRTPParameters(tlv: $0) }
        let audioSRTP = try tlv.value(ofType: HAPLegacyStreamingTLV.audioSRTPParameters).map { try HAPLegacySRTPParameters(tlv: $0) }
        let videoSSRC = try tlv.value(ofType: HAPLegacyStreamingTLV.videoSSRC).map { try uint32($0, "SynchronizationSource for Video", HAPLegacyStreamingTLV.videoSSRC) }
        let audioSSRC = try tlv.value(ofType: HAPLegacyStreamingTLV.audioSSRC).map { try uint32($0, "SynchronizationSource for Audio", HAPLegacyStreamingTLV.audioSSRC) }

        if status == .success {
            guard let sessionID else {
                throw HAPLegacyStreamingProtocolError.missingField("Session ID", tag: HAPLegacyStreamingTLV.sessionID)
            }
            guard let accessoryAddress else {
                throw HAPLegacyStreamingProtocolError.missingField("Accessory Address", tag: HAPLegacyStreamingTLV.address)
            }
            guard let videoSRTP else {
                throw HAPLegacyStreamingProtocolError.missingField("SRTP Parameters for Video", tag: HAPLegacyStreamingTLV.videoSRTPParameters)
            }
            guard let audioSRTP else {
                throw HAPLegacyStreamingProtocolError.missingField("SRTP Parameters for Audio", tag: HAPLegacyStreamingTLV.audioSRTPParameters)
            }
            guard let videoSSRC else {
                throw HAPLegacyStreamingProtocolError.missingField("SynchronizationSource for Video", tag: HAPLegacyStreamingTLV.videoSSRC)
            }
            guard let audioSSRC else {
                throw HAPLegacyStreamingProtocolError.missingField("SynchronizationSource for Audio", tag: HAPLegacyStreamingTLV.audioSSRC)
            }
            self.init(
                sessionID: sessionID,
                status: status,
                accessoryAddress: accessoryAddress,
                videoSRTP: videoSRTP,
                audioSRTP: audioSRTP,
                videoSSRC: videoSSRC,
                audioSSRC: audioSSRC
            )
        } else {
            self.init(
                sessionID: sessionID,
                status: status,
                accessoryAddress: accessoryAddress,
                videoSRTP: videoSRTP,
                audioSRTP: audioSRTP,
                videoSSRC: videoSSRC,
                audioSSRC: audioSSRC
            )
        }
    }
}

// MARK: - Streaming Status

/// `StreamingStatus` characteristic value (characteristic `0x120`): one TLV item `0x01` with a
/// single status byte.
public struct HAPLegacyStreamingStatus: Sendable, Equatable {
    public var state: HAPLegacyStreamingState

    public init(state: HAPLegacyStreamingState) {
        self.state = state
    }

    public static let available = HAPLegacyStreamingStatus(state: .available)
    public static let inUse = HAPLegacyStreamingStatus(state: .inUse)
    public static let unavailable = HAPLegacyStreamingStatus(state: .unavailable)

    public var encodedTLV: Data {
        TLV8([TLV8.Item(type: HAPLegacyStreamingTLV.streamingStatus, value: Data([state.rawValue]))]).encoded
    }

    public init(tlv data: Data) throws {
        let tlv = try decodeTLV(data)
        let byte = try requiredByte(tlv, HAPLegacyStreamingTLV.streamingStatus, "Status")
        guard let state = HAPLegacyStreamingState(rawValue: byte) else {
            throw HAPLegacyStreamingProtocolError.invalidField("Status", tag: HAPLegacyStreamingTLV.streamingStatus)
        }
        self.init(state: state)
    }
}

// MARK: - Selected RTP Stream Configuration

/// Session Control nested TLV (top-level tag `0x01` of `SelectedRTPStreamConfiguration`):
/// session identifier (`0x01`, 16 bytes) and command (`0x02`, 1 byte).
public struct HAPLegacySessionControl: Sendable, Equatable {
    public var sessionID: UUID
    public var command: HAPLegacyStreamCommand

    public init(sessionID: UUID, command: HAPLegacyStreamCommand) {
        self.sessionID = sessionID
        self.command = command
    }

    public var encodedTLV: Data {
        TLV8([
            TLV8.Item(type: HAPLegacyStreamingTLV.sessionControlSessionID, value: sessionID.hapBytes),
            TLV8.Item(type: HAPLegacyStreamingTLV.sessionControlCommand, value: Data([command.rawValue])),
        ]).encoded
    }

    public init(tlv data: Data) throws {
        let tlv = try decodeTLV(data)
        let sessionData = try required(tlv, HAPLegacyStreamingTLV.sessionControlSessionID, "Session Identifier")
        guard let sessionID = UUID(hapBytes: sessionData) else {
            throw HAPLegacyStreamingProtocolError.invalidLength(field: "Session Identifier", expected: 16, actual: sessionData.count)
        }
        let commandByte = try requiredByte(tlv, HAPLegacyStreamingTLV.sessionControlCommand, "Command")
        guard let command = HAPLegacyStreamCommand(rawValue: commandByte) else {
            throw HAPLegacyStreamingProtocolError.invalidField("Command", tag: HAPLegacyStreamingTLV.sessionControlCommand)
        }
        self.init(sessionID: sessionID, command: command)
    }
}

/// RTP parameters nested TLV (video tag `0x04`, audio tag `0x03` inside the Selected Video/Audio
/// Parameters TLVs).
///
/// - `0x01` Payload type (uint8)
/// - `0x02` Synchronization source (uint32 LE)
/// - `0x03` Maximum bitrate in kbps, averaged over 1 second (uint16 LE)
/// - `0x04` Minimum RTCP interval in seconds (IEEE 754 float32 LE)
/// - `0x05` Maximum MTU in bytes (uint16 LE, video only; omitted by controllers that want the default)
/// - `0x06` Comfort noise payload type (uint8, audio only, when comfort noise was selected)
public struct HAPLegacyRTPParameters: Sendable, Equatable {
    public var payloadType: UInt8
    public var ssrc: UInt32
    /// Maximum bitrate in kbps.
    public var maximumBitrate: UInt16
    /// Minimum RTCP interval in seconds.
    public var minimumRTCPInterval: Float32
    /// Maximum RTP packet MTU requested by the controller (video only).
    public var maximumMTU: UInt16?
    /// Comfort noise payload type (audio only).
    public var comfortNoisePayloadType: UInt8?

    public init(
        payloadType: UInt8,
        ssrc: UInt32,
        maximumBitrate: UInt16,
        minimumRTCPInterval: Float32,
        maximumMTU: UInt16? = nil,
        comfortNoisePayloadType: UInt8? = nil
    ) {
        self.payloadType = payloadType
        self.ssrc = ssrc
        self.maximumBitrate = maximumBitrate
        self.minimumRTCPInterval = minimumRTCPInterval
        self.maximumMTU = maximumMTU
        self.comfortNoisePayloadType = comfortNoisePayloadType
    }

    public var encodedTLV: Data {
        var items: [TLV8.Item] = [
            TLV8.Item(type: HAPLegacyStreamingTLV.rtpPayloadType, value: Data([payloadType])),
            TLV8.Item(type: HAPLegacyStreamingTLV.rtpSSRC, value: littleEndian(ssrc)),
            TLV8.Item(type: HAPLegacyStreamingTLV.rtpMaximumBitrate, value: littleEndian(maximumBitrate)),
            TLV8.Item(type: HAPLegacyStreamingTLV.rtpMinimumRTCPInterval, value: littleEndian(minimumRTCPInterval)),
        ]
        if let maximumMTU {
            items.append(TLV8.Item(type: HAPLegacyStreamingTLV.rtpMaximumMTU, value: littleEndian(maximumMTU)))
        }
        if let comfortNoisePayloadType {
            items.append(TLV8.Item(type: HAPLegacyStreamingTLV.rtpComfortNoisePayloadType, value: Data([comfortNoisePayloadType])))
        }
        return TLV8(items).encoded
    }

    public init(tlv data: Data) throws {
        let tlv = try decodeTLV(data)
        let payloadType = try requiredByte(tlv, HAPLegacyStreamingTLV.rtpPayloadType, "Payload type")
        guard payloadType <= 127 else {
            throw HAPLegacyStreamingProtocolError.invalidField("Payload type", tag: HAPLegacyStreamingTLV.rtpPayloadType)
        }
        let ssrc = try requiredUInt32(tlv, HAPLegacyStreamingTLV.rtpSSRC, "SynchronizationSource")
        let bitrate = try requiredUInt16(tlv, HAPLegacyStreamingTLV.rtpMaximumBitrate, "Maximum Bitrate")
        let rtcpInterval = try requiredFloat32(tlv, HAPLegacyStreamingTLV.rtpMinimumRTCPInterval, "Minimum RTCP interval")
        let mtu = try optionalUInt16(tlv, HAPLegacyStreamingTLV.rtpMaximumMTU, "Max MTU")
        let comfortNoise = try optionalByte(tlv, HAPLegacyStreamingTLV.rtpComfortNoisePayloadType, "Comfort Noise Payload Type")
        self.init(
            payloadType: payloadType,
            ssrc: ssrc,
            maximumBitrate: bitrate,
            minimumRTCPInterval: rtcpInterval,
            maximumMTU: mtu,
            comfortNoisePayloadType: comfortNoise
        )
    }
}

/// Selected Video Parameters nested TLV (top-level tag `0x02`).
///
/// - `0x01` Selected Video Codec Type (1 byte; 0 = H.264)
/// - `0x02` Selected Video Codec Parameters: `0x01` profile ID, `0x02` level, `0x03` packetization mode
/// - `0x03` Selected Video Attributes: `0x01` width (uint16 LE), `0x02` height (uint16 LE), `0x03` frame rate
/// - `0x04` Selected Video RTP Parameters (``HAPLegacyRTPParameters``)
public struct HAPLegacySelectedVideoParameters: Sendable, Equatable {
    public static let codecH264: UInt8 = 0
    public static let profileBaseline: UInt8 = 0
    public static let profileMain: UInt8 = 1
    public static let profileHigh: UInt8 = 2
    public static let level3_1: UInt8 = 0
    public static let level3_2: UInt8 = 1
    public static let level4_0: UInt8 = 2
    public static let packetizationNonInterleaved: UInt8 = 0

    /// 0 = H.264.
    public var codecType: UInt8
    /// 0 = constrained baseline, 1 = main, 2 = high.
    public var profileID: UInt8
    /// 0 = 3.1, 1 = 3.2, 2 = 4.0.
    public var level: UInt8
    /// Only 0 (non-interleaved) is defined.
    public var packetizationMode: UInt8
    public var width: UInt16
    public var height: UInt16
    public var frameRate: UInt8
    public var rtp: HAPLegacyRTPParameters

    public init(
        codecType: UInt8 = HAPLegacySelectedVideoParameters.codecH264,
        profileID: UInt8,
        level: UInt8,
        packetizationMode: UInt8 = HAPLegacySelectedVideoParameters.packetizationNonInterleaved,
        width: UInt16,
        height: UInt16,
        frameRate: UInt8,
        rtp: HAPLegacyRTPParameters
    ) {
        self.codecType = codecType
        self.profileID = profileID
        self.level = level
        self.packetizationMode = packetizationMode
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.rtp = rtp
    }

    public var encodedTLV: Data {
        let codecParameters = TLV8([
            TLV8.Item(type: HAPLegacyStreamingTLV.videoCodecProfileID, value: Data([profileID])),
            TLV8.Item(type: HAPLegacyStreamingTLV.videoCodecLevel, value: Data([level])),
            TLV8.Item(type: HAPLegacyStreamingTLV.videoCodecPacketizationMode, value: Data([packetizationMode])),
        ]).encoded
        let attributes = TLV8([
            TLV8.Item(type: HAPLegacyStreamingTLV.videoWidth, value: littleEndian(width)),
            TLV8.Item(type: HAPLegacyStreamingTLV.videoHeight, value: littleEndian(height)),
            TLV8.Item(type: HAPLegacyStreamingTLV.videoFrameRate, value: Data([frameRate])),
        ]).encoded
        return TLV8([
            TLV8.Item(type: HAPLegacyStreamingTLV.videoCodecType, value: Data([codecType])),
            TLV8.Item(type: HAPLegacyStreamingTLV.videoCodecParameters, value: codecParameters),
            TLV8.Item(type: HAPLegacyStreamingTLV.videoAttributes, value: attributes),
            TLV8.Item(type: HAPLegacyStreamingTLV.videoRTPParameters, value: rtp.encodedTLV),
        ]).encoded
    }

    public init(tlv data: Data) throws {
        let tlv = try decodeTLV(data)
        let codecType = try requiredByte(tlv, HAPLegacyStreamingTLV.videoCodecType, "Selected Video Codec type")
        guard codecType == Self.codecH264 else {
            throw HAPLegacyStreamingProtocolError.invalidField("Selected Video Codec type", tag: HAPLegacyStreamingTLV.videoCodecType)
        }
        let codecData = try required(tlv, HAPLegacyStreamingTLV.videoCodecParameters, "Selected Video Codec parameters")
        let codecTLV = try decodeTLV(codecData)
        let profileID = try requiredByte(codecTLV, HAPLegacyStreamingTLV.videoCodecProfileID, "Video Profile ID")
        let level = try requiredByte(codecTLV, HAPLegacyStreamingTLV.videoCodecLevel, "Video Level")
        let packetizationMode = try optionalByte(codecTLV, HAPLegacyStreamingTLV.videoCodecPacketizationMode, "Video Packetization Mode") ?? Self.packetizationNonInterleaved
        guard packetizationMode == Self.packetizationNonInterleaved else {
            throw HAPLegacyStreamingProtocolError.invalidField("Video Packetization Mode", tag: HAPLegacyStreamingTLV.videoCodecPacketizationMode)
        }
        let attributesData = try required(tlv, HAPLegacyStreamingTLV.videoAttributes, "Selected Video attributes")
        let attributesTLV = try decodeTLV(attributesData)
        let width = try requiredUInt16(attributesTLV, HAPLegacyStreamingTLV.videoWidth, "Image Width")
        let height = try requiredUInt16(attributesTLV, HAPLegacyStreamingTLV.videoHeight, "Image Height")
        let frameRate = try requiredByte(attributesTLV, HAPLegacyStreamingTLV.videoFrameRate, "Frame Rate")
        let rtpData = try required(tlv, HAPLegacyStreamingTLV.videoRTPParameters, "Selected Video RTP parameters")
        self.init(
            codecType: codecType,
            profileID: profileID,
            level: level,
            packetizationMode: packetizationMode,
            width: width,
            height: height,
            frameRate: frameRate,
            rtp: try HAPLegacyRTPParameters(tlv: rtpData)
        )
    }
}

/// Selected Audio Parameters nested TLV (top-level tag `0x03`).
///
/// - `0x01` Selected Audio Codec Type (1 byte; 2 = AAC-ELD, 3 = Opus)
/// - `0x02` Selected Audio Codec Parameters: `0x01` channels, `0x02` bitrate mode,
///   `0x03` sample rate code, `0x04` packet time in ms
/// - `0x03` Selected Audio RTP Parameters (``HAPLegacyRTPParameters``)
/// - `0x04` Comfort Noise (boolean, 1 byte)
public struct HAPLegacySelectedAudioParameters: Sendable, Equatable {
    public static let codecAACELD: UInt8 = 2
    public static let codecOpus: UInt8 = 3
    public static let bitrateVariable: UInt8 = 0
    public static let bitrateConstant: UInt8 = 1
    public static let sampleRate8kHz: UInt8 = 0
    public static let sampleRate16kHz: UInt8 = 1
    public static let sampleRate24kHz: UInt8 = 2

    /// 2 = AAC-ELD, 3 = Opus.
    public var codecType: UInt8
    public var channels: UInt8
    /// 0 = variable bit rate, 1 = constant bit rate.
    public var bitrateMode: UInt8
    /// Sample rate code: 0 = 8 kHz, 1 = 16 kHz, 2 = 24 kHz. HAP timestamps Opus RTP on the
    /// requested sample-rate clock (16 kHz or 24 kHz), unlike RFC 7587's fixed 48 kHz.
    public var sampleRate: UInt8
    /// Length of time represented by one RTP packet in milliseconds (20, 30, 40 or 60).
    public var packetTime: UInt8
    public var rtp: HAPLegacyRTPParameters
    public var comfortNoise: Bool

    public init(
        codecType: UInt8,
        channels: UInt8 = 1,
        bitrateMode: UInt8 = HAPLegacySelectedAudioParameters.bitrateVariable,
        sampleRate: UInt8,
        packetTime: UInt8 = 20,
        rtp: HAPLegacyRTPParameters,
        comfortNoise: Bool = false
    ) {
        self.codecType = codecType
        self.channels = channels
        self.bitrateMode = bitrateMode
        self.sampleRate = sampleRate
        self.packetTime = packetTime
        self.rtp = rtp
        self.comfortNoise = comfortNoise
    }

    /// Sample rate in Hz for codes 0...2, nil for reserved codes.
    public var sampleRateHertz: Int? {
        switch sampleRate {
        case Self.sampleRate8kHz: return 8_000
        case Self.sampleRate16kHz: return 16_000
        case Self.sampleRate24kHz: return 24_000
        default: return nil
        }
    }

    public var encodedTLV: Data {
        let codecParameters = TLV8([
            TLV8.Item(type: HAPLegacyStreamingTLV.audioChannelCount, value: Data([channels])),
            TLV8.Item(type: HAPLegacyStreamingTLV.audioBitrateMode, value: Data([bitrateMode])),
            TLV8.Item(type: HAPLegacyStreamingTLV.audioSampleRate, value: Data([sampleRate])),
            TLV8.Item(type: HAPLegacyStreamingTLV.audioPacketTime, value: Data([packetTime])),
        ]).encoded
        return TLV8([
            TLV8.Item(type: HAPLegacyStreamingTLV.audioCodecType, value: Data([codecType])),
            TLV8.Item(type: HAPLegacyStreamingTLV.audioCodecParameters, value: codecParameters),
            TLV8.Item(type: HAPLegacyStreamingTLV.audioRTPParameters, value: rtp.encodedTLV),
            TLV8.Item(type: HAPLegacyStreamingTLV.audioComfortNoise, value: Data([comfortNoise ? 1 : 0])),
        ]).encoded
    }

    public init(tlv data: Data) throws {
        let tlv = try decodeTLV(data)
        let codecType = try requiredByte(tlv, HAPLegacyStreamingTLV.audioCodecType, "Selected Audio Codec type")
        let codecData = try required(tlv, HAPLegacyStreamingTLV.audioCodecParameters, "Selected Audio Codec parameters")
        let codecTLV = try decodeTLV(codecData)
        let channels = try optionalByte(codecTLV, HAPLegacyStreamingTLV.audioChannelCount, "Audio channels") ?? 1
        let bitrateMode = try optionalByte(codecTLV, HAPLegacyStreamingTLV.audioBitrateMode, "Bit-rate") ?? Self.bitrateVariable
        let sampleRate = try requiredByte(codecTLV, HAPLegacyStreamingTLV.audioSampleRate, "Sample rate")
        // Some non-Apple clients omit RTP time in the selected parameters; Opus uses 20 ms frames
        // in HAP, so default to that instead of rejecting the stream.
        let packetTime = try optionalByte(codecTLV, HAPLegacyStreamingTLV.audioPacketTime, "RTP time") ?? 20
        let rtpData = try required(tlv, HAPLegacyStreamingTLV.audioRTPParameters, "Selected Audio RTP parameters")
        let comfortNoiseByte = try optionalByte(tlv, HAPLegacyStreamingTLV.audioComfortNoise, "Comfort Noise") ?? 0
        guard comfortNoiseByte <= 1 else {
            throw HAPLegacyStreamingProtocolError.invalidField("Comfort Noise", tag: HAPLegacyStreamingTLV.audioComfortNoise)
        }
        self.init(
            codecType: codecType,
            channels: channels,
            bitrateMode: bitrateMode,
            sampleRate: sampleRate,
            packetTime: packetTime,
            rtp: try HAPLegacyRTPParameters(tlv: rtpData),
            comfortNoise: comfortNoiseByte == 1
        )
    }
}

/// Controller write to `SelectedRTPStreamConfiguration` (characteristic `0x117`).
///
/// Top-level TLV8:
/// - `0x01` Session Control (``HAPLegacySessionControl``): session UUID and start/end/suspend/
///   resume/reconfigure command
/// - `0x02` Selected Video Parameters (``HAPLegacySelectedVideoParameters``; present for start
///   and reconfigure)
/// - `0x03` Selected Audio Parameters (``HAPLegacySelectedAudioParameters``; present for start)
public struct HAPLegacySelectedStreamConfiguration: Sendable, Equatable {
    public var sessionControl: HAPLegacySessionControl
    public var video: HAPLegacySelectedVideoParameters?
    public var audio: HAPLegacySelectedAudioParameters?

    public init(
        sessionControl: HAPLegacySessionControl,
        video: HAPLegacySelectedVideoParameters? = nil,
        audio: HAPLegacySelectedAudioParameters? = nil
    ) {
        self.sessionControl = sessionControl
        self.video = video
        self.audio = audio
    }

    public static func starting(
        sessionID: UUID,
        video: HAPLegacySelectedVideoParameters,
        audio: HAPLegacySelectedAudioParameters? = nil
    ) -> HAPLegacySelectedStreamConfiguration {
        HAPLegacySelectedStreamConfiguration(
            sessionControl: HAPLegacySessionControl(sessionID: sessionID, command: .start),
            video: video,
            audio: audio
        )
    }

    public static func ending(sessionID: UUID) -> HAPLegacySelectedStreamConfiguration {
        HAPLegacySelectedStreamConfiguration(sessionControl: HAPLegacySessionControl(sessionID: sessionID, command: .end))
    }

    public static func suspending(sessionID: UUID) -> HAPLegacySelectedStreamConfiguration {
        HAPLegacySelectedStreamConfiguration(sessionControl: HAPLegacySessionControl(sessionID: sessionID, command: .suspend))
    }

    public static func resuming(sessionID: UUID) -> HAPLegacySelectedStreamConfiguration {
        HAPLegacySelectedStreamConfiguration(sessionControl: HAPLegacySessionControl(sessionID: sessionID, command: .resume))
    }

    public static func reconfiguring(
        sessionID: UUID,
        video: HAPLegacySelectedVideoParameters
    ) -> HAPLegacySelectedStreamConfiguration {
        HAPLegacySelectedStreamConfiguration(
            sessionControl: HAPLegacySessionControl(sessionID: sessionID, command: .reconfigure),
            video: video
        )
    }

    public var encodedTLV: Data {
        var items: [TLV8.Item] = [
            TLV8.Item(type: HAPLegacyStreamingTLV.sessionControl, value: sessionControl.encodedTLV),
        ]
        if let video {
            items.append(TLV8.Item(type: HAPLegacyStreamingTLV.selectedVideoParameters, value: video.encodedTLV))
        }
        if let audio {
            items.append(TLV8.Item(type: HAPLegacyStreamingTLV.selectedAudioParameters, value: audio.encodedTLV))
        }
        return TLV8(items).encoded
    }

    public init(tlv data: Data) throws {
        let tlv = try decodeTLV(data)
        let controlData = try required(tlv, HAPLegacyStreamingTLV.sessionControl, "Session Control")
        let videoData = tlv.value(ofType: HAPLegacyStreamingTLV.selectedVideoParameters)
        let audioData = tlv.value(ofType: HAPLegacyStreamingTLV.selectedAudioParameters)
        self.init(
            sessionControl: try HAPLegacySessionControl(tlv: controlData),
            video: try videoData.map { try HAPLegacySelectedVideoParameters(tlv: $0) },
            audio: try audioData.map { try HAPLegacySelectedAudioParameters(tlv: $0) }
        )
    }
}

// MARK: - TLV helpers

private func decodeTLV(_ data: Data) throws -> TLV8 {
    do {
        return try TLV8.decode(data)
    } catch {
        throw HAPLegacyStreamingProtocolError.malformedTLV
    }
}

private func required(_ tlv: TLV8, _ type: UInt8, _ name: String) throws -> Data {
    guard let value = tlv.value(ofType: type), !value.isEmpty else {
        throw HAPLegacyStreamingProtocolError.missingField(name, tag: type)
    }
    return value
}

private func requiredByte(_ tlv: TLV8, _ type: UInt8, _ name: String) throws -> UInt8 {
    let value = try required(tlv, type, name)
    guard value.count == 1 else {
        throw HAPLegacyStreamingProtocolError.invalidLength(field: name, expected: 1, actual: value.count)
    }
    return [UInt8](value)[0]
}

private func optionalByte(_ tlv: TLV8, _ type: UInt8, _ name: String) throws -> UInt8? {
    guard let value = tlv.value(ofType: type) else { return nil }
    guard value.count == 1 else {
        throw HAPLegacyStreamingProtocolError.invalidLength(field: name, expected: 1, actual: value.count)
    }
    return [UInt8](value)[0]
}

private func requiredUInt16(_ tlv: TLV8, _ type: UInt8, _ name: String) throws -> UInt16 {
    let value = try required(tlv, type, name)
    guard value.count == 2 else {
        throw HAPLegacyStreamingProtocolError.invalidLength(field: name, expected: 2, actual: value.count)
    }
    let bytes = [UInt8](value)
    return UInt16(bytes[0]) | UInt16(bytes[1]) << 8
}

private func optionalUInt16(_ tlv: TLV8, _ type: UInt8, _ name: String) throws -> UInt16? {
    guard let value = tlv.value(ofType: type) else { return nil }
    guard value.count == 2 else {
        throw HAPLegacyStreamingProtocolError.invalidLength(field: name, expected: 2, actual: value.count)
    }
    let bytes = [UInt8](value)
    return UInt16(bytes[0]) | UInt16(bytes[1]) << 8
}

private func uint32(_ value: Data, _ name: String, _ tag: UInt8) throws -> UInt32 {
    guard value.count == 4 else {
        throw HAPLegacyStreamingProtocolError.invalidLength(field: name, expected: 4, actual: value.count)
    }
    let bytes = [UInt8](value)
    return UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
}

private func requiredUInt32(_ tlv: TLV8, _ type: UInt8, _ name: String) throws -> UInt32 {
    try uint32(try required(tlv, type, name), name, type)
}

private func requiredFloat32(_ tlv: TLV8, _ type: UInt8, _ name: String) throws -> Float32 {
    let value = try required(tlv, type, name)
    guard value.count == 4 else {
        throw HAPLegacyStreamingProtocolError.invalidLength(field: name, expected: 4, actual: value.count)
    }
    let bytes = [UInt8](value)
    let bits = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
    return Float32(bitPattern: bits)
}

private func littleEndian<T: FixedWidthInteger>(_ value: T) -> Data {
    var little = value.littleEndian
    return withUnsafeBytes(of: &little) { Data($0) }
}

private func littleEndian(_ value: Float32) -> Data {
    littleEndian(value.bitPattern)
}

// MARK: - UUID byte conversion

extension UUID {
    /// The 16 UUID bytes in HAP's big-endian (RFC 4122) byte order.
    var hapBytes: Data {
        var raw = uuid
        return withUnsafeBytes(of: &raw) { Data($0) }
    }

    /// Parses 16 raw HAP session ID bytes.
    init?(hapBytes data: Data) {
        guard data.count == 16 else { return nil }
        let b = [UInt8](data)
        let tuple: uuid_t = (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])
        self.init(uuid: tuple)
    }
}
