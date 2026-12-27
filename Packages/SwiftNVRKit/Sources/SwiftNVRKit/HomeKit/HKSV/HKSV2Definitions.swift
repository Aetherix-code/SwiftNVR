import Foundation

// MARK: - HAP type constants (HKSV v2 / HAP 17.99)

/// Service and characteristic UUIDs added by Apple's *HomeKit Secure Video Open Source
/// Compatibility Guide* (2026-06-03, HAP 17.99, "HKSV v2").
///
/// The constants are short HAP type identifiers; ``HAPUUID/full(_:)`` expands them to the
/// canonical `0000XXXX-0000-1000-8000-0026BB765291` form used on the wire.
public extension HAPServiceType {
    /// `0x8010` Camera Capabilities (`public.hap.service.camera-capabilities`).
    static let hksvCameraCapabilities = "8010"
    /// `0x8032` Camera Global Operating Mode (`public.hap.service.camera-global-operating-mode`).
    static let hksvCameraGlobalOperatingMode = "8032"
    /// `0x8021` Camera Motion Zones (`public.hap.service.camera-motion-zones`).
    static let hksvCameraMotionZones = "8021"
    /// `0x8000` Camera Buffer Management (`public.hap.service.camera-buffer-management`).
    static let hksvCameraBufferManagement = "8000"
    /// `0x8031` Camera Multi-Tier RTP Stream Management.
    static let hksvCameraMultiTierRTPStreamManagement = "8031"
    /// `0x8033` Camera WebRTC Stream Management.
    static let hksvCameraWebRTCStreamManagement = "8033"
    /// `0x8050` Camera Key Management.
    static let hksvCameraKeyManagement = "8050"
    /// `0x8080` Camera Client Certificate Management.
    static let hksvCameraClientCertificateManagement = "8080"
}

public extension HAPCharacteristicType {
    // MARK: Sensor and capabilities

    /// `0x805B` Sensor UUID — paired read, format `data` (16-byte UUID).
    static let sensorUUID = "805B"
    /// `0x8087` Motion Enabled — paired read/write, notify, timed write, admin-only write, boolean.
    static let motionEnabled = "8087"
    /// `0x8086` Contributing Sensors — paired read, notify, TLV8.
    static let contributingSensors = "8086"
    /// `0x77` Status Fault (classic HAP characteristic offered as optional on Motion Sensor).
    static let statusFault = "77"
    /// `0x7A` Status Tampered (classic HAP characteristic offered as optional on Motion Sensor).
    static let statusTampered = "7A"
    /// `0x79` Status Low Battery (classic HAP characteristic offered as optional on Motion Sensor).
    static let statusLowBattery = "79"
    /// `0x8011` Camera Capabilities — paired read, TLV8.
    static let cameraCapabilities = "8011"
    /// `0x8043` Supported Video Stream Tiers — paired read, notify, TLV8.
    static let supportedVideoStreamTiers = "8043"
    /// `0x8044` Supported Audio Stream Tiers — paired read, notify, TLV8.
    static let supportedAudioStreamTiers = "8044"
    /// `0x8041` Streaming Enabled — paired read/write, notify, timed write, admin-only write, boolean.
    static let streamingEnabled = "8041"

    // MARK: Camera zones

    /// `0x8022` Camera Zones — paired read/write, TLV8.
    static let cameraZones = "8022"

    // MARK: RTP streaming control

    /// `0x8045` RTP Streaming Control — paired read/write, write response, TLV8.
    static let rtpStreamingControl = "8045"

    // MARK: WebRTC

