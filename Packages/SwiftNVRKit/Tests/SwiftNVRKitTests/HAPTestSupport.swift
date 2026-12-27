import Foundation
@testable import SwiftNVRKit

/// Decodes a hex string, ignoring spaces, newlines, tabs and underscores.
func hexData(_ string: String, file: StaticString = #filePath, line: UInt = #line) -> Data {
    let cleaned = string.filter { $0.isHexDigit }
    precondition(cleaned.count % 2 == 0, "odd number of hex digits", file: file, line: line)
    var data = Data()
    var index = cleaned.startIndex
    while index < cleaned.endIndex {
        let next = cleaned.index(index, offsetBy: 2)
        guard let byte = UInt8(cleaned[index..<next], radix: 16) else {
            preconditionFailure("invalid hex byte", file: file, line: line)
        }
        data.append(byte)
        index = next
    }
    return data
}

func hexString(_ data: Data) -> String {
    data.map { String(format: "%02X", $0) }.joined()
}

/// Index of the first TLV item with the given type in encoded TLV8 data.
func tlvValue(_ type: UInt8, in data: Data) -> Data? {
    (try? TLV8(data: data))?.value(ofType: type)
}

/// Test identity with deterministic values so assertions can use known outputs.
func makeTestIdentity(
    name: String = "SwiftNVR Test Bridge",
    setupCode: String = "518-08-582",
    setupID: String = "7OSX",
    deviceID: String = "AA:BB:CC:DD:EE:FF",
    seed: Data = Data(repeating: 0x42, count: 32),
    category: UInt16 = HAPAccessoryCategory.bridge
) -> HAPBridgeIdentity {
    HAPBridgeIdentity(
        deviceID: deviceID,
        ed25519Seed: seed,
        setupCode: setupCode,
        setupID: setupID,
        configurationNumber: 1,
        stateNumber: 1,
        featureFlags: 0,
        category: category,
        name: name,
        model: "SwiftNVR"
    )
}
