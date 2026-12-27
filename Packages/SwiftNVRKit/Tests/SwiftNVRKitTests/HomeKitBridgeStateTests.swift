import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("HomeKit bridge settings")
struct HomeKitBridgeStateTests {
    @Test("setup payload encodes bridge category, IP flag, setup code and setup ID")
    func setupPayload() {
        let bridge = HomeKitBridgeState(
            name: "SwiftNVR",
            setupCode: "51808582",
            setupID: "7OSX",
            privateKeySeed: "",
            publicKey: ""
        )
        #expect(bridge.formattedSetupCode == "518-08-582")
        #expect(bridge.setupPayloadURI == "X-HM://0024BRZUU7OSX")
    }

    @Test("generated identity has valid setup data and an Ed25519 key pair")
    func generatedIdentity() {
        let bridge = HomeKitBridgeState.makeIdentity()
        #expect(bridge.setupCode.count == 8)
        #expect(bridge.setupCode.allSatisfy { $0.isNumber })
        #expect(bridge.setupID.count == 4)
        #expect(bridge.setupID == bridge.setupID.uppercased())
        #expect(bridge.port == 51826)
        #expect(!bridge.enabled)
        #expect(!bridge.privateKeySeed.isEmpty)
        #expect(!bridge.publicKey.isEmpty)
        #expect(bridge.privateKeySeed != bridge.publicKey)
        #expect(bridge.setupPayloadURI.hasPrefix("X-HM://"))
        #expect(bridge.setupPayloadURI.hasSuffix(bridge.setupID))
    }
}
