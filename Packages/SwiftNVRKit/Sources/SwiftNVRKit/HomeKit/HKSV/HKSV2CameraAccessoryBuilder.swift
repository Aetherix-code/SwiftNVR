import Foundation

// MARK: - Configuration

/// Configuration for the HKSV v2 camera services built by ``HKSV2CameraAccessoryBuilder``.
///
/// Defaults describe a 1080p camera with the three HEVC/Opus tiers from section 2 of the guide
/// (High 1920x1080@30 1700/1800 kbps, Medium 1280x720@30 768/800 kbps, Low 640x360@15 180/190
/// kbps) and one 48 kHz Opus tier.
public struct HKSV2CameraConfiguration: Sendable, Equatable {
    // Sensor identity and Camera Capabilities
    public var sensorUUID: UUID
    public var sensorDimensions: HKSVSensorDimensions
    public var sensorType: HKSVSensorType
    public var sensorIntent: HKSVSensorIntent
    /// Video stream capabilities advertised in `Camera Capabilities` (0x8011).
    public var videoCapabilities: [HKSVVideoStreamCapability]

    // Multi-tier RTP / WebRTC tiers
    public var videoCodec: HKSVVideoCodec
    public var videoPayloadType: UInt8
    public var videoTiers: [HKSVVideoStreamTier]
    public var audioPayloadType: UInt8
    public var audioTiers: [HKSVAudioStreamTier]

    // Operating mode initial values
    public var homeKitCameraActive: Bool
    public var streamingEnabled: Bool
    public var cameraOperatingModeIndicator: Bool
    public var manuallyDisabled: Bool
    public var nightVision: Bool
    public var thirdPartyCameraActive: Bool
    public var includeManuallyDisabled: Bool
    public var includeOptionalGlobalOperatingModeCharacteristics: Bool
    public var includeManuallyDisabledOnCapabilities: Bool

    // Recording
    public var recordingManagementActive: Bool
    public var recordingAudioActive: Bool

    // Services and optional features
    public var includeCameraMotionZones: Bool
    public var cameraZonesActive: Bool
    public var cameraZones: HKSVCameraZones
    public var includeDataStreamTransportManagement: Bool
    public var includeLegacyRTPStreamManagement: Bool
    public var exposeMotionSensor: Bool
    public var includeOptionalMotionCharacteristics: Bool
    public var motionSensorName: String?

    public init(
        sensorUUID: UUID,
        sensorDimensions: HKSVSensorDimensions = .hd1080p,
        sensorType: HKSVSensorType = .primary,
        sensorIntent: HKSVSensorIntent = .main,
        videoCodec: HKSVVideoCodec = .h265,
        videoPayloadType: UInt8 = 99,
        videoTiers: [HKSVVideoStreamTier] = HKSV2CameraConfiguration.fullHDVideoTiers,
        videoCapabilities: [HKSVVideoStreamCapability]? = nil,
        audioPayloadType: UInt8 = 110,
        audioTiers: [HKSVAudioStreamTier] = HKSV2CameraConfiguration.defaultAudioTiers,
        homeKitCameraActive: Bool = true,
        streamingEnabled: Bool = true,
        cameraOperatingModeIndicator: Bool = true,
        manuallyDisabled: Bool = false,
        nightVision: Bool = false,
        thirdPartyCameraActive: Bool = false,
        includeManuallyDisabled: Bool = true,
        includeOptionalGlobalOperatingModeCharacteristics: Bool = false,
        includeManuallyDisabledOnCapabilities: Bool = false,
        recordingManagementActive: Bool = false,
        recordingAudioActive: Bool = true,
        includeCameraMotionZones: Bool = true,
        cameraZonesActive: Bool = true,
        cameraZones: HKSVCameraZones = HKSVCameraZones(),
        includeDataStreamTransportManagement: Bool = true,
        includeLegacyRTPStreamManagement: Bool = false,
        exposeMotionSensor: Bool = true,
        includeOptionalMotionCharacteristics: Bool = true,
        motionSensorName: String? = nil
    ) {
        self.sensorUUID = sensorUUID
        self.sensorDimensions = sensorDimensions
        self.sensorType = sensorType
        self.sensorIntent = sensorIntent
        self.videoCapabilities = videoCapabilities
            ?? (videoTiers == Self.fullHDVideoTiers ? Self.fullHDVideoCapabilities : Self.capabilities(for: videoTiers))
        self.videoCodec = videoCodec
        self.videoPayloadType = videoPayloadType
        self.videoTiers = videoTiers
        self.audioPayloadType = audioPayloadType
        self.audioTiers = audioTiers
        self.homeKitCameraActive = homeKitCameraActive
        self.streamingEnabled = streamingEnabled
        self.cameraOperatingModeIndicator = cameraOperatingModeIndicator
        self.manuallyDisabled = manuallyDisabled
        self.nightVision = nightVision
        self.thirdPartyCameraActive = thirdPartyCameraActive
        self.includeManuallyDisabled = includeManuallyDisabled
        self.includeOptionalGlobalOperatingModeCharacteristics = includeOptionalGlobalOperatingModeCharacteristics
        self.includeManuallyDisabledOnCapabilities = includeManuallyDisabledOnCapabilities
        self.recordingManagementActive = recordingManagementActive
        self.recordingAudioActive = recordingAudioActive
        self.includeCameraMotionZones = includeCameraMotionZones
        self.cameraZonesActive = cameraZonesActive
        self.cameraZones = cameraZones
        self.includeDataStreamTransportManagement = includeDataStreamTransportManagement
        self.includeLegacyRTPStreamManagement = includeLegacyRTPStreamManagement
        self.exposeMotionSensor = exposeMotionSensor
        self.includeOptionalMotionCharacteristics = includeOptionalMotionCharacteristics
        self.motionSensorName = motionSensorName
    }

