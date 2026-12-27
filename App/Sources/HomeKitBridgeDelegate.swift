import Foundation
import SwiftNVRKit

/// Connects SwiftNVR's accessory database and characteristic state to the HAP server.
///
/// Pairing/transport and the camera accessory definitions live in SwiftNVRKit's HomeKit core.
/// This delegate answers characteristic reads/writes and holds the current database snapshot.
/// Live RTP/WebRTC media and HKSV recording transports are not wired yet, so their setup writes
/// fail fast instead of pretending a stream started.
@MainActor
final class HomeKitBridgeDelegate: HAPAccessoryDelegate {
    var database: HAPAccessoryDatabase
    private var overrides: [String: HAPCharacteristicValue] = [:]

    init(database: HAPAccessoryDatabase) {
        self.database = database
    }

    func accessoryDatabase() async -> HAPAccessoryDatabase {
        database
    }

    func readCharacteristic(_ request: HAPCharacteristicReadRequest) async -> HAPCharacteristicReadResult {
        let key = Self.key(aid: request.aid, iid: request.iid)
        if let override = overrides[key] {
            return .success(override)
        }
        guard let value = Self.convert(request.characteristic.value, format: request.characteristic.format) else {
            return .failure(.unableToCommunicate)
        }
        return .success(value)
    }

    func writeCharacteristic(_ request: HAPCharacteristicWriteRequest) async -> HAPCharacteristicWriteResult {
        switch request.characteristic.type {
        case HAPCharacteristicType.identify:
            return .success()
        case HAPCharacteristicType.setupEndpoints,
             HAPCharacteristicType.selectedRTPStreamConfiguration,
             HAPCharacteristicType.setupDataStreamTransport,
             HAPCharacteristicType.selectedCameraRecordingConfiguration:
            // Media transport hooks (SRTP/WebRTC/HDS/fMP4) are not implemented yet.
            return .failure(.unableToCommunicate)
        default:
            guard request.characteristic.perms.contains(.pairedWrite) else {
                return .failure(.readOnly)
            }
            if let value = request.value {
                overrides[Self.key(aid: request.aid, iid: request.iid)] = value
            }
            if request.responseRequested, let value = request.value {
                return .success(value)
            }
            return .success()
        }
    }

    func identifyPrimaryAccessory() async {}

    func handleCustomRequest(_ request: HAPHTTPRequest, context: HAPRequestContext) async -> HAPHTTPResponse? {
        nil
    }

    /// Updates a characteristic value (for example a motion sensor) cached on this delegate.
    func setValue(_ value: HAPCharacteristicValue, aid: Int, iid: Int) {
        overrides[Self.key(aid: aid, iid: iid)] = value
    }

    private static func key(aid: Int, iid: Int) -> String {
        "\(aid).\(iid)"
    }

    private static func convert(_ json: HAPJSONValue?, format: HAPCharacteristicFormat) -> HAPCharacteristicValue? {
        guard let json else { return nil }
        switch format {
        case .bool:
            guard let value = json.boolValue else { return nil }
            return .bool(value)
        case .uint8, .uint16, .uint32, .uint64:
            switch json {
            case .int(let value) where value >= 0:
                return .uint(UInt64(value))
            case .uint(let value):
                return .uint(value)
            case .double(let value) where value >= 0:
                return .uint(UInt64(value))
            default:
                return nil
            }
        case .int:
            if let value = json.intValue {
                return .int(Int32(clamping: value))
            }
            if case .uint(let value) = json {
                return .int(Int32(clamping: value))
            }
            return nil
        case .float:
            guard let value = json.doubleValue else { return nil }
            return .float(value)
        case .string:
            guard let value = json.stringValue else { return nil }
            return .string(value)
        case .tlv8:
            guard let value = json.stringValue else { return nil }
            return .tlv8(Data(base64Encoded: value) ?? Data())
        case .data:
            guard let value = json.stringValue else { return nil }
            return .data(Data(base64Encoded: value) ?? Data())
        }
    }
}
