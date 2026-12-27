import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("SQLite HAP pairing store")
struct HAPSQLitePairingStoreTests {
    @Test("bridge identity round-trips through SQLite and keeps app-only fields")
    func identityRoundTrip() async throws {
        let db = try AppDatabase(inMemory: true)
        var bridge = try db.homeKitBridge()
        bridge.enabled = true
        bridge.port = 51999
        try db.saveHomeKitBridge(bridge)
        let store = HAPSQLitePairingStore(database: db)

        let identity = try #require(try await store.loadIdentity())
        #expect(identity.isValid)
        #expect(HAPSetupCode.isValid(identity.setupCode))
        #expect(identity.name == "SwiftNVR")
        #expect(identity.setupPayload.hasPrefix("X-HM://"))

        var updated = identity
        updated.name = "Home Bridge"
        updated.configurationNumber = 7
        updated.setupCode = "518-08-582"
        updated.setupID = "7OSX"
        try await store.saveIdentity(updated)

        let reloaded = try #require(try await store.loadIdentity())
        #expect(reloaded.name == "Home Bridge")
        #expect(reloaded.configurationNumber == 7)
        #expect(reloaded.setupCode == "518-08-582")
        #expect(reloaded.setupID == "7OSX")
        #expect(reloaded.deviceID == identity.deviceID)
        #expect(reloaded.ed25519Seed == identity.ed25519Seed)

        let persisted = try db.homeKitBridge()
        #expect(persisted.enabled)
        #expect(persisted.port == 51999)
        #expect(persisted.setupCode == "51808582")
        #expect(persisted.configNumber == 7)
        #expect(persisted.deviceID == identity.deviceID)
    }

    @Test("pairings persist with keys, permissions and admin state")
    func pairingCRUD() async throws {
        let db = try AppDatabase(inMemory: true)
        let store = HAPSQLitePairingStore(database: db)
        let key = HAPCrypto.randomBytes(32)
        let admin = HAPPairing(identifier: "iphone-1", publicKey: key, permissions: .admin)
        let member = HAPPairing(identifier: "ipad-1", publicKey: HAPCrypto.randomBytes(32), permissions: .regular)

        try await store.addOrUpdatePairing(admin)
        try await store.addOrUpdatePairing(member)
        #expect(try await store.listPairings().count == 2)
        #expect(try await store.pairing(withIdentifier: "iphone-1") == admin)
        #expect(try await store.pairing(withIdentifier: "ipad-1")?.isAdmin == false)
        #expect(try db.homeKitBridge().isPaired)

        let promoted = HAPPairing(identifier: "ipad-1", publicKey: member.publicKey, permissions: .admin)
        try await store.addOrUpdatePairing(promoted)
        #expect(try await store.pairing(withIdentifier: "ipad-1")?.isAdmin == true)
        #expect(try await store.listPairings().count == 2)

        try await store.removePairing(withIdentifier: "ipad-1")
        #expect(try await store.listPairings().map(\.identifier) == ["iphone-1"])
        #expect(try db.homeKitBridge().isPaired)

        try await store.removeAllPairings()
        #expect(try await store.listPairings().isEmpty)
        #expect(!(try db.homeKitBridge().isPaired))
    }

    @Test("failed authentication attempts persist")
    func failedAttempts() async throws {
        let db = try AppDatabase(inMemory: true)
        let store = HAPSQLitePairingStore(database: db)
        #expect(try await store.loadUnsuccessfulAuthenticationAttempts() == 0)
        try await store.saveUnsuccessfulAuthenticationAttempts(3)
        #expect(try await store.loadUnsuccessfulAuthenticationAttempts() == 3)
        try await store.saveUnsuccessfulAuthenticationAttempts(0)
        #expect(try await store.loadUnsuccessfulAuthenticationAttempts() == 0)
    }
}