    // MARK: Defaults from the guide

    /// High / Medium / Low video tiers for a 1080p 16:9 sensor (guide section 2).
    public static let fullHDVideoTiers: [HKSVVideoStreamTier] = [
        HKSVVideoStreamTier(identifier: 1, quality: .high, targetAverageBitrateKbps: 1700, width: 1920, height: 1080, frameRate: 30),
        HKSVVideoStreamTier(identifier: 2, quality: .medium, targetAverageBitrateKbps: 768, width: 1280, height: 720, frameRate: 30),
        HKSVVideoStreamTier(identifier: 3, quality: .low, targetAverageBitrateKbps: 180, width: 640, height: 360, frameRate: 15),
    ]

    /// `Camera Capabilities` entries matching ``fullHDVideoTiers`` with the guide's peak bitrates
    /// (1800 / 800 / 190 kbps).
    public static let fullHDVideoCapabilities: [HKSVVideoStreamCapability] = [
        HKSVVideoStreamCapability(
            identifier: UUID(uuidString: "3E1A0001-0000-4000-8000-000000000001")!,
            videoQuality: .high, width: 1920, height: 1080, framesPerSecond: 30,
            averageBitRateKbps: 1700, peakBitRateKbps: 1800
        ),
        HKSVVideoStreamCapability(
            identifier: UUID(uuidString: "3E1A0001-0000-4000-8000-000000000002")!,
            videoQuality: .medium, width: 1280, height: 720, framesPerSecond: 30,
            averageBitRateKbps: 768, peakBitRateKbps: 800
        ),
        HKSVVideoStreamCapability(
            identifier: UUID(uuidString: "3E1A0001-0000-4000-8000-000000000003")!,
            videoQuality: .low, width: 640, height: 360, framesPerSecond: 15,
            averageBitRateKbps: 180, peakBitRateKbps: 190
        ),
    ]

    /// One Opus tier: 48 kHz reported transmission rate, 16-bit, 20 ms packets, mono, 24 kbps.
    public static let defaultAudioTiers: [HKSVAudioStreamTier] = [
        HKSVAudioStreamTier(identifier: 1, targetAverageBitrateBps: 24_000),
    ]

    /// Derives `Camera Capabilities` entries for arbitrary tiers. The peak bitrate is estimated as
    /// average + 10%, matching the guide's recommendation that the gap be 10% or less.
    public static func capabilities(for tiers: [HKSVVideoStreamTier]) -> [HKSVVideoStreamCapability] {
        tiers.map { tier in
            HKSVVideoStreamCapability(
                identifier: UUID(uuidString: String(format: "3E1A0000-0000-4000-8000-%012X", tier.identifier))
                    ?? UUID(),
                videoQuality: tier.quality,
                width: tier.width,
                height: tier.height,
                framesPerSecond: tier.frameRate,
                averageBitRateKbps: tier.targetAverageBitrateKbps,
                peakBitRateKbps: tier.targetAverageBitrateKbps + max(1, tier.targetAverageBitrateKbps / 10)
            )
        }
    }

