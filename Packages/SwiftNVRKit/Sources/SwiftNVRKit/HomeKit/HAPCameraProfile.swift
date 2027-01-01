import Foundation

// MARK: - Legacy RTP streaming profile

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

    public static let uhd2160p30 = HAPVideoResolution(width: 3840, height: 2160, frameRate: 30)
    public static let qhd1620p30 = HAPVideoResolution(width: 2880, height: 1620, frameRate: 30)
    public static let qhd1440p30 = HAPVideoResolution(width: 2560, height: 1440, frameRate: 30)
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
        h264Profiles: [UInt8] = [2, 1],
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

    /// Parses a camera resolution string such as the app's `3840×2160` (or `3840x2160`).
    public static func parseResolution(_ text: String?) -> (width: Int, height: Int)? {
        guard let text else { return nil }
        let separators = CharacterSet(charactersIn: "xX×*,")
        let parts = text.components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard parts.count >= 2,
              let width = Int(parts[0]),
              let height = Int(parts[1]),
              width >= 16, height >= 16, width <= 8_192, height <= 8_192 else {
            return nil
        }
        return (width, height)
    }

    /// Live-streaming profile for a camera with the given native resolution. Advertises the
    /// camera's native resolution first (matching Scrypted's HomeKit behavior) followed by
    /// progressively smaller same-aspect tiers, so local clients can receive native-quality
    /// H.264 pass-through while remote/low-bandwidth clients can request lower transcoded tiers.
    public static func live(resolution text: String?) -> HAPLegacyStreamingProfile {
        guard let size = parseResolution(text) else { return .default }
        return live(width: size.width, height: size.height)
    }

    /// Live-streaming profile for a camera with native pixel dimensions `width` × `height`.
    public static func live(width: Int, height: Int) -> HAPLegacyStreamingProfile {
        guard width >= 320, height >= 240, width <= 8_192, height <= 8_192,
              width % 2 == 0, height % 2 == 0 else { return .default }
        let aspect = Double(width) / Double(height)
        var tiers: [(Int, Int, UInt8)] = [(width, height, 30)]
        if abs(aspect - 16.0 / 9.0) < 0.05 {
            // Same 16:9 ladder Scrypted advertises, capped at the camera's native resolution.
            tiers += [
                (3840, 2160, 30), (2880, 1620, 30), (2560, 1440, 30),
                (1920, 1080, 30), (1280, 720, 30), (960, 540, 30),
                (640, 360, 30), (320, 240, 15),
            ]
        } else if abs(aspect - 4.0 / 3.0) < 0.06 {
            tiers += [
                (2560, 1920, 30), (1920, 1440, 30), (1440, 1080, 30),
                (1280, 960, 30), (1024, 768, 30), (640, 480, 30),
                (480, 360, 30), (320, 240, 15),
            ]
        } else {
            // Non-standard aspect (for example 5:4 or 16:10): derive same-aspect downscales.
            let ladder: [(Double, UInt8)] = [(0.75, 30), (0.5, 30), (0.35, 30), (0.25, 15)]
            for (scale, fps) in ladder {
                let w = Int((Double(width) * scale).rounded()) & ~1
                let h = Int((Double(height) * scale).rounded()) & ~1
                tiers.append((w, h, fps))
            }
            tiers.append((320, 240, 15))
        }
        var resolutions: [HAPVideoResolution] = []
        var seen = Set<String>()
        for (w, h, fps) in tiers {
            guard w <= width, h <= height, w >= 16, h >= 16, w % 2 == 0, h % 2 == 0 else { continue }
            let key = "\(w)x\(h)"
            guard seen.insert(key).inserted else { continue }
            resolutions.append(HAPVideoResolution(width: UInt16(w), height: UInt16(h), frameRate: fps))
        }
        return HAPLegacyStreamingProfile(resolutions: resolutions)
    }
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
    public var streaming: HAPLegacyStreamingProfile
    /// Stable HAP accessory ID. When nil, `bridgeDatabase` assigns the next free
    /// sequential aid; a non-nil value is always honored so enabling or removing
    /// other cameras never renumbers this one.
    public var aid: Int?
    /// Number of simultaneously available `CameraRTPStreamManagement` service instances.
    /// HAP 11.7 requires at least two so different controllers can view the camera at once;
    /// matching Scrypted, eight stream slots are advertised so multiple Apple devices never
    /// collide with a "Camera in use" error.
    public var streamCount: Int
    /// When true the accessory also exposes the HomeKit Doorbell service (button press events)
    /// and advertises the doorbell recording trigger.
    public var isDoorbell: Bool
    /// HomeKit Secure Video model: classic (HDS) or 17.99 (buffer/CMAF).
    public var hksvVersion: HKSVVersion
    /// Camera codec string (for example "H.264" or "H.265"); selects the 17.99 tier codec.
    public var codec: String

    public static let defaultStreamCount = 8

    public init(
        id: String,
        name: String,
        manufacturer: String = "SwiftNVR",
        model: String = "SwiftNVR Camera",
        firmwareRevision: String = "1.0.0",
        serialNumber: String? = nil,
        streaming: HAPLegacyStreamingProfile = .default,
        aid: Int? = nil,
        streamCount: Int = HAPCameraAccessorySpec.defaultStreamCount,
        isDoorbell: Bool = false,
        hksvVersion: HKSVVersion = .classic,
        codec: String = ""
    ) {
        self.id = id
        self.name = name
        self.manufacturer = manufacturer
        self.model = model
        self.firmwareRevision = firmwareRevision
        self.serialNumber = serialNumber
        self.streaming = streaming
        self.aid = aid
        self.streamCount = streamCount
        self.isDoorbell = isDoorbell
        self.hksvVersion = hksvVersion
        self.codec = codec
    }
}

