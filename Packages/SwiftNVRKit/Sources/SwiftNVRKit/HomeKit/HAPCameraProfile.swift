import Foundation

// MARK: - Profiles

/// Per-camera HomeKit exposure mode stored by the app.
public enum HAPCameraMode: String, Codable, Sendable, CaseIterable {
    /// The camera is not exposed to HomeKit at all (no accessory is built for it).
    case off
    /// The bridge chooses the richest mode the host supports: HKSV v2 when the database is built
    /// with `supportsHKSV: true`, legacy RTP otherwise.
    case automatic
    /// Live view through `CameraRTPStreamManagement` (H.264 RTP/SRTP), snapshots and motion.
    case legacyRTP
    /// Live view plus HomeKit Secure Video recording services: `CameraOperatingMode`,
    /// `CameraRecordingManagement` (HEVC + fragmented MP4), and `DataStreamTransportManagement`.
    case hksv2

    /// Resolves the services to advertise, or nil when the camera is hidden.
    public func runtimeProfile(supportsHKSV: Bool) -> HAPCameraRuntimeProfile? {
        switch self {
        case .off: return nil
        case .legacyRTP: return .legacyRTP
        case .hksv2: return .hksv2
        case .automatic: return supportsHKSV ? .hksv2 : .legacyRTP
        }
    }
}

/// Resolved set of camera services to build into the accessory database.
public enum HAPCameraRuntimeProfile: String, Sendable, Equatable {
    case legacyRTP
    case hksv2
}

/// One video resolution/frame-rate offered by a camera.
public struct HAPVideoResolution: Codable, Sendable, Hashable {
    public var width: UInt16
    public var height: UInt16
    public var frameRate: UInt8

    public init(width: UInt16, height: UInt16, frameRate: UInt8) {
        self.width = width
        self.height = height
        self.frameRate = frameRate
    }

    public static let hd1080p30 = HAPVideoResolution(width: 1920, height: 1080, frameRate: 30)
    public static let hd720p30 = HAPVideoResolution(width: 1280, height: 720, frameRate: 30)
    public static let hd720p15 = HAPVideoResolution(width: 1280, height: 720, frameRate: 15)
    public static let vga30 = HAPVideoResolution(width: 640, height: 480, frameRate: 30)
    public static let qvga15 = HAPVideoResolution(width: 320, height: 240, frameRate: 15)
}

/// Audio codec entry for the legacy RTP streaming configuration (AAC-ELD / Opus).
public struct HAPAudioStreamCodecConfiguration: Codable, Sendable, Equatable {
    /// 2 = AAC-ELD, 3 = Opus (0 PCMU, 1 PCMA, 4 mSBC, 5 AMR, 6 AMR-WB are not used by HAP IP cameras).
    public var codecType: UInt8
    public var channels: UInt8
    /// 0 = variable bit rate, 1 = constant bit rate.
    public var bitrateMode: UInt8
    /// 0 = 8 kHz, 1 = 16 kHz, 2 = 24 kHz.
    public var sampleRates: [UInt8]

    public init(codecType: UInt8, channels: UInt8 = 1, bitrateMode: UInt8 = 0, sampleRates: [UInt8]) {
        self.codecType = codecType
        self.channels = channels
        self.bitrateMode = bitrateMode
        self.sampleRates = sampleRates
    }

    /// Opus at 16 kHz and 24 kHz (16 kHz is required for Apple Watch live view).
    public static let opus = HAPAudioStreamCodecConfiguration(codecType: 3, sampleRates: [1, 2])
    /// AAC-ELD at 16 kHz and 24 kHz.
    public static let aacELD = HAPAudioStreamCodecConfiguration(codecType: 2, sampleRates: [1, 2])
}

/// Capabilities advertised by `CameraRTPStreamManagement` for legacy H.264 RTP streaming.
public struct HAPLegacyStreamingProfile: Codable, Sendable, Equatable {
    /// H.264 profile IDs: 0 baseline, 1 main, 2 high.
    public var h264Profiles: [UInt8]
    /// H.264 level IDs: 0 = 3.1, 1 = 3.2, 2 = 4.0.
    public var h264Levels: [UInt8]
    public var resolutions: [HAPVideoResolution]
    public var audioCodecs: [HAPAudioStreamCodecConfiguration]
    public var comfortNoiseSupport: Bool
    /// SRTP crypto suites: 0 = AES_CM_128_HMAC_SHA1_80, 1 = AES_CM_256_HMAC_SHA1_80, 2 = None.
    public var srtpCryptoSuites: [UInt8]