    /// `Status Active` of the multi-tier RTP service: false while streaming is disabled, HomeKit
    /// Camera Active is false, or the camera is manually disabled (guide section 3.6).
    public var multiTierStatusActive: Bool {
        streamingEnabled && homeKitCameraActive && !(includeManuallyDisabled && manuallyDisabled)
    }
}

/// A camera spec for ``HKSV2CameraAccessoryBuilder/bridgeDatabase(identity:cameras:firmwareRevision:)``.
public struct HKSV2CameraAccessorySpec: Sendable, Equatable {
    public var base: HAPCameraAccessorySpec
    public var configuration: HKSV2CameraConfiguration

    public init(base: HAPCameraAccessorySpec, configuration: HKSV2CameraConfiguration) {
        self.base = base
        self.configuration = configuration
    }
}

// MARK: - Builder

/// Builds the HKSV v2 (HAP 17.99) camera services described by Apple's 2026-06-03 *HomeKit
/// Secure Video Open Source Compatibility Guide*, without modifying the classic camera profile.
///
/// What this builder produces: the service/characteristic graph, formats, permissions, static
/// values and TLV8 capability payloads. What the app layer still provides: callbacks for the
/// write-response and timed-write characteristics (CSR, certificate, camera key, publishing point,
/// buffer commands, WebRTC control, RTP control), the multi-tier RTP/SRTP and WebRTC media
/// transports, HDS data streams, and the CMAF uploader.
///
/// Known representation limits of the existing HAP core (left untouched on purpose):
/// - `HAPService` has no linked-services field, so the required multi-tier ↔ WebRTC links per
///   sensor (needed for WebRTC views from away) cannot be expressed in `/accessories` yet.
/// - `HAPCharacteristic` has no admin-only access field; see ``HKSV2Catalog`` for the restrictions
///   the app should enforce on writes.
public enum HKSV2CameraAccessoryBuilder {
    /// Service types removed or replaced when HKSV v2 services are appended to an accessory.
    public static let replacedServiceTypes: Set<String> = Set([
        HAPServiceType.cameraOperatingMode,
        HAPServiceType.cameraRecordingManagement,
        HAPServiceType.dataStreamTransportManagement,
        HAPServiceType.hksvCameraCapabilities,
        HAPServiceType.hksvCameraGlobalOperatingMode,
        HAPServiceType.hksvCameraMotionZones,
        HAPServiceType.hksvCameraBufferManagement,
        HAPServiceType.hksvCameraMultiTierRTPStreamManagement,
        HAPServiceType.hksvCameraWebRTCStreamManagement,
        HAPServiceType.hksvCameraKeyManagement,
        HAPServiceType.hksvCameraClientCertificateManagement,
    ].map(HAPUUID.canonical))

    // MARK: Public entry points

    /// Appends the HKSV v2 services to an existing camera accessory.
    ///
    /// Existing services with a type in ``replacedServiceTypes`` (classic Camera Operating Mode,
    /// classic recording management, Data Stream Transport Management and any earlier HKSV v2
    /// services) are replaced. The Motion Sensor is replaced when `configuration.exposeMotionSensor`
    /// is true. All other services (Accessory Information, legacy RTP streaming, Microphone,
    /// Speaker, ...) are preserved. New IIDs continue after the highest existing IID and are never
    /// reused.
    public static func appendHKSV2Services(
        to accessory: HAPAccessory,
        configuration: HKSV2CameraConfiguration
    ) -> HAPAccessory {
        let firstIID = (highestIID(in: accessory) ?? 0) + 1
        let nodeBuilder = HKSV2NodeBuilder(firstIID: firstIID)
        let newServices = hksv2Services(nodeBuilder: nodeBuilder, configuration: configuration)

        let preserved = accessory.services.filter { service in
            let type = HAPUUID.canonical(service.type)
            if replacedServiceTypes.contains(type) { return false }
            if type == HAPServiceType.motionSensor, configuration.exposeMotionSensor { return false }
            return true
        }
        let motion = configuration.exposeMotionSensor
            ? [motionSensorService(nodeBuilder: nodeBuilder, configuration: configuration)]
            : []
        return HAPAccessory(aid: accessory.aid, services: preserved + newServices + motion)
    }

