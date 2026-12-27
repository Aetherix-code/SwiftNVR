import CryptoKit
import Foundation

/// Persistent identity and configuration of SwiftNVR's HomeKit bridge accessory.
public struct HomeKitBridgeState: Codable, Sendable, Hashable {
    /// Whether the HAP accessory server should be running.
    public var enabled: Bool
    /// Name shown in Apple Home for the bridge accessory.
    public var name: String
    /// Eight setup-code digits without dashes.
    public var setupCode: String
    /// Four-character setup ID printed in the QR payload.
    public var setupID: String
    /// HAP device ID formatted `AA:BB:CC:DD:EE:FF` (Bonjour `id` and accessory identifier).
    public var deviceID: String
    /// Base64-encoded raw Ed25519 signing seed (accessory long-term secret key).
    public var privateKeySeed: String
    /// Base64-encoded raw Ed25519 public key.
    public var publicKey: String
    /// HAP configuration number (`c#` in the Bonjour TXT record).
    public var configNumber: Int
    /// HAP state number (`s#` in the Bonjour TXT record).
    public var stateNumber: Int
    /// TCP port the HAP server listens on.
    public var port: Int
    /// Whether the accessory has been paired and should no longer advertise the setup QR.
    public var isPaired: Bool
    /// Consecutive failed Pair Setup attempts, persisted for HAP's 100-try lockout.
    public var failedAuthAttempts: Int
    /// Version of the advertised HomeKit live-streaming profile. Incremented when the
    /// advertised resolutions/capabilities change so `configNumber` is bumped once and
    /// controllers refresh their cached accessory database.
    public var liveProfileVersion: Int

    public init(
        enabled: Bool = false,
        name: String = "SwiftNVR",
        setupCode: String,
        setupID: String,
        deviceID: String = "",
        privateKeySeed: String,
        publicKey: String,
        configNumber: Int = 1,
        stateNumber: Int = 1,
        port: Int = 51826,
        isPaired: Bool = false,
        failedAuthAttempts: Int = 0,
        liveProfileVersion: Int = 1
    ) {
        self.enabled = enabled
        self.name = name
        self.setupCode = setupCode
        self.setupID = setupID
        self.deviceID = deviceID
        self.privateKeySeed = privateKeySeed
        self.publicKey = publicKey
        self.configNumber = configNumber
        self.stateNumber = stateNumber
        self.port = port
        self.isPaired = isPaired
        self.failedAuthAttempts = failedAuthAttempts
        self.liveProfileVersion = liveProfileVersion
    }

    /// Setup code formatted as `XXX-XX-XXX` for display in the UI.
    public var formattedSetupCode: String {
        let digits = setupCode.filter(\.isNumber)
        guard digits.count == 8 else { return setupCode }
        let start = digits.startIndex
        let first = digits[start..<digits.index(start, offsetBy: 3)]
        let second = digits[digits.index(start, offsetBy: 3)..<digits.index(start, offsetBy: 5)]
        let third = digits[digits.index(start, offsetBy: 5)..<digits.index(start, offsetBy: 8)]
        return "\(first)-\(second)-\(third)"
    }

    /// HomeKit setup payload (`X-HM://...`) for the bridge QR code. Uses the Bridge
    /// accessory category and the IP pairing transport flag.
    public var setupPayloadURI: String {
        let digits = setupCode.filter(\.isNumber).prefix(8)
        let code = UInt64(digits) ?? 0
        let value = (UInt64(2) << 31) | (UInt64(1) << 28) | code
        var number = value
        let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        var encoded = ""
        repeat {
            encoded.append(alphabet[Int(number % 36)])
            number /= 36
        } while number > 0
        while encoded.count < 9 { encoded.append("0") }
        return "X-HM://\(String(encoded.reversed()))\(setupID)"
    }

    /// Creates a fresh bridge identity with a random setup code, setup ID and Ed25519 key pair.
    public static func makeIdentity(
        enabled: Bool = false,
        name: String = "SwiftNVR",
        port: Int = 51826
    ) -> HomeKitBridgeState {
        let key = Curve25519.Signing.PrivateKey()
        return HomeKitBridgeState(
            enabled: enabled,
            name: name,
            setupCode: Self.makeSetupCode(),
            setupID: Self.makeSetupID(),
            deviceID: HAPDeviceID.generate(),
            privateKeySeed: key.rawRepresentation.base64EncodedString(),
            publicKey: key.publicKey.rawRepresentation.base64EncodedString(),
            configNumber: 1,
            stateNumber: 1,
            port: port,
            isPaired: false,
            failedAuthAttempts: 0
        )
    }

    /// Random eight-digit HomeKit setup code, excluding codes HAP does not allow.
    public static func makeSetupCode() -> String {
        let forbidden: Set<String> = [
            "00000000", "11111111", "22222222", "33333333", "44444444",
            "55555555", "66666666", "77777777", "88888888", "99999999",
            "12345678", "87654321"
        ]
        while true {
            var code = ""
            for _ in 0..<8 {
                code.append(String(Int.random(in: 0...9)))
            }
            guard !forbidden.contains(code) else { continue }
            // HAP also disallows codes whose first three and last five digits form a
            // sequence such as 123-45-678 or 987-65-432 (covered above) and
            // 000-00-000 style patterns (covered by repeated-digit check).
            return code
        }
    }

    /// Random four-character uppercase base-36 setup ID.
    public static func makeSetupID() -> String {
        let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        return String((0..<4).map { _ in alphabet[Int.random(in: 0..<alphabet.count)] })
    }
}

/// A paired HomeKit controller stored alongside the bridge identity.
public struct HomeKitPairingRecord: Codable, Sendable, Hashable {
    public var id: String
    /// Base64-encoded raw Ed25519 public key (LTPK) supplied by the controller.
    public var publicKey: String
    /// HAP pairing permissions bitmask.
    public var permissions: Int
    public var addedAt: Date

    public init(id: String, publicKey: String, permissions: Int, addedAt: Date = Date()) {
        self.id = id
        self.publicKey = publicKey
        self.permissions = permissions
        self.addedAt = addedAt
    }

    public var isAdmin: Bool { permissions & 1 != 0 }
}