    public init(
        h264Profiles: [UInt8] = [0, 1, 2],
        h264Levels: [UInt8] = [0, 1, 2],
        resolutions: [HAPVideoResolution] = [.hd1080p30, .hd720p30, .vga30, .qvga15],
        audioCodecs: [HAPAudioStreamCodecConfiguration] = [.opus],
        comfortNoiseSupport: Bool = false,
        srtpCryptoSuites: [UInt8] = [0]
    ) {
        self.h264Profiles = h264Profiles
        self.h264Levels = h264Levels
        self.resolutions = resolutions
        self.audioCodecs = audioCodecs
        self.comfortNoiseSupport = comfortNoiseSupport
        self.srtpCryptoSuites = srtpCryptoSuites
    }

    public static let `default` = HAPLegacyStreamingProfile()
}

/// Video codec for HomeKit Secure Video recordings (fragmented MP4).
public enum HAPRecordingVideoCodec: UInt8, Codable, Sendable, Equatable {
    case h264 = 0
    case hevc = 1
}

/// Audio codec entry for HKSV recording configurations.
public struct HAPRecordingAudioCodecConfiguration: Codable, Sendable, Equatable {
    /// 0 = AAC-LC, 1 = AAC-ELD.
    public var codecType: UInt8
    public var channels: UInt8
    /// 0 = variable bit rate, 1 = constant bit rate.
    public var bitrateMode: UInt8
    /// Sample rate IDs: 0 = 8 kHz, 1 = 16 kHz, 2 = 24 kHz, 3 = 32 kHz, 4 = 44.1 kHz, 5 = 48 kHz.
    public var sampleRates: [UInt8]

    public init(codecType: UInt8, channels: UInt8 = 1, bitrateMode: UInt8 = 0, sampleRates: [UInt8]) {
        self.codecType = codecType
        self.channels = channels
        self.bitrateMode = bitrateMode
        self.sampleRates = sampleRates
    }

    public static let aacLC = HAPRecordingAudioCodecConfiguration(codecType: 0, sampleRates: [1, 2, 5])
    public static let aacELD = HAPRecordingAudioCodecConfiguration(codecType: 1, sampleRates: [1, 2, 5])
}

/// Capabilities advertised by `CameraRecordingManagement` for HKSV (classic Camera Event Recording).
public struct HAPRecordingProfile: Codable, Sendable, Equatable {
    public var videoCodec: HAPRecordingVideoCodec
    /// Codec profile IDs offered in `SupportedVideoRecordingConfiguration`.
    ///
    /// For H.264: 0 = baseline, 1 = main, 2 = high. For HEVC the classic HAP specification does
    /// not publish the numeric profile/level table, so the values are configurable and default to
    /// `[0]`; verify them against a real home hub before relying on HEVC recording.
    public var profiles: [UInt8]
    /// Codec level IDs. For H.264: 0 = 3.1, 1 = 3.2, 2 = 4.0. For HEVC: configurable, default `[0]`.
    public var levels: [UInt8]
    public var resolutions: [HAPVideoResolution]
    public var audioCodecs: [HAPRecordingAudioCodecConfiguration]
    /// Pre-buffer length in milliseconds (at least 4000 for HKSV).
    public var prebufferLengthMs: UInt32
    /// Length of one fragmented MP4 fragment in milliseconds (typically 4000).
    public var fragmentLengthMs: UInt32
    /// Bit mask: 0x01 motion, 0x02 doorbell.
    public var eventTriggerOptions: UInt64
    /// Initial value of the `RecordingAudioActive` characteristic.
    public var recordingAudioActive: Bool

