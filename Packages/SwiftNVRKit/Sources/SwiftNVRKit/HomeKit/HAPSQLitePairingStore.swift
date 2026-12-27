import Foundation

extension HomeKitBridgeState {
    /// Converts the app's persisted bridge state into the HAP bridge identity used by ``HAPServer``.
    public var hapIdentity: HAPBridgeIdentity {
        let validDeviceID = HAPDeviceID.isValid(deviceID) ? deviceID : HAPDeviceID.generate()
        let seedData = Data(base64Encoded: privateKeySeed)
        let validSeed: Data
        if let seedData, seedData.count == 32 {
            validSeed = seedData
        } else {
            validSeed = HAPCrypto.randomBytes(32)
        }
        let normalizedCode = HAPSetupCode.normalize(setupCode) ?? HAPSetupCode.generate()
        let validSetupID = HAPSetupID.isValid(setupID) ? setupID : HAPSetupID.generate()
        return HAPBridgeIdentity(
            deviceID: validDeviceID,
            ed25519Seed: validSeed,
            setupCode: normalizedCode,
            setupID: validSetupID,
            configurationNumber: UInt16(clamping: max(1, configNumber)),
            stateNumber: UInt8(clamping: max(1, stateNumber)),
            featureFlags: 0,
            category: HAPAccessoryCategory.bridge,
            name: name.isEmpty ? "SwiftNVR" : name,
            model: "SwiftNVR"
        )
    }

    /// Copies a HAP bridge identity into the app's persisted bridge state, keeping app-only
    /// fields such as whether the bridge is enabled and its listening port.
    public mutating func apply(_ identity: HAPBridgeIdentity) {
        let digits = identity.setupCode.filter(\.isNumber)
        if digits.count == 8 {
            setupCode = digits
        }
        setupID = identity.setupID
        deviceID = identity.deviceID
        privateKeySeed = identity.ed25519Seed.base64EncodedString()
        publicKey = identity.longTermPublicKey.base64EncodedString()
        configNumber = Int(identity.configurationNumber)
        stateNumber = Int(identity.stateNumber)
        let trimmedName = identity.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty { name = trimmedName }
    }
}

/// ``HAPPairingStore`` backed by SwiftNVR's SQLite database.
///
/// The bridge identity lives in `homekit_bridge` and paired controllers in `homekit_pairing`.
/// No configuration files are written.
public actor HAPSQLitePairingStore: HAPPairingStore {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    public func loadIdentity() async throws -> HAPBridgeIdentity? {
        var state = try database.homeKitBridge()
        let identity = state.hapIdentity
        var normalized = state
        normalized.apply(identity)
        if normalized != state {
            try database.saveHomeKitBridge(normalized)
            state = normalized
        }
        return identity
    }

    public func saveIdentity(_ identity: HAPBridgeIdentity) async throws {
        var state = try database.homeKitBridge()
        state.apply(identity)
        state.isPaired = !(try database.homeKitPairings()).isEmpty
        try database.saveHomeKitBridge(state)
    }

    public func listPairings() async throws -> [HAPPairing] {
        try database.homeKitPairings().compactMap(Self.pairing(from:))
    }

    public func pairing(withIdentifier identifier: String) async throws -> HAPPairing? {
        try database.homeKitPairings()
            .first { $0.id == identifier }
            .flatMap(Self.pairing(from:))
    }

    public func addOrUpdatePairing(_ pairing: HAPPairing) async throws {
        let existing = try database.homeKitPairings().first { $0.id == pairing.identifier }
        let record = HomeKitPairingRecord(
            id: pairing.identifier,
            publicKey: pairing.publicKey.base64EncodedString(),
            permissions: Int(pairing.permissions.rawValue),
            addedAt: existing?.addedAt ?? Date()
        )
        try database.saveHomeKitPairing(record)
        var state = try database.homeKitBridge()
        state.isPaired = true
        try database.saveHomeKitBridge(state)
    }

    public func removePairing(withIdentifier identifier: String) async throws {
        try database.deleteHomeKitPairing(id: identifier)
        var state = try database.homeKitBridge()
        state.isPaired = !(try database.homeKitPairings()).isEmpty
        try database.saveHomeKitBridge(state)
    }

    public func removeAllPairings() async throws {
        try database.deleteAllHomeKitPairings()
        var state = try database.homeKitBridge()
        state.isPaired = false
        try database.saveHomeKitBridge(state)
    }

    public func loadUnsuccessfulAuthenticationAttempts() async throws -> Int {
        try database.homeKitBridge().failedAuthAttempts
    }

    public func saveUnsuccessfulAuthenticationAttempts(_ count: Int) async throws {
        var state = try database.homeKitBridge()
        state.failedAuthAttempts = max(0, count)
        try database.saveHomeKitBridge(state)
    }

    private static func pairing(from record: HomeKitPairingRecord) -> HAPPairing? {
        guard let key = Data(base64Encoded: record.publicKey), key.count == 32 else { return nil }
        return HAPPairing(
            identifier: record.id,
            publicKey: key,
            permissions: HAPPairingPermissions(rawValue: UInt8(clamping: record.permissions))
        )
    }
}