    /// `0x8053` WebRTC Solicit Offer — paired read/write, write response, TLV8.
    static let webRTCSolicitOffer = "8053"
    /// `0x8054` WebRTC Provide Answer — paired read/write, write response, TLV8.
    static let webRTCProvideAnswer = "8054"
    /// `0x8056` WebRTC Streaming Control — paired read/write, write response, TLV8.
    static let webRTCStreamingControl = "8056"
    /// `0x8057` WebRTC Number of Active Sessions — paired read, notify, uint8 (0...255).
    static let webRTCNumberOfActiveSessions = "8057"
    /// `0x8058` WebRTC Reoffer — paired read/write, write response, TLV8.
    static let webRTCReoffer = "8058"
    /// `0x805C` WebRTC Update Session — paired read/write, write response, TLV8.
    static let webRTCUpdateSession = "805C"
    /// `0x8059` WebRTC Supported Video Stream Tiers — paired read, notify, TLV8.
    static let webRTCSupportedVideoStreamTiers = "8059"
    /// `0x805A` WebRTC Supported Audio Stream Tiers — paired read, notify, TLV8.
    static let webRTCSupportedAudioStreamTiers = "805A"

    // MARK: Buffer management and recording

    /// `0x8013` Buffer Upload Command — paired read/write, write response, TLV8.
    static let bufferUploadCommand = "8013"
    /// `0x8017` Buffer Activity Command — paired write, TLV8.
    static let bufferActivityCommand = "8017"
    /// `0x8014` Buffer Event Command — paired read/write, write response, TLV8.
    static let bufferEventCommand = "8014"
    /// `0x8015` Buffer Event Sequence Number — paired read, notify, uint32.
    static let bufferEventSequenceNumber = "8015"
    /// `0x8016` Camera Recording Publishing Point — paired read/write, TLV8.
    static let cameraRecordingPublishingPoint = "8016"

    // MARK: Keys and certificates

    /// `0x8051` Camera Key — paired write, timed write, TLV8.
    static let cameraKey = "8051"
    /// `0x8052` Camera Key ID — paired read, notify, TLV8.
    static let cameraKeyID = "8052"
    /// `0x8081` Camera Client CSR — paired read/write, write response, TLV8.
    static let cameraClientCSR = "8081"
    /// `0x8082` Camera Client Certificate — paired read/write, timed write, TLV8.
    static let cameraClientCertificate = "8082"
    /// `0x8083` Camera Client Certificate Status — paired read, notify, TLV8.
    static let cameraClientCertificateStatus = "8083"
}

/// Version strings and fixed values defined by the HKSV v2 compatibility guide.
public enum HKSV2Constants {
    /// Version string reported by Camera Capabilities and Camera Motion Zones (`"17.99"`).
    public static let version = "17.99"
    /// Version of the Camera Capabilities TLV payload (field 1).
    public static let capabilitiesDataVersion: UInt8 = 1
    /// Version of the Camera Zones TLV payload (field 1).
    public static let zonesDataVersion: UInt8 = 2
    /// Version of HDS advertised by Data Stream Transport Management.
    public static let dataStreamManagementVersion = "1.0"
}

// MARK: - Metadata catalog

/// Admin-only access restrictions that are not part of HAP's wire `perms` list.
///
/// The guide lists "AdminOnly" alongside the JSON permissions for several characteristics.
/// ``HAPCharacteristicPermissions`` in the existing HAP core has no member for it and
/// `HAPCharacteristic` has no serialized field for it, so the restriction is recorded here for the
/// app's write policy to enforce instead of being smuggled into `perms`.
public struct HKSV2AdminAccess: OptionSet, Sendable, Hashable, Codable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let read = HKSV2AdminAccess(rawValue: 1 << 0)
    public static let write = HKSV2AdminAccess(rawValue: 1 << 1)
}

/// One characteristic definition from the guide: identity, format, permissions and limits.
public struct HKSV2CharacteristicDefinition: Sendable, Equatable {
    /// Canonical short HAP type identifier (for example `"8011"`).
    public let type: String
    public let name: String
    public let format: HAPCharacteristicFormat
    /// HAP JSON permissions (`perms`). Does not include ``adminOnly``.
    public let permissions: HAPCharacteristicPermissions
    /// Admin-only access recorded out of band (not serialized into `/accessories`).
    public let adminOnly: HKSV2AdminAccess
    public let minValue: Double?
    public let maxValue: Double?
    public let minStep: Double?
    public let maxLen: Int?