// MARK: - Builder

/// Builds the bridge and bridged IP camera accessory database for classic HomeKit Secure Video
/// plus legacy RTP live streaming.
///
/// Every camera accessory carries Accessory Information, `CameraRTPStreamManagement` (live
/// H.264/Opus RTP over SRTP), `Microphone`, `CameraOperatingMode`, a `MotionSensor`,
/// `DataStreamTransportManagement` and `CameraRecordingManagement` (H.264/AAC fragmented MP4
/// recording). `CameraRecordingManagement` is linked to the MotionSensor and
/// DataStreamTransportManagement services, as required by HomeKit Secure Video validation.
public enum HAPCameraAccessoryBuilder {
    /// Builds the bridge accessory (aid 1) plus one bridged camera accessory per camera.
    /// Aids come from `spec.aid` when set (persisted per camera, so adding or removing
    /// another camera never renumbers this one); specs without an aid get the next
    /// unused sequential aid starting at 2.
    public static func bridgeDatabase(
        identity: HAPBridgeIdentity,
        cameras: [HAPCameraAccessorySpec],
        firmwareRevision: String = "1.0.0"
    ) -> HAPAccessoryDatabase {
        var accessories: [HAPAccessory] = [bridgeAccessory(identity: identity, firmwareRevision: firmwareRevision)]
        var usedAIDs: Set<Int> = [1]
        for spec in cameras {
            var aid = spec.aid ?? 0
            if aid < 2 || usedAIDs.contains(aid) {
                aid = 2
                while usedAIDs.contains(aid) { aid += 1 }
            }
            usedAIDs.insert(aid)
            accessories.append(cameraAccessory(aid: aid, spec: spec))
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

    /// HKSV recording resolutions for a camera, derived from its live-streaming profile so
    /// the advertised resolutions keep the camera's native aspect. The previous fixed 16:9
    /// list letterboxed non-16:9 cameras (e.g. a 4:3 doorbell at 1920×1440 would record
    /// into a 1920×1080 canvas, leaving large black bars). HKSV caps at 1080p, so tiers
    /// with a long edge above 1920 are dropped; falls back to the defaults when nothing
    /// qualifies.
    private static func recordingResolutions(from streaming: HAPLegacyStreamingProfile) -> [HKSVVideoAttributes] {
        var seen = Set<String>()
        var result: [HKSVVideoAttributes] = []
        for resolution in streaming.resolutions {
            guard max(resolution.width, resolution.height) <= 1920 else { continue }
            guard seen.insert("\(resolution.width)x\(resolution.height)").inserted else { continue }
            result.append(HKSVVideoAttributes(width: resolution.width, height: resolution.height, frameRate: resolution.frameRate))
        }
        return result.isEmpty ? HKSVRecordingCapabilities.defaultResolutions : result
    }

    // MARK: - HKSV 17.99 profile

    /// Deterministic UUID derived from a string (FNV-1a, two 64-bit lanes). Used for the
    /// 17.99 sensor UUID and per-tier stream identifiers so the accessory database is
    /// stable across bridge restarts without extra persisted state.
    public static func deterministicUUID(for key: String) -> UUID {
        func lane(_ seed: UInt64) -> UInt64 {
            var hash = seed
            for byte in key.utf8 {
                hash ^= UInt64(byte)
                hash &*= 0x100_0000_01B3
            }
            return hash
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        for (index, value) in [lane(0xCBF2_9CE4_8422_2325), lane(0x9E37_79B9_7F4A_7C15)].enumerated() {
            for shift in stride(from: 0, to: 64, by: 8) {
                bytes[index * 8 + shift / 8] = UInt8(truncatingIfNeeded: value >> shift)
            }
        }
        return UUID(uuidString: String(format: "%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
                                       bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5],
                                       bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11],
                                       bytes[12], bytes[13], bytes[14], bytes[15]))!
    }

    public static func sensorUUID(forCameraID id: String) -> UUID {
        deterministicUUID(for: "hksv1799-sensor-\(id)")
    }

    /// One advertised 17.99 video tier.
    public struct HKSV1799VideoTier: Sendable, Equatable {
        public let quality: HKSV1799Quality
        public let width: UInt16
        public let height: UInt16
        public let frameRate: UInt8
        public let averageBitrateKbps: UInt32
        public let peakBitrateKbps: UInt32
    }

    /// Guide bitrate ladder by height (average/peak kbps).
    private static func hksv1799Bitrates(forHeight height: Int) -> (average: UInt32, peak: UInt32) {
        switch height {
        case 2160...: (4500, 5000)
        case 1440..<2160: (2800, 3000)
        case 1080..<1440: (1700, 1800)
        case 720..<1080: (768, 800)
        default: (180, 190)
        }
    }

    private static func aspectWidth(forHeight height: Int, nativeWidth: Int, nativeHeight: Int) -> Int {
        max(16, Int((Double(nativeWidth) * Double(height) / Double(max(1, nativeHeight))).rounded()) & ~1)
    }

    /// Tiers derived from the camera's native resolution (first streaming resolution):
    /// High = native, Medium = 1080p when native is taller than 1080p else 720p,
    /// Low = 360p, preserving aspect and deduplicated against the native size.
    public static func hksv1799VideoTiers(from streaming: HAPLegacyStreamingProfile) -> [HKSV1799VideoTier] {
        let native = streaming.resolutions.first ?? HAPVideoResolution.hd1080p30
        var candidates: [(HKSV1799Quality, Int, Int, UInt8)] = [(.high, Int(native.width), Int(native.height), 30)]
        let mediumHeight = native.height > 1080 ? 1080 : min(720, Int(native.height))
        if mediumHeight < Int(native.height) {
            candidates.append((.medium, aspectWidth(forHeight: mediumHeight, nativeWidth: Int(native.width), nativeHeight: Int(native.height)), mediumHeight, 30))
        }
        let lowHeight = min(360, Int(native.height))
        if lowHeight < Int(native.height) {
            candidates.append((.low, aspectWidth(forHeight: lowHeight, nativeWidth: Int(native.width), nativeHeight: Int(native.height)), lowHeight, 15))
        }
        var seen = Set<String>()
        return candidates.compactMap { quality, width, height, frameRate in
            guard width <= Int(native.width), height <= Int(native.height), seen.insert("\(width)x\(height)").inserted else { return nil }
            let bitrates = hksv1799Bitrates(forHeight: height)
            return HKSV1799VideoTier(quality: quality, width: UInt16(width), height: UInt16(height),
                                     frameRate: frameRate, averageBitrateKbps: bitrates.average, peakBitrateKbps: bitrates.peak)
        }
    }

    /// Camera Capabilities TLV8 for a 17.99 camera: one primary sensor with one video
    /// stream per derived tier.
    public static func hksv1799Capabilities(spec: HAPCameraAccessorySpec) -> Data {
        let sensor = sensorUUID(forCameraID: spec.id)
        let native = spec.streaming.resolutions.first ?? HAPVideoResolution.hd1080p30
        let streams = hksv1799VideoTiers(from: spec.streaming).map { tier in
            HKSV1799VideoStreamCapability(
                identifier: deterministicUUID(for: "hksv1799-stream-\(spec.id)-\(tier.quality.rawValue)"),
                quality: tier.quality,
                width: tier.width,
                height: tier.height,
                frameRate: tier.frameRate,
                averageBitrateKbps: tier.averageBitrateKbps,
                peakBitrateKbps: tier.peakBitrateKbps
            )
        }
        return HKSV1799CameraCapabilities(sensors: [
            HKSV1799SensorCapability(
                dimensions: HKSV1799SensorDimensions(width: native.width, height: native.height),
                sensorUUID: sensor,
                sensorType: .primary,
                intent: .main,
                videoStreams: streams
            ),
        ]).encoded
    }

    /// Codec of the camera's native capture stream: HEVC when the camera's codec
    /// string mentions H.265/HEVC, H.264 otherwise. Used to decide pass-through
    /// vs. transcode in the live paths; recording buffers stay source-codec.
    public static func hksv1799SourceVideoCodec(forCodec codec: String) -> HKSV1799VideoCodec {
        let lowered = codec.lowercased()
        return lowered.contains("265") || lowered.contains("hevc") ? .h265 : .h264
    }

    public static func hksv1799SourceVideoCodec(for spec: HAPCameraAccessorySpec) -> HKSV1799VideoCodec {
        hksv1799SourceVideoCodec(forCodec: spec.codec)
    }

    /// Live video codec for 17.99 cameras: always H.265. A camera sourcing H.265
    /// passes through natively; a camera sourcing H.264 is decoded and
    /// re-encoded to H.265 by the live paths (multi-tier / WebRTC).
    public static let hksv1799LiveVideoCodec: HKSV1799VideoCodec = .h265

    /// Supported Video Stream Tiers (`8043`) for a 17.99 camera: the derived
    /// `hksv1799VideoTiers(from:)` ladder, numbered 1...n in high-to-low order with
    /// payload type 99 and target bitrate taken from the guide's average bitrate.
    /// Live tiers are always H.265 (see `hksv1799LiveVideoCodec`).
    public static func hksv1799SupportedVideoStreamTiers(spec: HAPCameraAccessorySpec) -> HKSV1799SupportedVideoStreamTiers {
        HKSV1799SupportedVideoStreamTiers(
            codec: hksv1799LiveVideoCodec,
            payloadType: HKSV1799Identifiers.videoPayloadType,
            tiers: hksv1799VideoTiers(from: spec.streaming).enumerated().map { index, tier in
                HKSV1799VideoStreamTier(
                    id: UInt32(index + 1),
                    quality: tier.quality,
                    targetBitrateKbps: tier.averageBitrateKbps,
                    width: tier.width,
                    height: tier.height,
                    frameRate: tier.frameRate
                )
            }
        )
    }

    /// Supported Audio Stream Tiers (`8044`): exactly one Opus tier, payload type 110,
    /// 24 kbps, 48 kHz reported, 16-bit, 20 ms packets, mono.
    public static func hksv1799SupportedAudioStreamTiers() -> HKSV1799SupportedAudioStreamTiers {
        HKSV1799SupportedAudioStreamTiers(
            codec: .opus,
            payloadType: HKSV1799Identifiers.audioPayloadType,
            tiers: [
                HKSV1799AudioStreamTier(
                    id: 1,
                    targetBitrateBps: 24_000,
                    sampleRate: .khz48,
                    bitDepth: .bits16,
                    packetTimeMs: 20,
                    channels: 1
                ),
            ]
        )
    }

    /// Supported RTP Configuration (`00000116`) for the multi-tier service: only
    /// AES_CM_128_HMAC_SHA1_80 (suite 0).
    public static func hksv1799SupportedRTPConfiguration() -> Data {
        supportedRTPConfiguration(cryptoSuites: [0])
    }

    /// Builds one bridged camera accessory with live RTP and classic HomeKit Secure Video services.
    public static func cameraAccessory(aid: Int, spec: HAPCameraAccessorySpec) -> HAPAccessory {
        if spec.hksvVersion == .new17_99 {
            return cameraAccessory1799(aid: aid, spec: spec)
        }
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

        // CameraRTPStreamManagement instances (live view over legacy H.264/Opus RTP/SRTP).
        // HAP 11.7 requires a distinct service for each simultaneously streamable session;
        // advertise multiple identical slots so separate controllers can watch at once.
        let streamingStatus = TLV8([TLV8.Item(type: 0x01, value: Data([0x00]))]).encoded
        let streamingStatusValue = streamingStatus.base64EncodedString()
        let videoConfigurationValue = supportedVideoStreamConfiguration(spec.streaming).base64EncodedString()
        let audioConfigurationValue = supportedAudioStreamConfiguration(spec.streaming).base64EncodedString()
        let rtpConfigurationValue = supportedRTPConfiguration(cryptoSuites: spec.streaming.srtpCryptoSuites).base64EncodedString()
        let streamCount = max(1, min(spec.streamCount, 16))
        func makeRTPStreamService() -> HAPService {
            builder.service(HAPServiceType.cameraRTPStreamManagement) { node in
                [
                    node.characteristic(
                        HAPCharacteristicType.active, [.pairedRead, .pairedWrite, .notify], .uint8,
                        value: .int(1), minValue: 0, maxValue: 1, minStep: 1
                    ),
                    node.characteristic(HAPCharacteristicType.streamingStatus, [.pairedRead, .notify], .tlv8, value: .string(streamingStatusValue)),
                    node.characteristic(HAPCharacteristicType.supportedVideoStreamConfiguration, [.pairedRead], .tlv8, value: .string(videoConfigurationValue)),
                    node.characteristic(HAPCharacteristicType.supportedAudioStreamConfiguration, [.pairedRead], .tlv8, value: .string(audioConfigurationValue)),
                    node.characteristic(HAPCharacteristicType.supportedRTPConfiguration, [.pairedRead], .tlv8, value: .string(rtpConfigurationValue)),
                    node.characteristic(HAPCharacteristicType.selectedRTPStreamConfiguration, [.pairedRead, .pairedWrite], .tlv8),
                    node.characteristic(HAPCharacteristicType.setupEndpoints, [.pairedRead, .pairedWrite], .tlv8),
                ]
            }
        }
        // Keep the first stream service in the original position so the IIDs of the microphone,
        // motion sensor, HDS transport and recording services remain stable for controllers that
        // cached the earlier single-stream accessory database. Extra simultaneous stream slots
        // are appended after the recording service.
        services.append(makeRTPStreamService())

        // Microphone (HAP cameras expose audio input; live audio is carried in the RTP stream).
        let microphone = builder.service(HAPServiceType.microphone) { node in
            [
                node.characteristic(HAPCharacteristicType.mute, [.pairedRead, .pairedWrite, .notify], .bool, value: .bool(false)),
                node.characteristic(
                    HAPCharacteristicType.volume, [.pairedRead, .pairedWrite, .notify], .uint8,
                    value: .int(100), unit: "percentage", minValue: 0, maxValue: 100, minStep: 1
                ),
            ]
        }
        services.append(microphone)

        // CameraOperatingMode (recording/camera switches controlled from the Home app).
        let operatingMode = builder.service(HAPServiceType.cameraOperatingMode) { node in
            [
                node.characteristic(
                    HAPCharacteristicType.eventSnapshotsActive, [.pairedRead, .pairedWrite, .notify], .uint8,
                    value: .int(1), minValue: 0, maxValue: 1, minStep: 1
                ),
                node.characteristic(
                    HAPCharacteristicType.homeKitCameraActive, [.pairedRead, .pairedWrite, .notify], .uint8,
                    value: .int(1), minValue: 0, maxValue: 1, minStep: 1
                ),
                node.characteristic(
                    HAPCharacteristicType.periodicSnapshotsActive, [.pairedRead, .pairedWrite, .notify], .uint8,
                    value: .int(1), minValue: 0, maxValue: 1, minStep: 1
                ),
                node.characteristic(
                    HAPCharacteristicType.cameraOperatingModeIndicator, [.pairedRead, .pairedWrite, .notify, .timedWrite], .uint8,
                    value: .int(0), minValue: 0, maxValue: 1, minStep: 1
                ),
                node.characteristic(
                    HAPCharacteristicType.manuallyDisabled, [.pairedRead, .pairedWrite, .notify, .timedWrite], .uint8,
                    value: .int(0), minValue: 0, maxValue: 1, minStep: 1
                ),
            ]
        }
        services.append(operatingMode)

        // MotionSensor (HKSV event trigger; StatusActive mirrors HomeKitCameraActive).
        let motion = builder.service(HAPServiceType.motionSensor) { node in
            [
                node.characteristic(HAPCharacteristicType.motionDetected, [.pairedRead, .notify], .bool, value: .bool(false)),
                node.characteristic(HAPCharacteristicType.statusActive, [.pairedRead, .notify], .bool, value: .bool(true)),
            ]
        }
        services.append(motion)

        // DataStreamTransportManagement (HDS TCP transport for recording fragments).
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

        // CameraRecordingManagement (classic HKSV, H.264 + AAC fragmented MP4 over HDS dataSend).
        let recording = builder.service(
            HAPServiceType.cameraRecordingManagement,
            linkedServices: [motion.iid, dataStream.iid]
        ) { node in
            [
                node.characteristic(
                    HAPCharacteristicType.active, [.pairedRead, .pairedWrite, .notify], .uint8,
                    value: .int(0), minValue: 0, maxValue: 1, minStep: 1
                ),
                node.characteristic(
                    HAPCharacteristicType.recordingAudioActive, [.pairedRead, .pairedWrite, .notify, .timedWrite], .uint8,
                    value: .int(1), minValue: 0, maxValue: 1, minStep: 1
                ),
                node.characteristic(
                    HAPCharacteristicType.supportedCameraRecordingConfiguration, [.pairedRead, .notify], .tlv8,
                    value: .string(HKSVRecordingCapabilities.supportedCameraRecordingConfiguration(
                        prebufferMs: 15_000,
                        eventTriggerOptions: spec.isDoorbell ? 0x03 : 0x01
                    ).base64EncodedString())
                ),
                node.characteristic(
                    HAPCharacteristicType.supportedVideoRecordingConfiguration, [.pairedRead, .notify], .tlv8,
                    value: .string(HKSVRecordingCapabilities.supportedVideoRecordingConfiguration(resolutions: recordingResolutions(from: spec.streaming)).base64EncodedString())
                ),
                node.characteristic(
                    HAPCharacteristicType.supportedAudioRecordingConfiguration, [.pairedRead, .notify], .tlv8,
                    value: .string(HKSVRecordingCapabilities.supportedAudioRecordingConfiguration().base64EncodedString())
                ),
                node.characteristic(HAPCharacteristicType.selectedCameraRecordingConfiguration, [.pairedRead, .pairedWrite, .notify], .tlv8),
            ]
        }
        services.append(recording)

        if streamCount > 1 {
            for _ in 1..<streamCount {
                services.append(makeRTPStreamService())
            }
        }

        if spec.isDoorbell {
            // Speaker (HAP 113): advertises two-way audio so the Home app shows the Talk control.
            // Name is a required characteristic of the Speaker service. Talkback audio arrives on
            // the live RTP session's audio port and is forwarded to the camera's ONVIF backchannel.
            // Appended before the Doorbell service for stable IIDs.
            let speaker = builder.service(HAPServiceType.speaker) { node in
                [
                    node.characteristic(HAPCharacteristicType.name, [.pairedRead], .string, value: .string(spec.name)),
                    node.characteristic(HAPCharacteristicType.mute, [.pairedRead, .pairedWrite, .notify], .bool, value: .bool(false)),
                    node.characteristic(
                        HAPCharacteristicType.volume, [.pairedRead, .pairedWrite, .notify], .uint8,
                        value: .int(100), unit: "percentage", minValue: 0, maxValue: 100, minStep: 1
                    ),
                ]
            }
            services.append(speaker)

            // Doorbell (HAP 121): the primary service of the video doorbell profile. Name and
            // ProgrammableSwitchEvent are its required characteristics. HAP 9.75 requires the
            // event-only ProgrammableSwitchEvent to have no value (null) in the attribute
            // database for IP accessories; presses are delivered as notifications only.
            let doorbell = builder.service(
                HAPServiceType.doorbell,
                primary: true
            ) { node in
                [
                    node.characteristic(HAPCharacteristicType.name, [.pairedRead], .string, value: .string(spec.name)),
                    node.characteristic(
                        HAPCharacteristicType.programmableSwitchEvent, [.pairedRead, .notify], .uint8,
                        minValue: 0, maxValue: 2, minStep: 1
                    ),
                ]
            }
            services.append(doorbell)
        }

        return HAPAccessory(aid: aid, services: services)
    }

    /// Builds one bridged camera accessory for HKSV 17.99: classic RTP live view kept,
    /// recording replaced by the CMAF buffer/publishing model. Multi-tier RTP (8031) is
    /// advertised alongside the classic RTP slots; WebRTC (8031 in the guide's numbering
    /// for the WebRTC service) is not advertised until its handler exists.
    public static func cameraAccessory1799(aid: Int, spec: HAPCameraAccessorySpec) -> HAPAccessory {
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

        // Camera Multi-Tier RTP Stream Management (8031): Setup Endpoints (00000118),
        // tier advertisements, RTP Streaming Control (8045), Streaming Enabled (8041)
        // and StatusActive (00000075) plus the deterministic Sensor UUID (805B).
        // Handled by HAPMultiTierHandler; classic CameraRTPStreamManagement slots above
        // keep serving legacy live view.
        var multiTierRTP = builder.service(HAPUUID.full("8031")) { node in
            [
                node.characteristic(
                    "8041", [.pairedRead, .pairedWrite, .additionalAuthorization, .timedWrite, .notify], .bool, value: .bool(true)
                ),
                node.characteristic(HAPCharacteristicType.statusActive, [.pairedRead, .notify], .bool, value: .bool(true)),
                node.characteristic(
                    "8043", [.pairedRead, .notify], .tlv8,
                    value: .string(hksv1799SupportedVideoStreamTiers(spec: spec).encoded.base64EncodedString())
                ),
                node.characteristic(
                    "8044", [.pairedRead, .notify], .tlv8,
                    value: .string(hksv1799SupportedAudioStreamTiers().encoded.base64EncodedString())
                ),
                node.characteristic(
                    HAPCharacteristicType.supportedRTPConfiguration, [.pairedRead], .tlv8,
                    value: .string(hksv1799SupportedRTPConfiguration().base64EncodedString())
                ),
                node.characteristic(HAPCharacteristicType.setupEndpoints, [.pairedRead, .pairedWrite], .tlv8),
                node.characteristic("8045", [.pairedRead, .pairedWrite, .writeResponse], .tlv8),
                node.characteristic(
                    "805B", [.pairedRead], .data,
                    value: .string(HAPUUIDBytes.data(from: sensorUUID(forCameraID: spec.id)).base64EncodedString())
                ),
            ]
        }
        // Camera WebRTC Stream Management (8033): solicit-offer / provide-answer /
        // streaming control / reoffer / update-session, session count, tiers and
        // Streaming Enabled. Handled by HAPWebRTCHandler.
        var webRTC = builder.service(HAPUUID.full("8033")) { node in
            [
                node.characteristic("8053", [.pairedRead, .pairedWrite, .writeResponse], .tlv8),
                node.characteristic("8054", [.pairedRead, .pairedWrite, .writeResponse], .tlv8),
                node.characteristic("8056", [.pairedRead, .pairedWrite, .writeResponse], .tlv8),
                node.characteristic("8057", [.pairedRead, .notify], .uint8, value: .int(0), minValue: 0, maxValue: 255, minStep: 1),
                node.characteristic("8058", [.pairedRead, .pairedWrite, .writeResponse], .tlv8),
                node.characteristic("805C", [.pairedRead, .pairedWrite, .writeResponse], .tlv8),
                node.characteristic(
                    "8059", [.pairedRead, .notify], .tlv8,
                    value: .string(hksv1799SupportedVideoStreamTiers(spec: spec).encoded.base64EncodedString())
                ),
                node.characteristic(
                    "805A", [.pairedRead, .notify], .tlv8,
                    value: .string(hksv1799SupportedAudioStreamTiers().encoded.base64EncodedString())
                ),
                node.characteristic(
                    "8041", [.pairedRead, .pairedWrite, .additionalAuthorization, .timedWrite, .notify], .bool, value: .bool(true)
                ),
                node.characteristic(
                    "805B", [.pairedRead], .data,
                    value: .string(HAPUUIDBytes.data(from: sensorUUID(forCameraID: spec.id)).base64EncodedString())
                ),
            ]
        }
        // The multi-tier and WebRTC services must be linked to each other:
        // without the links a hub reads the camera's tiers and stops, and
        // the viewer gets no picture (HKSV3 field testing).
        multiTierRTP.linkedServices = [webRTC.iid]
        webRTC.linkedServices = [multiTierRTP.iid]
        services.append(multiTierRTP)
        services.append(webRTC)

        // Classic RTP live view, identical slots to the classic profile.
        let streamingStatus = TLV8([TLV8.Item(type: 0x01, value: Data([0x00]))]).encoded
        let streamingStatusValue = streamingStatus.base64EncodedString()
        let videoConfigurationValue = supportedVideoStreamConfiguration(spec.streaming).base64EncodedString()
        let audioConfigurationValue = supportedAudioStreamConfiguration(spec.streaming).base64EncodedString()
        let rtpConfigurationValue = supportedRTPConfiguration(cryptoSuites: spec.streaming.srtpCryptoSuites).base64EncodedString()
        let streamCount = max(1, min(spec.streamCount, 16))
        func makeRTPStreamService() -> HAPService {
            builder.service(HAPServiceType.cameraRTPStreamManagement) { node in
                [
                    node.characteristic(
                        HAPCharacteristicType.active, [.pairedRead, .pairedWrite, .notify], .uint8,
                        value: .int(1), minValue: 0, maxValue: 1, minStep: 1
                    ),
                    node.characteristic(HAPCharacteristicType.streamingStatus, [.pairedRead, .notify], .tlv8, value: .string(streamingStatusValue)),
                    node.characteristic(HAPCharacteristicType.supportedVideoStreamConfiguration, [.pairedRead], .tlv8, value: .string(videoConfigurationValue)),
                    node.characteristic(HAPCharacteristicType.supportedAudioStreamConfiguration, [.pairedRead], .tlv8, value: .string(audioConfigurationValue)),
                    node.characteristic(HAPCharacteristicType.supportedRTPConfiguration, [.pairedRead], .tlv8, value: .string(rtpConfigurationValue)),
                    node.characteristic(HAPCharacteristicType.selectedRTPStreamConfiguration, [.pairedRead, .pairedWrite], .tlv8),
                    node.characteristic(HAPCharacteristicType.setupEndpoints, [.pairedRead, .pairedWrite], .tlv8),
                ]
            }
        }
        services.append(makeRTPStreamService())

        let microphone = builder.service(HAPServiceType.microphone) { node in
            [
                node.characteristic(HAPCharacteristicType.mute, [.pairedRead, .pairedWrite, .notify], .bool, value: .bool(false)),
                node.characteristic(
                    HAPCharacteristicType.volume, [.pairedRead, .pairedWrite, .notify], .uint8,
                    value: .int(100), unit: "percentage", minValue: 0, maxValue: 100, minStep: 1
                ),
            ]
        }
        services.append(microphone)

        // Camera Global Operating Mode (8032, guide §3.2): HomeKitCameraActive,
        // StreamingEnabled and the operating-mode indicator. HomeKitCameraActive
        // and StreamingEnabled are admin-only + timed-write on 17.99.
        let operatingMode = builder.service(HAPServiceType.cameraGlobalOperatingMode) { node in
            [
                node.characteristic(
                    HAPCharacteristicType.homeKitCameraActive, [.pairedRead, .pairedWrite, .additionalAuthorization, .timedWrite, .notify], .uint8,
                    value: .int(1), minValue: 0, maxValue: 1, minStep: 1
                ),
                node.characteristic(
                    "8041", [.pairedRead, .pairedWrite, .additionalAuthorization, .timedWrite, .notify], .bool, value: .bool(true)
                ),
                node.characteristic(
                    HAPCharacteristicType.cameraOperatingModeIndicator, [.pairedRead, .pairedWrite, .notify, .timedWrite], .uint8,
                    value: .int(0), minValue: 0, maxValue: 1, minStep: 1
                ),
                node.characteristic(
                    HAPCharacteristicType.manuallyDisabled, [.pairedRead, .pairedWrite, .notify, .timedWrite], .uint8,
                    value: .int(0), minValue: 0, maxValue: 1, minStep: 1
                ),
            ]
        }
        services.append(operatingMode)

        // Camera Capabilities (8010): version string + one-sensor TLV8.
        let capabilities = builder.service(HAPUUID.full("8010")) { node in
            [
                node.characteristic(HAPUUID.full("8011"), [.pairedRead], .tlv8,
                                    value: .string(hksv1799Capabilities(spec: spec).base64EncodedString())),
                node.characteristic(HAPCharacteristicType.version, [.pairedRead], .string, value: .string(HKSV1799Identifiers.versionString)),
            ]
        }
        services.append(capabilities)

        // Motion Sensor (85) with Contributing Sensors + Motion Enabled.
        let sensor = sensorUUID(forCameraID: spec.id)
        let motion = builder.service(HAPServiceType.motionSensor) { node in
            [
                node.characteristic(HAPCharacteristicType.motionDetected, [.pairedRead, .notify], .bool, value: .bool(false)),
                node.characteristic(HAPCharacteristicType.statusActive, [.pairedRead, .notify], .bool, value: .bool(true)),
                node.characteristic(HAPUUID.full("8086"), [.pairedRead, .notify], .tlv8,
                                    value: .string(HKSV1799ContributingSensor.encodeList([HKSV1799ContributingSensor(sensorUUID: sensor)]).base64EncodedString())),
                node.characteristic(HAPUUID.full("8087"), [.pairedRead, .pairedWrite, .additionalAuthorization, .timedWrite, .notify], .bool, value: .bool(true)),
            ]
        }
        services.append(motion)

        // Camera Motion Zones (8021), version 2, initially empty. Version is a
        // required characteristic of this service.
        let zones = builder.service(HAPUUID.full("8021")) { node in
            [
                node.characteristic(HAPCharacteristicType.version, [.pairedRead], .string, value: .string(HKSV1799Identifiers.versionString)),
                node.characteristic(HAPCharacteristicType.active, [.pairedRead, .pairedWrite, .notify], .uint8,
                                    value: .int(1), minValue: 0, maxValue: 1, minStep: 1),
                node.characteristic(HAPUUID.full("8022"), [.pairedRead, .pairedWrite], .tlv8,
                                    value: .string(HKSV1799CameraZones(zones: []).encoded.base64EncodedString())),
            ]
        }
        services.append(zones)

        // Camera Buffer Management (8000), and 204's required configuration
        // characteristics are classic-HKSV only. HAP-python likewise omits
        // 204 from HKSV3 cameras.

        // Camera Buffer Management (8000): buffer upload/activity/events + publishing point.
        let bufferManagement = builder.service(HAPUUID.full("8000")) { node in
            [
                node.characteristic(HAPUUID.full("8013"), [.pairedRead, .pairedWrite, .writeResponse], .tlv8),
                node.characteristic(HAPUUID.full("8014"), [.pairedRead, .pairedWrite, .writeResponse], .tlv8),
                node.characteristic(HAPUUID.full("8015"), [.pairedRead, .notify], .uint32, value: .uint(0), minValue: 0, maxValue: Double(UInt32.max), minStep: 1),
                node.characteristic(HAPUUID.full("8016"), [.pairedRead, .pairedWrite], .tlv8),
                node.characteristic(HAPUUID.full("8017"), [.pairedWrite], .tlv8),
            ]
        }
        services.append(bufferManagement)

        // Camera Key Management (8050): key install (write-response) + current key ID.
        let keyManagement = builder.service(HAPUUID.full("8050")) { node in
            [
                node.characteristic(HAPUUID.full("8051"), [.pairedWrite, .timedWrite], .tlv8),
                node.characteristic(HAPUUID.full("8052"), [.pairedRead, .notify], .tlv8),
            ]
        }
        services.append(keyManagement)

        // Camera Client Certificate Management (8080): CSR + certificate install, status.
        let certificateManagement = builder.service(HAPUUID.full("8080")) { node in
            [
                node.characteristic(HAPUUID.full("8081"), [.pairedRead, .pairedWrite, .writeResponse], .tlv8),
                node.characteristic(HAPUUID.full("8082"), [.pairedRead, .pairedWrite, .timedWrite], .tlv8),
                node.characteristic(HAPUUID.full("8083"), [.pairedRead, .notify], .tlv8,
                                    value: .string(HKSV1799CameraClientCertificateStatus(needsUpdate: true).encoded.base64EncodedString())),
            ]
        }
        services.append(certificateManagement)

        if streamCount > 1 {
            for _ in 1..<streamCount {
                services.append(makeRTPStreamService())
            }
        }

        if spec.isDoorbell {
            let speaker = builder.service(HAPServiceType.speaker) { node in
                [
                    node.characteristic(HAPCharacteristicType.name, [.pairedRead], .string, value: .string(spec.name)),
                    node.characteristic(HAPCharacteristicType.mute, [.pairedRead, .pairedWrite, .notify], .bool, value: .bool(false)),
                    node.characteristic(
                        HAPCharacteristicType.volume, [.pairedRead, .pairedWrite, .notify], .uint8,
                        value: .int(100), unit: "percentage", minValue: 0, maxValue: 100, minStep: 1
                    ),
                ]
            }
            services.append(speaker)
            let doorbell = builder.service(HAPServiceType.doorbell, primary: true) { node in
                [
                    node.characteristic(HAPCharacteristicType.name, [.pairedRead], .string, value: .string(spec.name)),
                    node.characteristic(
                        HAPCharacteristicType.programmableSwitchEvent, [.pairedRead, .notify], .uint8,
                        minValue: 0, maxValue: 2, minStep: 1
                    ),
                ]
            }
            services.append(doorbell)
        }

        // Last, so that adding them did not renumber an already paired camera.
        // Data Stream Transport Management carries recordings and snapshots;
        // 17.99 Recording Management holds only the two switches.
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
        let recording = builder.service(HAPServiceType.cameraRecordingManagement) { node in
            [
                node.characteristic(
                    HAPCharacteristicType.active, [.pairedRead, .pairedWrite, .notify], .uint8,
                    value: .int(0), minValue: 0, maxValue: 1, minStep: 1
                ),
                node.characteristic(
                    HAPCharacteristicType.recordingAudioActive, [.pairedRead, .pairedWrite, .notify, .timedWrite], .uint8,
                    value: .int(1), minValue: 0, maxValue: 1, minStep: 1
                ),
            ]
        }
        services.append(recording)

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
        linkedServices: [Int] = [],
        _ characteristics: (NodeBuilder) -> [HAPCharacteristic]
    ) -> HAPService {
        let serviceIID = allocateIID()
        return HAPService(
            iid: serviceIID,
            type: type,
            characteristics: characteristics(self),
            primary: primary,
            linkedServices: linkedServices
        )
    }
}