    public init(
        videoCodec: HAPRecordingVideoCodec,
        profiles: [UInt8],
        levels: [UInt8],
        resolutions: [HAPVideoResolution] = [.hd1080p30, .hd720p30, .vga30, .qvga15],
        audioCodecs: [HAPRecordingAudioCodecConfiguration] = [.aacLC],
        prebufferLengthMs: UInt32 = 4000,
        fragmentLengthMs: UInt32 = 4000,
        eventTriggerOptions: UInt64 = 0x01,
        recordingAudioActive: Bool = true
    ) {
        self.videoCodec = videoCodec
        self.profiles = profiles
        self.levels = levels
        self.resolutions = resolutions
        self.audioCodecs = audioCodecs
        self.prebufferLengthMs = prebufferLengthMs
        self.fragmentLengthMs = fragmentLengthMs
        self.eventTriggerOptions = eventTriggerOptions
        self.recordingAudioActive = recordingAudioActive
    }

    /// HEVC + fragmented MP4 defaults for ``HAPCameraMode/hksv2``.
    public static let defaultHKSVv2 = HAPRecordingProfile(videoCodec: .hevc, profiles: [0], levels: [0])
    /// H.264 + fragmented MP4 defaults for classic HKSV on H.264 cameras.
    public static let hksvH264 = HAPRecordingProfile(videoCodec: .h264, profiles: [0, 1, 2], levels: [0, 1, 2])
}

/// Description of one bridged camera used to build its accessory database entries.
public struct HAPCameraAccessorySpec: Sendable, Equatable {
    /// Stable app-side identifier (camera database ID); used as the default serial number.
    public var id: String
    /// Camera name shown in the Home app.
    public var name: String
    public var manufacturer: String
    public var model: String
    public var firmwareRevision: String
    /// Serial number reported in Accessory Information (defaults to `id` when nil).
    public var serialNumber: String?
    public var mode: HAPCameraMode
    public var streaming: HAPLegacyStreamingProfile
    public var recording: HAPRecordingProfile
    /// Adds a MotionSensor service (MotionDetected) that the app can drive with ``HAPServer/notify(aid:iid:value:)``.
    public var exposeMotionSensor: Bool

    public init(
        id: String,
        name: String,
        mode: HAPCameraMode,
        manufacturer: String = "SwiftNVR",
        model: String = "SwiftNVR Camera",
        firmwareRevision: String = "1.0.0",
        serialNumber: String? = nil,
        streaming: HAPLegacyStreamingProfile = .default,
        recording: HAPRecordingProfile = .defaultHKSVv2,
        exposeMotionSensor: Bool = true
    ) {
        self.id = id
        self.name = name
        self.mode = mode
        self.manufacturer = manufacturer
        self.model = model
        self.firmwareRevision = firmwareRevision
        self.serialNumber = serialNumber
        self.streaming = streaming
        self.recording = recording
        self.exposeMotionSensor = exposeMotionSensor
    }
}

// MARK: - Builder

/// Builds the bridge and bridged IP camera accessory database and the TLV8 configuration values
/// for the camera characteristics.
///
/// What this helper provides: accessory/service/characteristic definitions with the right types,
/// formats, permissions and static TLV8 capability values (`SupportedVideoStreamConfiguration`,
/// `SupportedAudioStreamConfiguration`, `SupportedRTPConfiguration`,
/// `SupportedCameraRecordingConfiguration`, `SupportedVideoRecordingConfiguration`,
/// `SupportedAudioRecordingConfiguration`, `SupportedDataStreamTransportConfiguration`).
///
/// What remains for the app layer at runtime (deliberately not implemented or faked here):
/// - `SetupEndpoints` / `SelectedRTPStreamConfiguration` writes and the RTP/SRTP + SRTP key
///   negotiation, H.264/audio packetization and snapshot JPEG delivery for live view.
/// - `SelectedCameraRecordingConfiguration`, `SetupDataStreamTransport` and the HomeKit Data
///   Stream (HDS) TCP transport that carries fMP4 initialization segments and fragments for HKSV,
///   i.e. the actual HEVC/AAC recording pipeline and prebuffer.
/// - Driving `MotionDetected`, `StreamingStatus`, `Active`, `HomeKitCameraActive`,
///   `RecordingAudioActive` and the other writable state characteristics through characteristic
///   read/write callbacks and ``HAPServer/notify(aid:iid:value:)``.
public enum HAPCameraAccessoryBuilder {
    /// Builds the bridge accessory (aid 1) plus one bridged camera accessory per camera whose
    /// resolved mode is not `.off`. Cameras are numbered from aid 2 in array order.
    public static func bridgeDatabase(
        identity: HAPBridgeIdentity,
        cameras: [HAPCameraAccessorySpec],
        supportsHKSV: Bool = false,
        firmwareRevision: String = "1.0.0"
    ) -> HAPAccessoryDatabase {
        var accessories: [HAPAccessory] = [bridgeAccessory(identity: identity, firmwareRevision: firmwareRevision)]
        var nextAID = 2
        for spec in cameras {
            guard let runtime = spec.mode.runtimeProfile(supportsHKSV: supportsHKSV) else { continue }
            accessories.append(cameraAccessory(aid: nextAID, spec: spec, runtime: runtime))
            nextAID += 1
        }
        return HAPAccessoryDatabase(accessories: accessories)
    }