    public init(
        type: String,
        name: String,
        format: HAPCharacteristicFormat,
        permissions: HAPCharacteristicPermissions,
        adminOnly: HKSV2AdminAccess = [],
        minValue: Double? = nil,
        maxValue: Double? = nil,
        minStep: Double? = nil,
        maxLen: Int? = nil
    ) {
        self.type = HAPUUID.canonical(type)
        self.name = name
        self.format = format
        self.permissions = permissions
        self.adminOnly = adminOnly
        self.minValue = minValue
        self.maxValue = maxValue
        self.minStep = minStep
        self.maxLen = maxLen
    }
}

/// One service definition from the guide: required and optional characteristics.
public struct HKSV2ServiceDefinition: Sendable, Equatable {
    public let type: String
    public let name: String
    public let requiredCharacteristics: [String]
    public let optionalCharacteristics: [String]

    public init(type: String, name: String, required: [String], optional: [String] = []) {
        self.type = HAPUUID.canonical(type)
        self.name = name
        self.requiredCharacteristics = required.map(HAPUUID.canonical)
        self.optionalCharacteristics = optional.map(HAPUUID.canonical)
    }
}

/// The HKSV v2 service/characteristic catalog transcribed from the 2026-06-03 compatibility
/// guide, including the classic characteristics that the new services reuse.
public enum HKSV2Catalog {
    // MARK: Services

    public static let cameraCapabilities = HKSV2ServiceDefinition(
        type: HAPServiceType.hksvCameraCapabilities,
        name: "Camera Capabilities",
        required: [HAPCharacteristicType.version, HAPCharacteristicType.cameraCapabilities],
        optional: [HAPCharacteristicType.manuallyDisabled]
    )

    public static let cameraGlobalOperatingMode = HKSV2ServiceDefinition(
        type: HAPServiceType.hksvCameraGlobalOperatingMode,
        name: "Camera Global Operating Mode",
        required: [
            HAPCharacteristicType.homeKitCameraActive,
            HAPCharacteristicType.streamingEnabled,
            HAPCharacteristicType.cameraOperatingModeIndicator,
        ],
        optional: [
            HAPCharacteristicType.manuallyDisabled,
            HAPCharacteristicType.nightVision,
            HAPCharacteristicType.thirdPartyCameraActive,
        ]
    )

    public static let motionSensor = HKSV2ServiceDefinition(
        type: HAPServiceType.motionSensor,
        name: "Motion Sensor",
        required: [HAPCharacteristicType.motionDetected],
        optional: [
            HAPCharacteristicType.name,
            HAPCharacteristicType.statusActive,
            HAPCharacteristicType.statusFault,
            HAPCharacteristicType.statusTampered,
            HAPCharacteristicType.statusLowBattery,
            HAPCharacteristicType.contributingSensors,
            HAPCharacteristicType.motionEnabled,
        ]
    )

    public static let cameraMotionZones = HKSV2ServiceDefinition(
        type: HAPServiceType.hksvCameraMotionZones,
        name: "Camera Motion Zones",
        required: [
            HAPCharacteristicType.version,
            HAPCharacteristicType.active,
            HAPCharacteristicType.cameraZones,
        ]
    )

    public static let cameraBufferManagement = HKSV2ServiceDefinition(
        type: HAPServiceType.hksvCameraBufferManagement,
        name: "Camera Buffer Management",
        required: [
            HAPCharacteristicType.bufferUploadCommand,
            HAPCharacteristicType.bufferActivityCommand,
            HAPCharacteristicType.bufferEventCommand,
            HAPCharacteristicType.bufferEventSequenceNumber,
            HAPCharacteristicType.cameraRecordingPublishingPoint,
        ]
    )