    /// Builds a complete HKSV v2 camera accessory (Accessory Information, HKSV v2 services,
    /// optional legacy RTP stream service and Motion Sensor). No classic Camera Operating Mode or
    /// classic recording configuration characteristics are included.
    public static func cameraAccessory(
        aid: Int,
        spec: HAPCameraAccessorySpec,
        configuration: HKSV2CameraConfiguration
    ) -> HAPAccessory {
        let nodeBuilder = HKSV2NodeBuilder(firstIID: 1)
        let information = accessoryInformationService(nodeBuilder: nodeBuilder, spec: spec)
        // HKSV v2 stream services are allocated before the optional legacy RTP service so the
        // multi-tier/WebRTC services carry lower IIDs than the legacy stream service.
        let hksv2 = hksv2Services(nodeBuilder: nodeBuilder, configuration: configuration)
        let legacy: [HAPService]
        if configuration.includeLegacyRTPStreamManagement {
            legacy = [legacyRTPStreamService(nodeBuilder: nodeBuilder, streaming: spec.streaming)]
        } else {
            legacy = []
        }
        let motion = configuration.exposeMotionSensor
            ? [motionSensorService(nodeBuilder: nodeBuilder, configuration: configuration)]
            : []
        return HAPAccessory(aid: aid, services: [information] + hksv2 + legacy + motion)
    }

    /// Builds the bridge accessory (aid 1) plus one HKSV v2 camera accessory per spec (aid 2...).
    public static func bridgeDatabase(
        identity: HAPBridgeIdentity,
        cameras: [HKSV2CameraAccessorySpec],
        firmwareRevision: String = "1.0.0"
    ) -> HAPAccessoryDatabase {
        var accessories: [HAPAccessory] = [
            HAPCameraAccessoryBuilder.bridgeAccessory(identity: identity, firmwareRevision: firmwareRevision),
        ]
        var nextAID = 2
        for camera in cameras {
            accessories.append(cameraAccessory(aid: nextAID, spec: camera.base, configuration: camera.configuration))
            nextAID += 1
        }
        return HAPAccessoryDatabase(accessories: accessories)
    }

    // MARK: Service construction

    private static func hksv2Services(
        nodeBuilder: HKSV2NodeBuilder,
        configuration: HKSV2CameraConfiguration
    ) -> [HAPService] {
        var services: [HAPService] = [
            cameraCapabilitiesService(nodeBuilder: nodeBuilder, configuration: configuration),
            globalOperatingModeService(nodeBuilder: nodeBuilder, configuration: configuration),
        ]
        if configuration.includeCameraMotionZones {
            services.append(cameraMotionZonesService(nodeBuilder: nodeBuilder, configuration: configuration))
        }
        services.append(bufferManagementService(nodeBuilder: nodeBuilder))
        services.append(multiTierRTPStreamService(nodeBuilder: nodeBuilder, configuration: configuration))
        services.append(webRTCStreamService(nodeBuilder: nodeBuilder, configuration: configuration))
        services.append(recordingManagementService(nodeBuilder: nodeBuilder, configuration: configuration))
        services.append(keyManagementService(nodeBuilder: nodeBuilder))
        services.append(clientCertificateManagementService(nodeBuilder: nodeBuilder))
        if configuration.includeDataStreamTransportManagement {
            services.append(dataStreamTransportManagementService(nodeBuilder: nodeBuilder))
        }
        return services
    }