    /// The bridge accessory (aid 1): Accessory Information and Protocol Information (HAP 1.1.0).
    public static func bridgeAccessory(identity: HAPBridgeIdentity, firmwareRevision: String = "1.0.0") -> HAPAccessory {
        let builder = NodeBuilder()
        let information = builder.service(HAPServiceType.accessoryInformation) { node in
            [
                node.characteristic(HAPCharacteristicType.identify, [.pairedWrite], .bool),
                node.characteristic(HAPCharacteristicType.name, [.pairedRead], .string, value: .string(identity.name)),
                node.characteristic(HAPCharacteristicType.manufacturer, [.pairedRead], .string, value: .string("SwiftNVR")),
                node.characteristic(HAPCharacteristicType.model, [.pairedRead], .string, value: .string(identity.model)),
                node.characteristic(HAPCharacteristicType.serialNumber, [.pairedRead], .string, value: .string(identity.deviceID)),
                node.characteristic(HAPCharacteristicType.firmwareRevision, [.pairedRead], .string, value: .string(firmwareRevision)),
            ]
        }
        let protocolInformation = builder.service(HAPServiceType.protocolInformation) { node in
            [
                node.characteristic(HAPCharacteristicType.version, [.pairedRead], .string, value: .string("1.1.0")),
            ]
        }
        return HAPAccessory(aid: 1, services: [information, protocolInformation])
    }