    public static let cameraMultiTierRTPStreamManagement = HKSV2ServiceDefinition(
        type: HAPServiceType.hksvCameraMultiTierRTPStreamManagement,
        name: "Camera Multi-Tier RTP Stream Management",
        required: [
            HAPCharacteristicType.streamingEnabled,
            HAPCharacteristicType.statusActive,
            HAPCharacteristicType.supportedVideoStreamTiers,
            HAPCharacteristicType.supportedAudioStreamTiers,
            HAPCharacteristicType.supportedRTPConfiguration,
            HAPCharacteristicType.setupEndpoints,
            HAPCharacteristicType.rtpStreamingControl,
            HAPCharacteristicType.sensorUUID,
        ]
    )

    public static let cameraWebRTCStreamManagement = HKSV2ServiceDefinition(
        type: HAPServiceType.hksvCameraWebRTCStreamManagement,
        name: "Camera WebRTC Stream Management",
        required: [
            HAPCharacteristicType.webRTCSolicitOffer,
            HAPCharacteristicType.webRTCProvideAnswer,
            HAPCharacteristicType.webRTCStreamingControl,
            HAPCharacteristicType.webRTCNumberOfActiveSessions,
            HAPCharacteristicType.webRTCReoffer,
            HAPCharacteristicType.webRTCUpdateSession,
            HAPCharacteristicType.webRTCSupportedVideoStreamTiers,
            HAPCharacteristicType.webRTCSupportedAudioStreamTiers,
            HAPCharacteristicType.streamingEnabled,
            HAPCharacteristicType.sensorUUID,
        ]
    )

    /// The slim recording service defined by the guide: `Active` and `Recording Audio Active` only.
    public static let cameraRecordingManagement = HKSV2ServiceDefinition(
        type: HAPServiceType.cameraRecordingManagement,
        name: "Camera Recording Management",
        required: [HAPCharacteristicType.active, HAPCharacteristicType.recordingAudioActive]
    )

    public static let cameraKeyManagement = HKSV2ServiceDefinition(
        type: HAPServiceType.hksvCameraKeyManagement,
        name: "Camera Key Management",
        required: [HAPCharacteristicType.cameraKey, HAPCharacteristicType.cameraKeyID]
    )

    public static let cameraClientCertificateManagement = HKSV2ServiceDefinition(
        type: HAPServiceType.hksvCameraClientCertificateManagement,
        name: "Camera Client Certificate Management",
        required: [
            HAPCharacteristicType.cameraClientCSR,
            HAPCharacteristicType.cameraClientCertificate,
            HAPCharacteristicType.cameraClientCertificateStatus,
        ]
    )

    public static let dataStreamTransportManagement = HKSV2ServiceDefinition(
        type: HAPServiceType.dataStreamTransportManagement,
        name: "Data Stream Transport Management",
        required: [
            HAPCharacteristicType.supportedDataStreamTransportConfiguration,
            HAPCharacteristicType.setupDataStreamTransport,
            HAPCharacteristicType.version,
        ]
    )

    public static let legacyCameraRTPStreamManagement = HKSV2ServiceDefinition(
        type: HAPServiceType.cameraRTPStreamManagement,
        name: "Camera RTP Stream Management",
        required: [
            HAPCharacteristicType.active,
            HAPCharacteristicType.streamingStatus,
            HAPCharacteristicType.supportedVideoStreamConfiguration,
            HAPCharacteristicType.supportedAudioStreamConfiguration,
            HAPCharacteristicType.supportedRTPConfiguration,
            HAPCharacteristicType.selectedRTPStreamConfiguration,
            HAPCharacteristicType.setupEndpoints,
        ]
    )

    /// Services in the order the guide presents them.
    public static let services: [HKSV2ServiceDefinition] = [
        cameraCapabilities,
        cameraGlobalOperatingMode,
        motionSensor,
        cameraMotionZones,
        cameraBufferManagement,
        cameraMultiTierRTPStreamManagement,
        cameraWebRTCStreamManagement,
        cameraRecordingManagement,
        cameraKeyManagement,
        cameraClientCertificateManagement,
        dataStreamTransportManagement,
    ]

    // MARK: Characteristics from the guide