    private static func accessoryInformationService(
        nodeBuilder: HKSV2NodeBuilder,
        spec: HAPCameraAccessorySpec
    ) -> HAPService {
        nodeBuilder.service(HAPServiceType.accessoryInformation) {
            [
                nodeBuilder.rawCharacteristic(HAPCharacteristicType.identify, [.pairedWrite], .bool, value: nil),
                nodeBuilder.rawCharacteristic(HAPCharacteristicType.name, [.pairedRead], .string, value: .string(spec.name)),
                nodeBuilder.rawCharacteristic(HAPCharacteristicType.manufacturer, [.pairedRead], .string, value: .string(spec.manufacturer)),
                nodeBuilder.rawCharacteristic(HAPCharacteristicType.model, [.pairedRead], .string, value: .string(spec.model)),
                nodeBuilder.rawCharacteristic(HAPCharacteristicType.serialNumber, [.pairedRead], .string, value: .string(spec.serialNumber ?? spec.id)),
                nodeBuilder.rawCharacteristic(HAPCharacteristicType.firmwareRevision, [.pairedRead], .string, value: .string(spec.firmwareRevision)),
            ]
        }
    }

    private static func cameraCapabilitiesService(
        nodeBuilder: HKSV2NodeBuilder,
        configuration: HKSV2CameraConfiguration
    ) -> HAPService {
        let capabilities = HKSVCameraCapabilities(sensors: [
            HKSVSensorConfiguration(
                dimensions: configuration.sensorDimensions,
                sensorUUID: configuration.sensorUUID,
                sensorType: configuration.sensorType,
                sensorIntent: configuration.sensorIntent,
                videoStreamCapabilities: configuration.videoCapabilities
            ),
        ])
        return nodeBuilder.service(HAPServiceType.hksvCameraCapabilities) {
            var characteristics = [
                nodeBuilder.characteristic(HKSV2Catalog.version, value: .string(HKSV2Constants.version)),
                nodeBuilder.characteristic(HKSV2Catalog.cameraCapabilitiesData, value: tlvValue(capabilities.encoded)),
            ]
            if configuration.includeManuallyDisabledOnCapabilities {
                characteristics.append(nodeBuilder.characteristic(
                    HKSV2Catalog.manuallyDisabled,
                    value: .int(configuration.manuallyDisabled ? 1 : 0)
                ))
            }
            return characteristics
        }
    }

    private static func globalOperatingModeService(
        nodeBuilder: HKSV2NodeBuilder,
        configuration: HKSV2CameraConfiguration
    ) -> HAPService {
        nodeBuilder.service(HAPServiceType.hksvCameraGlobalOperatingMode) {
            var characteristics = [
                nodeBuilder.characteristic(
                    HKSV2Catalog.homeKitCameraActive,
                    value: .int(configuration.homeKitCameraActive ? 1 : 0)
                ),
                nodeBuilder.characteristic(
                    HKSV2Catalog.streamingEnabled,
                    value: .bool(configuration.streamingEnabled)
                ),
                nodeBuilder.characteristic(
                    HKSV2Catalog.cameraOperatingModeIndicator,
                    value: .int(configuration.cameraOperatingModeIndicator ? 1 : 0)
                ),
            ]
            if configuration.includeManuallyDisabled {
                characteristics.append(nodeBuilder.characteristic(
                    HKSV2Catalog.manuallyDisabled,
                    value: .int(configuration.manuallyDisabled ? 1 : 0)
                ))
            }
            if configuration.includeOptionalGlobalOperatingModeCharacteristics {
                characteristics.append(nodeBuilder.characteristic(
                    HKSV2Catalog.nightVision,
                    value: .bool(configuration.nightVision)
                ))
                characteristics.append(nodeBuilder.characteristic(
                    HKSV2Catalog.thirdPartyCameraActive,
                    value: .int(configuration.thirdPartyCameraActive ? 1 : 0)
                ))
            }
            return characteristics
        }
    }

    private static func cameraMotionZonesService(
        nodeBuilder: HKSV2NodeBuilder,
        configuration: HKSV2CameraConfiguration
    ) -> HAPService {
        nodeBuilder.service(HAPServiceType.hksvCameraMotionZones) {
            [
                nodeBuilder.characteristic(HKSV2Catalog.version, value: .string(HKSV2Constants.version)),
                nodeBuilder.characteristic(
                    HKSV2Catalog.active,
                    value: .int(configuration.cameraZonesActive ? 1 : 0)
                ),
                nodeBuilder.characteristic(
                    HKSV2Catalog.cameraZones,
                    value: tlvValue(configuration.cameraZones.encoded)
                ),
            ]
        }
    }