    /// Builds one bridged camera accessory with the services for the resolved runtime profile.
    public static func cameraAccessory(aid: Int, spec: HAPCameraAccessorySpec, runtime: HAPCameraRuntimeProfile) -> HAPAccessory {
        let builder = NodeBuilder()
        var services: [HAPService] = []

        let information = builder.service(HAPServiceType.accessoryInformation) { node in
            [
                node.characteristic(HAPCharacteristicType.identify, [.pairedWrite], .bool),
                node.characteristic(HAPCharacteristicType.name, [.pairedRead], .string, value: .string(spec.name)),
                node.characteristic(HAPCharacteristicType.manufacturer, [.pairedRead], .string, value: .string(spec.manufacturer)),
                node.characteristic(HAPCharacteristicType.model, [.pairedRead], .string, value: .string(spec.model)),
                node.characteristic(HAPCharacteristicType.serialNumber, [.pairedRead], .string, value: .string(spec.serialNumber ?? spec.id)),
                node.characteristic(HAPCharacteristicType.firmwareRevision, [.pairedRead], .string, value: .string(spec.firmwareRevision)),
            ]
        }
        services.append(information)

        // CameraRTPStreamManagement (live view for both legacy RTP and HKSV).
        let streamingStatus = TLV8([TLV8.Item(type: 0x01, value: Data([0x00]))]).encoded
        let rtp = builder.service(HAPServiceType.cameraRTPStreamManagement) { node in
            [
                node.characteristic(HAPCharacteristicType.active, [.pairedRead, .pairedWrite, .notify], .uint8, value: .int(1)),
                node.characteristic(HAPCharacteristicType.streamingStatus, [.pairedRead, .notify], .tlv8, value: .string(streamingStatus.base64EncodedString())),
                node.characteristic(
                    HAPCharacteristicType.supportedVideoStreamConfiguration, [.pairedRead], .tlv8,
                    value: .string(supportedVideoStreamConfiguration(spec.streaming).base64EncodedString())
                ),
                node.characteristic(
                    HAPCharacteristicType.supportedAudioStreamConfiguration, [.pairedRead], .tlv8,
                    value: .string(supportedAudioStreamConfiguration(spec.streaming).base64EncodedString())
                ),
                node.characteristic(
                    HAPCharacteristicType.supportedRTPConfiguration, [.pairedRead], .tlv8,
                    value: .string(supportedRTPConfiguration(cryptoSuites: spec.streaming.srtpCryptoSuites).base64EncodedString())
                ),
                node.characteristic(HAPCharacteristicType.selectedRTPStreamConfiguration, [.pairedRead, .pairedWrite], .tlv8),
                node.characteristic(HAPCharacteristicType.setupEndpoints, [.pairedRead, .pairedWrite], .tlv8),
            ]
        }
        services.append(rtp)

        if runtime == .hksv2 {
            let operatingMode = builder.service(HAPServiceType.cameraOperatingMode) { node in
                [
                    node.characteristic(HAPCharacteristicType.homeKitCameraActive, [.pairedRead, .pairedWrite, .notify], .uint8, value: .int(1)),
                    node.characteristic(HAPCharacteristicType.eventSnapshotsActive, [.pairedRead, .pairedWrite, .notify], .uint8, value: .int(1)),
                    node.characteristic(HAPCharacteristicType.periodicSnapshotsActive, [.pairedRead, .pairedWrite, .notify], .uint8, value: .int(1)),
                    node.characteristic(HAPCharacteristicType.cameraOperatingModeIndicator, [.pairedRead, .pairedWrite, .notify, .timedWrite], .uint8, value: .int(0)),
                    node.characteristic(HAPCharacteristicType.manuallyDisabled, [.pairedRead, .pairedWrite, .notify, .timedWrite], .uint8, value: .int(0)),
                ]
            }
            services.append(operatingMode)

            let recording = builder.service(HAPServiceType.cameraRecordingManagement) { node in
                [
                    node.characteristic(HAPCharacteristicType.active, [.pairedRead, .pairedWrite, .notify], .uint8, value: .int(0)),
                    node.characteristic(
                        HAPCharacteristicType.recordingAudioActive, [.pairedRead, .pairedWrite, .notify, .timedWrite], .uint8,
                        value: .int(spec.recording.recordingAudioActive ? 1 : 0)
                    ),
                    node.characteristic(
                        HAPCharacteristicType.supportedCameraRecordingConfiguration, [.pairedRead, .notify], .tlv8,
                        value: .string(supportedCameraRecordingConfiguration(spec.recording).base64EncodedString())
                    ),
                    node.characteristic(
                        HAPCharacteristicType.supportedVideoRecordingConfiguration, [.pairedRead, .notify], .tlv8,
                        value: .string(supportedVideoRecordingConfiguration(spec.recording).base64EncodedString())
                    ),
                    node.characteristic(
                        HAPCharacteristicType.supportedAudioRecordingConfiguration, [.pairedRead, .notify], .tlv8,
                        value: .string(supportedAudioRecordingConfiguration(spec.recording).base64EncodedString())
                    ),
                    node.characteristic(HAPCharacteristicType.selectedCameraRecordingConfiguration, [.pairedRead, .pairedWrite, .notify], .tlv8),
                ]
            }
            services.append(recording)

            let dataStream = builder.service(HAPServiceType.dataStreamTransportManagement) { node in
                [
                    node.characteristic(
                        HAPCharacteristicType.supportedDataStreamTransportConfiguration, [.pairedRead], .tlv8,
                        value: .string(supportedDataStreamTransportConfiguration().base64EncodedString())
                    ),
                    node.characteristic(HAPCharacteristicType.setupDataStreamTransport, [.pairedRead, .pairedWrite, .writeResponse], .tlv8),
                    node.characteristic(HAPCharacteristicType.version, [.pairedRead], .string, value: .string("1.0")),
                ]
            }
            services.append(dataStream)
        }

        if spec.exposeMotionSensor {
            let motion = builder.service(HAPServiceType.motionSensor) { node in
                [
                    node.characteristic(HAPCharacteristicType.motionDetected, [.pairedRead, .notify], .bool, value: .bool(false)),
                ]
            }
            services.append(motion)
        }

        return HAPAccessory(aid: aid, services: services)
    }

