import Foundation

/// Persisted classic HomeKit Secure Video state for one camera: the hub-selected recording
/// configuration plus the recording, camera-active and snapshot switches.
public struct HKSVCameraRecordingState: Codable, Sendable, Equatable {
    public var selectedConfigurationData: Data?
    public var recordingActive: Bool
    public var recordingAudioActive: Bool
    public var homeKitCameraActive: Bool
    public var eventSnapshotsActive: Bool
    public var periodicSnapshotsActive: Bool

    public init(
        selectedConfigurationData: Data? = nil,
        recordingActive: Bool = false,
        recordingAudioActive: Bool = true,
        homeKitCameraActive: Bool = true,
        eventSnapshotsActive: Bool = true,
        periodicSnapshotsActive: Bool = true
    ) {
        self.selectedConfigurationData = selectedConfigurationData
        self.recordingActive = recordingActive
        self.recordingAudioActive = recordingAudioActive
        self.homeKitCameraActive = homeKitCameraActive
        self.eventSnapshotsActive = eventSnapshotsActive
        self.periodicSnapshotsActive = periodicSnapshotsActive
    }

    /// Decoded selected recording configuration, or nil when the hub has not selected one (or
    /// the stored bytes are invalid).
    public var selectedConfiguration: HKSVSelectedRecordingConfiguration? {
        guard let selectedConfigurationData else { return nil }
        return try? HKSVSelectedRecordingConfiguration(tlv: selectedConfigurationData)
    }
}