    private static func bufferManagementService(nodeBuilder: HKSV2NodeBuilder) -> HAPService {
        nodeBuilder.service(HAPServiceType.hksvCameraBufferManagement) {
            [
                nodeBuilder.characteristic(HKSV2Catalog.bufferUploadCommand),
                nodeBuilder.characteristic(HKSV2Catalog.bufferActivityCommand),
                nodeBuilder.characteristic(HKSV2Catalog.bufferEventCommand),
                nodeBuilder.characteristic(HKSV2Catalog.bufferEventSequenceNumber, value: .int(0)),
                nodeBuilder.characteristic(HKSV2Catalog.cameraRecordingPublishingPoint),
            ]
        }
    }

    private static func multiTierRTPStreamService(
        nodeBuilder: HKSV2NodeBuilder,
        configuration: HKSV2CameraConfiguration
    ) -> HAPService {
        let videoTiers = HKSVSupportedVideoStreamTiers(
            codec: configuration.videoCodec,
            payloadType: configuration.videoPayloadType,
            tiers: configuration.videoTiers
        )
        let audioTiers = HKSVSupportedAudioStreamTiers(
            codec: .opus,
            payloadType: configuration.audioPayloadType,
            tiers: configuration.audioTiers
        )
        let rtpConfiguration = HAPCameraAccessoryBuilder.supportedRTPConfiguration(cryptoSuites: [0])
        return nodeBuilder.service(HAPServiceType.hksvCameraMultiTierRTPStreamManagement) {
            [
                nodeBuilder.characteristic(
                    HKSV2Catalog.streamingEnabled,
                    value: .bool(configuration.streamingEnabled)
                ),
                nodeBuilder.characteristic(
                    HKSV2Catalog.statusActive,
                    value: .bool(configuration.multiTierStatusActive)
                ),
                nodeBuilder.characteristic(
                    HKSV2Catalog.supportedVideoStreamTiers,
                    value: tlvValue(videoTiers.encoded)
                ),
                nodeBuilder.characteristic(
                    HKSV2Catalog.supportedAudioStreamTiers,
                    value: tlvValue(audioTiers.encoded)
                ),
                nodeBuilder.characteristic(
                    HKSV2Catalog.supportedRTPConfiguration,
                    value: tlvValue(rtpConfiguration)
                ),
                nodeBuilder.characteristic(HKSV2Catalog.setupEndpoints),
                nodeBuilder.characteristic(HKSV2Catalog.rtpStreamingControl),
                nodeBuilder.characteristic(
                    HKSV2Catalog.sensorUUID,
                    value: sensorUUIDValue(configuration.sensorUUID)
                ),
            ]
        }
    }

    private static func webRTCStreamService(
        nodeBuilder: HKSV2NodeBuilder,
        configuration: HKSV2CameraConfiguration
    ) -> HAPService {
        let videoTiers = HKSVSupportedVideoStreamTiers(
            codec: configuration.videoCodec,
            payloadType: configuration.videoPayloadType,
            tiers: configuration.videoTiers
        )
        let audioTiers = HKSVSupportedAudioStreamTiers(
            codec: .opus,
            payloadType: configuration.audioPayloadType,
            tiers: configuration.audioTiers
        )
        return nodeBuilder.service(HAPServiceType.hksvCameraWebRTCStreamManagement) {
            [
                nodeBuilder.characteristic(HKSV2Catalog.webRTCSolicitOffer),
                nodeBuilder.characteristic(HKSV2Catalog.webRTCProvideAnswer),
                nodeBuilder.characteristic(HKSV2Catalog.webRTCStreamingControl),
                nodeBuilder.characteristic(HKSV2Catalog.webRTCNumberOfActiveSessions, value: .int(0)),
                nodeBuilder.characteristic(HKSV2Catalog.webRTCReoffer),
                nodeBuilder.characteristic(HKSV2Catalog.webRTCUpdateSession),
                nodeBuilder.characteristic(
                    HKSV2Catalog.webRTCSupportedVideoStreamTiers,
                    value: tlvValue(videoTiers.encoded)
                ),
                nodeBuilder.characteristic(
                    HKSV2Catalog.webRTCSupportedAudioStreamTiers,
                    value: tlvValue(audioTiers.encoded)
                ),
                nodeBuilder.characteristic(
                    HKSV2Catalog.streamingEnabled,
                    value: .bool(configuration.streamingEnabled)
                ),
                nodeBuilder.characteristic(
                    HKSV2Catalog.sensorUUID,
                    value: sensorUUIDValue(configuration.sensorUUID)
                ),
            ]
        }
    }