    // MARK: TLV8 capability values

    /// `SupportedVideoStreamConfiguration` (H.264 RTP): a TLV `0x01` containing codec type H.264,
    /// codec parameters (profile list, level list, non-interleaved packetization) and one
    /// video attribute TLV per resolution, separated by `00 00` list delimiters.
    public static func supportedVideoStreamConfiguration(_ profile: HAPLegacyStreamingProfile = .default) -> Data {
        var parameters = list(0x01, profile.h264Profiles.map { Data([$0]) })
        parameters += list(0x02, profile.h264Levels.map { Data([$0]) })
        parameters += TLV8([TLV8.Item(type: 0x03, value: Data([0x00]))]).encoded // packetization mode: non-interleaved
        let codec = TLV8([
            TLV8.Item(type: 0x01, value: Data([0x00])), // codec type: H.264
            TLV8.Item(type: 0x02, value: parameters),
        ]).encoded + list(0x03, profile.resolutions.map(videoAttributesTLV))
        return TLV8([TLV8.Item(type: 0x01, value: codec)]).encoded
    }

    /// `SupportedAudioStreamConfiguration`: one `0x01` audio codec configuration per codec
    /// (codec type + channels/bitrate/sample-rate parameters) and `0x02` comfort-noise support.
    public static func supportedAudioStreamConfiguration(_ profile: HAPLegacyStreamingProfile = .default) -> Data {
        let codecs = profile.audioCodecs.map { codec -> Data in
            let parameters = TLV8([
                TLV8.Item(type: 0x01, value: Data([codec.channels])),
                TLV8.Item(type: 0x02, value: Data([codec.bitrateMode])),
            ]).encoded + list(0x03, codec.sampleRates.map { Data([$0]) })
            return TLV8([
                TLV8.Item(type: 0x01, value: Data([codec.codecType])),
                TLV8.Item(type: 0x02, value: parameters),
            ]).encoded
        }
        let comfortNoise = TLV8([TLV8.Item(type: 0x02, value: Data([profile.comfortNoiseSupport ? 1 : 0]))]).encoded
        return list(0x01, codecs) + comfortNoise
    }

    /// `SupportedRTPConfiguration`: `0x02` SRTP crypto suite entries (one per suite).
    public static func supportedRTPConfiguration(cryptoSuites: [UInt8] = [0]) -> Data {
        list(0x02, cryptoSuites.map { Data([$0]) })
    }

    /// `SupportedCameraRecordingConfiguration`: pre-buffer length (uint32 LE), event trigger bit
    /// mask (uint64 LE), and one fragmented-MP4 media container configuration (`0x03`).
    public static func supportedCameraRecordingConfiguration(_ profile: HAPRecordingProfile = .defaultHKSVv2) -> Data {
        let containerParameters = TLV8([
            TLV8.Item(type: 0x01, value: littleEndian(profile.fragmentLengthMs)),
        ]).encoded
        let container = TLV8([
            TLV8.Item(type: 0x01, value: Data([0x00])), // container type: fragmented MP4
            TLV8.Item(type: 0x02, value: containerParameters),
        ]).encoded
        return TLV8([
            TLV8.Item(type: 0x01, value: littleEndian(profile.prebufferLengthMs)),
            TLV8.Item(type: 0x02, value: littleEndian(profile.eventTriggerOptions)),
            TLV8.Item(type: 0x03, value: container),
        ]).encoded
    }