    public static let sensorUUID = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.sensorUUID,
        name: "Sensor UUID",
        format: .data,
        permissions: [.pairedRead]
    )

    public static let motionEnabled = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.motionEnabled,
        name: "Motion Enabled",
        format: .bool,
        permissions: [.pairedRead, .pairedWrite, .notify, .timedWrite],
        adminOnly: [.write]
    )

    public static let contributingSensors = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.contributingSensors,
        name: "Contributing Sensors",
        format: .tlv8,
        permissions: [.pairedRead, .notify]
    )

    public static let supportedVideoStreamTiers = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.supportedVideoStreamTiers,
        name: "Supported Video Stream Tiers",
        format: .tlv8,
        permissions: [.pairedRead, .notify]
    )

    public static let supportedAudioStreamTiers = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.supportedAudioStreamTiers,
        name: "Supported Audio Stream Tiers",
        format: .tlv8,
        permissions: [.pairedRead, .notify]
    )

    public static let streamingEnabled = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.streamingEnabled,
        name: "Streaming Enabled",
        format: .bool,
        permissions: [.pairedRead, .pairedWrite, .notify, .timedWrite],
        adminOnly: [.write]
    )

    public static let rtpStreamingControl = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.rtpStreamingControl,
        name: "RTP Streaming Control",
        format: .tlv8,
        permissions: [.pairedRead, .pairedWrite, .writeResponse]
    )

    public static let cameraCapabilitiesData = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.cameraCapabilities,
        name: "Camera Capabilities",
        format: .tlv8,
        permissions: [.pairedRead]
    )

    public static let cameraZones = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.cameraZones,
        name: "Camera Zones",
        format: .tlv8,
        permissions: [.pairedRead, .pairedWrite],
        adminOnly: [.write]
    )

    public static let cameraKey = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.cameraKey,
        name: "Camera Key",
        format: .tlv8,
        permissions: [.pairedWrite, .timedWrite],
        adminOnly: [.write]
    )

    public static let cameraKeyID = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.cameraKeyID,
        name: "Camera Key ID",
        format: .tlv8,
        permissions: [.pairedRead, .notify]
    )

    public static let bufferUploadCommand = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.bufferUploadCommand,
        name: "Buffer Upload Command",
        format: .tlv8,
        permissions: [.pairedRead, .pairedWrite, .writeResponse],
        adminOnly: [.write]
    )

    public static let bufferActivityCommand = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.bufferActivityCommand,
        name: "Buffer Activity Command",
        format: .tlv8,
        permissions: [.pairedWrite],
        adminOnly: [.write]
    )

    public static let bufferEventCommand = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.bufferEventCommand,
        name: "Buffer Event Command",
        format: .tlv8,
        permissions: [.pairedRead, .pairedWrite, .writeResponse],
        adminOnly: [.write]
    )

    public static let bufferEventSequenceNumber = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.bufferEventSequenceNumber,
        name: "Buffer Event Sequence Number",
        format: .uint32,
        permissions: [.pairedRead, .notify],
        minValue: 0,
        maxValue: 4_294_967_295,
        minStep: 1
    )

    public static let cameraRecordingPublishingPoint = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.cameraRecordingPublishingPoint,
        name: "Camera Recording Publishing Point",
        format: .tlv8,
        permissions: [.pairedRead, .pairedWrite],
        adminOnly: [.read, .write]
    )

    public static let webRTCSolicitOffer = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.webRTCSolicitOffer,
        name: "WebRTC Solicit Offer",
        format: .tlv8,
        permissions: [.pairedRead, .pairedWrite, .writeResponse]
    )

    public static let webRTCProvideAnswer = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.webRTCProvideAnswer,
        name: "WebRTC Provide Answer",
        format: .tlv8,
        permissions: [.pairedRead, .pairedWrite, .writeResponse]
    )

    public static let webRTCStreamingControl = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.webRTCStreamingControl,
        name: "WebRTC Streaming Control",
        format: .tlv8,
        permissions: [.pairedRead, .pairedWrite, .writeResponse]
    )

    public static let webRTCNumberOfActiveSessions = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.webRTCNumberOfActiveSessions,
        name: "WebRTC Number of Active Sessions",
        format: .uint8,
        permissions: [.pairedRead, .notify],
        minValue: 0,
        maxValue: 255,
        minStep: 1
    )

    public static let webRTCReoffer = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.webRTCReoffer,
        name: "WebRTC Reoffer",
        format: .tlv8,
        permissions: [.pairedRead, .pairedWrite, .writeResponse]
    )

    public static let webRTCUpdateSession = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.webRTCUpdateSession,
        name: "WebRTC Update Session",
        format: .tlv8,
        permissions: [.pairedRead, .pairedWrite, .writeResponse]
    )

    public static let webRTCSupportedVideoStreamTiers = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.webRTCSupportedVideoStreamTiers,
        name: "WebRTC Supported Video Stream Tiers",
        format: .tlv8,
        permissions: [.pairedRead, .notify]
    )

    public static let webRTCSupportedAudioStreamTiers = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.webRTCSupportedAudioStreamTiers,
        name: "WebRTC Supported Audio Stream Tiers",
        format: .tlv8,
        permissions: [.pairedRead, .notify]
    )

    public static let cameraClientCSR = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.cameraClientCSR,
        name: "Camera Client CSR",
        format: .tlv8,
        permissions: [.pairedRead, .pairedWrite, .writeResponse],
        adminOnly: [.write]
    )

    public static let cameraClientCertificate = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.cameraClientCertificate,
        name: "Camera Client Certificate",
        format: .tlv8,
        permissions: [.pairedRead, .pairedWrite, .timedWrite],
        adminOnly: [.read, .write]
    )

    public static let cameraClientCertificateStatus = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.cameraClientCertificateStatus,
        name: "Camera Client Certificate Status",
        format: .tlv8,
        permissions: [.pairedRead, .notify]
    )

    // MARK: Classic characteristics reused by the HKSV v2 services

    public static let version = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.version,
        name: "Version",
        format: .string,
        permissions: [.pairedRead],
        maxLen: 64
    )

    public static let active = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.active,
        name: "Active",
        format: .uint8,
        permissions: [.pairedRead, .pairedWrite, .notify],
        minValue: 0,
        maxValue: 1,
        minStep: 1
    )

    public static let homeKitCameraActive = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.homeKitCameraActive,
        name: "HomeKit Camera Active",
        format: .uint8,
        permissions: [.pairedRead, .pairedWrite, .notify],
        minValue: 0,
        maxValue: 1,
        minStep: 1
    )

    public static let cameraOperatingModeIndicator = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.cameraOperatingModeIndicator,
        name: "Camera Operating Mode Indicator",
        format: .uint8,
        permissions: [.pairedRead, .pairedWrite, .notify, .timedWrite],
        adminOnly: [.write],
        minValue: 0,
        maxValue: 1,
        minStep: 1
    )

    public static let manuallyDisabled = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.manuallyDisabled,
        name: "Manually Disabled",
        format: .uint8,
        permissions: [.pairedRead, .pairedWrite, .notify, .timedWrite],
        adminOnly: [.write],
        minValue: 0,
        maxValue: 1,
        minStep: 1
    )

    public static let nightVision = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.nightVision,
        name: "Night Vision",
        format: .bool,
        permissions: [.pairedRead, .pairedWrite, .notify, .timedWrite]
    )

    public static let thirdPartyCameraActive = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.thirdPartyCameraActive,
        name: "Third Party Camera Active",
        format: .uint8,
        permissions: [.pairedRead, .notify],
        minValue: 0,
        maxValue: 1,
        minStep: 1
    )

    public static let recordingAudioActive = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.recordingAudioActive,
        name: "Recording Audio Active",
        format: .uint8,
        permissions: [.pairedRead, .pairedWrite, .notify, .timedWrite],
        adminOnly: [.write],
        minValue: 0,
        maxValue: 1,
        minStep: 1
    )

    public static let motionDetected = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.motionDetected,
        name: "Motion Detected",
        format: .bool,
        permissions: [.pairedRead, .notify]
    )

    public static let name = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.name,
        name: "Name",
        format: .string,
        permissions: [.pairedRead],
        maxLen: 64
    )

    public static let statusActive = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.statusActive,
        name: "Status Active",
        format: .bool,
        permissions: [.pairedRead, .notify]
    )

    public static let statusFault = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.statusFault,
        name: "Status Fault",
        format: .uint8,
        permissions: [.pairedRead, .notify],
        minValue: 0,
        maxValue: 1,
        minStep: 1
    )

    public static let statusTampered = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.statusTampered,
        name: "Status Tampered",
        format: .uint8,
        permissions: [.pairedRead, .notify],
        minValue: 0,
        maxValue: 1,
        minStep: 1
    )

    public static let statusLowBattery = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.statusLowBattery,
        name: "Status Low Battery",
        format: .uint8,
        permissions: [.pairedRead, .notify],
        minValue: 0,
        maxValue: 1,
        minStep: 1
    )

    public static let supportedRTPConfiguration = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.supportedRTPConfiguration,
        name: "Supported RTP Configuration",
        format: .tlv8,
        permissions: [.pairedRead]
    )

    public static let setupEndpoints = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.setupEndpoints,
        name: "Setup Endpoints",
        format: .tlv8,
        permissions: [.pairedRead, .pairedWrite]
    )

    public static let supportedDataStreamTransportConfiguration = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.supportedDataStreamTransportConfiguration,
        name: "Supported Data Stream Transport Configuration",
        format: .tlv8,
        permissions: [.pairedRead]
    )

    public static let setupDataStreamTransport = HKSV2CharacteristicDefinition(
        type: HAPCharacteristicType.setupDataStreamTransport,
        name: "Setup Data Stream Transport",
        format: .tlv8,
        permissions: [.pairedRead, .pairedWrite, .writeResponse]
    )

    /// All characteristic definitions keyed by canonical short type.
    public static let characteristics: [String: HKSV2CharacteristicDefinition] = {
        let all: [HKSV2CharacteristicDefinition] = [
            sensorUUID, motionEnabled, contributingSensors, supportedVideoStreamTiers,
            supportedAudioStreamTiers, streamingEnabled, rtpStreamingControl, cameraCapabilitiesData,
            cameraZones, cameraKey, cameraKeyID, bufferUploadCommand, bufferActivityCommand,
            bufferEventCommand, bufferEventSequenceNumber, cameraRecordingPublishingPoint,
            webRTCSolicitOffer, webRTCProvideAnswer, webRTCStreamingControl,
            webRTCNumberOfActiveSessions, webRTCReoffer, webRTCUpdateSession,
            webRTCSupportedVideoStreamTiers, webRTCSupportedAudioStreamTiers, cameraClientCSR,
            cameraClientCertificate, cameraClientCertificateStatus, version, active,
            homeKitCameraActive, cameraOperatingModeIndicator, manuallyDisabled, nightVision,
            thirdPartyCameraActive, recordingAudioActive, motionDetected, name, statusActive,
            statusFault, statusTampered, statusLowBattery, supportedRTPConfiguration,
            setupEndpoints, supportedDataStreamTransportConfiguration, setupDataStreamTransport,
        ]
        return Dictionary(uniqueKeysWithValues: all.map { ($0.type, $0) })
    }()

    /// All service definitions keyed by canonical short type.
    public static let servicesByType: [String: HKSV2ServiceDefinition] = {
        Dictionary(uniqueKeysWithValues: services.map { ($0.type, $0) })
    }()

    public static func characteristic(_ type: String) -> HKSV2CharacteristicDefinition? {
        characteristics[HAPUUID.canonical(type)]
    }

    public static func service(_ type: String) -> HKSV2ServiceDefinition? {
        servicesByType[HAPUUID.canonical(type)]
    }
}