    private static func recordingManagementService(
        nodeBuilder: HKSV2NodeBuilder,
        configuration: HKSV2CameraConfiguration
    ) -> HAPService {
        nodeBuilder.service(HAPServiceType.cameraRecordingManagement) {
            [
                nodeBuilder.characteristic(
                    HKSV2Catalog.active,
                    value: .int(configuration.recordingManagementActive ? 1 : 0)
                ),
                nodeBuilder.characteristic(
                    HKSV2Catalog.recordingAudioActive,
                    value: .int(configuration.recordingAudioActive ? 1 : 0)
                ),
            ]
        }
    }

    private static func keyManagementService(nodeBuilder: HKSV2NodeBuilder) -> HAPService {
        nodeBuilder.service(HAPServiceType.hksvCameraKeyManagement) {
            [
                nodeBuilder.characteristic(HKSV2Catalog.cameraKey),
                nodeBuilder.characteristic(HKSV2Catalog.cameraKeyID),
            ]
        }
    }

    private static func clientCertificateManagementService(nodeBuilder: HKSV2NodeBuilder) -> HAPService {
        let status = HKSVCameraClientCertificateStatus(needsUpdate: false)
        return nodeBuilder.service(HAPServiceType.hksvCameraClientCertificateManagement) {
            [
                nodeBuilder.characteristic(HKSV2Catalog.cameraClientCSR),
                nodeBuilder.characteristic(HKSV2Catalog.cameraClientCertificate),
                nodeBuilder.characteristic(
                    HKSV2Catalog.cameraClientCertificateStatus,
                    value: tlvValue(status.encoded)
                ),
            ]
        }
    }

    private static func dataStreamTransportManagementService(nodeBuilder: HKSV2NodeBuilder) -> HAPService {
        let configuration = HAPCameraAccessoryBuilder.supportedDataStreamTransportConfiguration()
        return nodeBuilder.service(HAPServiceType.dataStreamTransportManagement) {
            [
                nodeBuilder.characteristic(
                    HKSV2Catalog.supportedDataStreamTransportConfiguration,
                    value: tlvValue(configuration)
                ),
                nodeBuilder.characteristic(HKSV2Catalog.setupDataStreamTransport),
                nodeBuilder.characteristic(
                    HKSV2Catalog.version,
                    value: .string(HKSV2Constants.dataStreamManagementVersion)
                ),
            ]
        }
    }

    private static func motionSensorService(
        nodeBuilder: HKSV2NodeBuilder,
        configuration: HKSV2CameraConfiguration
    ) -> HAPService {
        let emptyContributingSensors = HKSVContributingSensors().encoded
        return nodeBuilder.service(HAPServiceType.motionSensor) {
            var characteristics = [
                nodeBuilder.characteristic(HKSV2Catalog.motionDetected, value: .bool(false)),
            ]
            if let name = configuration.motionSensorName {
                characteristics.append(nodeBuilder.characteristic(HKSV2Catalog.name, value: .string(name)))
            }
            if configuration.includeOptionalMotionCharacteristics {
                characteristics.append(nodeBuilder.characteristic(HKSV2Catalog.statusActive, value: .bool(true)))
                characteristics.append(nodeBuilder.characteristic(HKSV2Catalog.statusFault, value: .int(0)))
                characteristics.append(nodeBuilder.characteristic(HKSV2Catalog.statusTampered, value: .int(0)))
                characteristics.append(nodeBuilder.characteristic(HKSV2Catalog.statusLowBattery, value: .int(0)))
                characteristics.append(nodeBuilder.characteristic(
                    HKSV2Catalog.contributingSensors,
                    value: tlvValue(emptyContributingSensors)
                ))
                characteristics.append(nodeBuilder.characteristic(HKSV2Catalog.motionEnabled, value: .bool(true)))
            }
            return characteristics
        }
    }