    /// `SupportedVideoRecordingConfiguration`: `0x01` codec configuration(s) with codec type
    /// (0 H.264, 1 HEVC), profile/level lists and video attributes per resolution.
    public static func supportedVideoRecordingConfiguration(_ profile: HAPRecordingProfile = .defaultHKSVv2) -> Data {
        let parameters = list(0x01, profile.profiles.map { Data([$0]) }) + list(0x02, profile.levels.map { Data([$0]) })
        let codec = TLV8([
            TLV8.Item(type: 0x01, value: Data([profile.videoCodec.rawValue])),
            TLV8.Item(type: 0x02, value: parameters),
        ]).encoded + list(0x03, profile.resolutions.map(videoAttributesTLV))
        return list(0x01, [codec])
    }

    /// `SupportedAudioRecordingConfiguration`: one `0x01` audio codec configuration per codec
    /// (0 AAC-LC, 1 AAC-ELD) with channels, bitrate mode and sample rates.
    public static func supportedAudioRecordingConfiguration(_ profile: HAPRecordingProfile = .defaultHKSVv2) -> Data {
        let codecs = profile.audioCodecs.map { codec -> Data in
            let parameters = TLV8([
                TLV8.Item(type: 0x01, value: Data([codec.channels])),
                TLV8.Item(type: 0x02, value: Data([codec.bitrateMode])),
            ]).encoded + list(0x03, codec.sampleRates.map { Data([$0]) })
            return TLV8([
                TLV8.Item(type: 0x01, value: Data([codec.codecType])),
                TLV8.Item(type: 0x02, value: parameters),
            ]).encoded
        }
        return list(0x01, codecs)
    }

    /// `SupportedDataStreamTransportConfiguration`: one transfer transport configuration
    /// (`0x01`) advertising transport type 0 (HomeKit Data Stream over TCP).
    public static func supportedDataStreamTransportConfiguration() -> Data {
        let transport = TLV8([TLV8.Item(type: 0x01, value: Data([0x00]))]).encoded
        return TLV8([TLV8.Item(type: 0x01, value: transport)]).encoded
    }

    // MARK: TLV helpers

    private static func list(_ type: UInt8, _ values: [Data]) -> Data {
        var items: [TLV8.Item] = []
        for (index, value) in values.enumerated() {
            if index > 0 {
                // HAP TLV8 list delimiter: an empty TLV of type 0 between entries of the same type.
                items.append(TLV8.Item(type: 0x00, value: Data()))
            }
            items.append(TLV8.Item(type: type, value: value))
        }
        return TLV8.encode(items)
    }

    private static func videoAttributesTLV(_ resolution: HAPVideoResolution) -> Data {
        TLV8([
            TLV8.Item(type: 0x01, value: littleEndian(resolution.width)),
            TLV8.Item(type: 0x02, value: littleEndian(resolution.height)),
            TLV8.Item(type: 0x03, value: Data([resolution.frameRate])),
        ]).encoded
    }

    private static func littleEndian<T: FixedWidthInteger>(_ value: T) -> Data {
        var little = value.littleEndian
        return withUnsafeBytes(of: &little) { Data($0) }
    }
}

/// Assigns sequential instance IDs (services and characteristics share one ID space per accessory).
private final class NodeBuilder {
    private var nextIID = 1

    private func allocateIID() -> Int {
        defer { nextIID += 1 }
        return nextIID
    }

    func characteristic(
        _ type: String,
        _ perms: HAPCharacteristicPermissions,
        _ format: HAPCharacteristicFormat,
        value: HAPJSONValue? = nil,
        unit: String? = nil,
        minValue: Double? = nil,
        maxValue: Double? = nil,
        minStep: Double? = nil,
        maxLen: Int? = nil,
        maxDataLen: Int? = nil
    ) -> HAPCharacteristic {
        HAPCharacteristic(
            iid: allocateIID(),
            type: type,
            perms: perms,
            format: format,
            value: value,
            unit: unit,
            minValue: minValue,
            maxValue: maxValue,
            minStep: minStep,
            maxLen: maxLen,
            maxDataLen: maxDataLen
        )
    }

    func service(
        _ type: String,
        primary: Bool? = nil,
        _ characteristics: (NodeBuilder) -> [HAPCharacteristic]
    ) -> HAPService {
        let serviceIID = allocateIID()
        return HAPService(iid: serviceIID, type: type, characteristics: characteristics(self), primary: primary)
    }
}