    /// Legacy `CameraRTPStreamManagement` service, identical in shape to the classic camera profile,
    /// for cameras that publish the new services alongside the legacy stream. Only reached through
    /// ``HKSV2CameraConfiguration/includeLegacyRTPStreamManagement``.
    private static func legacyRTPStreamService(
        nodeBuilder: HKSV2NodeBuilder,
        streaming: HAPLegacyStreamingProfile
    ) -> HAPService {
        let streamingStatus = TLV8([TLV8.Item(type: 0x01, value: Data([0x00]))]).encoded
        return nodeBuilder.service(HAPServiceType.cameraRTPStreamManagement) {
            [
                nodeBuilder.rawCharacteristic(HAPCharacteristicType.active, [.pairedRead, .pairedWrite, .notify], .uint8, value: .int(1)),
                nodeBuilder.rawCharacteristic(HAPCharacteristicType.streamingStatus, [.pairedRead, .notify], .tlv8, value: .string(streamingStatus.base64EncodedString())),
                nodeBuilder.rawCharacteristic(
                    HAPCharacteristicType.supportedVideoStreamConfiguration, [.pairedRead], .tlv8,
                    value: .string(HAPCameraAccessoryBuilder.supportedVideoStreamConfiguration(streaming).base64EncodedString())
                ),
                nodeBuilder.rawCharacteristic(
                    HAPCharacteristicType.supportedAudioStreamConfiguration, [.pairedRead], .tlv8,
                    value: .string(HAPCameraAccessoryBuilder.supportedAudioStreamConfiguration(streaming).base64EncodedString())
                ),
                nodeBuilder.rawCharacteristic(
                    HAPCharacteristicType.supportedRTPConfiguration, [.pairedRead], .tlv8,
                    value: .string(HAPCameraAccessoryBuilder.supportedRTPConfiguration(cryptoSuites: streaming.srtpCryptoSuites).base64EncodedString())
                ),
                nodeBuilder.rawCharacteristic(HAPCharacteristicType.selectedRTPStreamConfiguration, [.pairedRead, .pairedWrite], .tlv8, value: nil),
                nodeBuilder.rawCharacteristic(HAPCharacteristicType.setupEndpoints, [.pairedRead, .pairedWrite], .tlv8, value: nil),
            ]
        }
    }

    // MARK: Helpers

    private static func tlvValue(_ data: Data) -> HAPJSONValue {
        .string(data.base64EncodedString())
    }

    private static func sensorUUIDValue(_ uuid: UUID) -> HAPJSONValue {
        .string(HKSVUUID.data(from: uuid).base64EncodedString())
    }

    private static func highestIID(in accessory: HAPAccessory) -> Int? {
        var highest: Int?
        for service in accessory.services {
            highest = max(highest ?? 0, service.iid)
            for characteristic in service.characteristics {
                highest = max(highest ?? 0, characteristic.iid)
            }
        }
        return highest
    }
}

/// Allocates sequential IIDs (services and characteristics share one ID space per accessory).
private final class HKSV2NodeBuilder {
    private var nextIID: Int

    init(firstIID: Int) {
        self.nextIID = firstIID
    }

    private func allocate() -> Int {
        defer { nextIID += 1 }
        return nextIID
    }

    func characteristic(_ definition: HKSV2CharacteristicDefinition, value: HAPJSONValue? = nil) -> HAPCharacteristic {
        HAPCharacteristic(
            iid: allocate(),
            type: definition.type,
            perms: definition.permissions,
            format: definition.format,
            value: value,
            unit: nil,
            minValue: definition.minValue,
            maxValue: definition.maxValue,
            minStep: definition.minStep,
            maxLen: definition.maxLen,
            maxDataLen: nil
        )
    }

    func rawCharacteristic(
        _ type: String,
        _ perms: HAPCharacteristicPermissions,
        _ format: HAPCharacteristicFormat,
        value: HAPJSONValue?
    ) -> HAPCharacteristic {
        HAPCharacteristic(iid: allocate(), type: type, perms: perms, format: format, value: value)
    }

    func service(_ type: String, _ characteristics: () -> [HAPCharacteristic]) -> HAPService {
        let serviceIID = allocate()
        return HAPService(iid: serviceIID, type: type, characteristics: characteristics())
    }
}
