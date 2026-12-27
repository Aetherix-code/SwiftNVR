import CryptoKit
import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("HAP big integer and Montgomery arithmetic")
struct HAPBigUIntTests {
    @Test("parses and formats big-endian bytes and hex")
    func bytesAndHex() {
        let value = HAPBigUInt(hex: "01 00 00 00 00 00 00 00 00 00 00 00 00 00 00 02")!
        #expect(value.limbs == [0x0000_0000_0000_0002, 0x0100_0000_0000_0000])
        #expect(value.bitLength == 121)
        #expect(value.minimalBigEndianBytes == hexData("01000000000000000000000000000002"))
        #expect(value.bigEndianBytes(paddedTo: 20) == hexData("0000000001000000000000000000000000000002"))
        #expect(HAPBigUInt(bigEndianBytes: hexData("0000000000000000000000000000000000")).isZero)
        #expect(HAPBigUInt(0).minimalBigEndianBytes.isEmpty)
        #expect(value.description == "1000000000000000000000000000002")
    }

    @Test("compares, adds, subtracts and multiplies")
    func arithmetic() {
        let p = HAPBigUInt(hex: "0400000000000000000123456789ABCDEF")!
        let q = HAPBigUInt(hex: "40FEDCBA9876543210")!
        #expect(p.multiplied(by: q).description == "103FB72EA61D950C84049F353E3186B53022236D88FE5618CF0")
        let sum = p.adding(q)
        #expect(sum.subtracting(q) == p)
        #expect(q < p)
        #expect(p.adding(HAPBigUInt(1)).subtracting(p) == HAPBigUInt(1))
    }

    @Test("long division produces quotient and remainder")
    func division() {
        let x = HAPBigUInt(hex: "10000000000000000005CE0E9A56015FEC5AADFA328AE398115")!
        let y = HAPBigUInt(hex: "40891087B8E3B70CB1")!
        let (quotient, remainder) = x.quotientAndRemainder(dividingBy: y)
        #expect(quotient.description == "3F7812939EB91BDD0E6193E568B5C365E")
        #expect(remainder.description == "2D983C7219C9B98217")
        #expect(quotient.multiplied(by: y).adding(remainder) == x)
        #expect(HAPBigUInt(5).quotientAndRemainder(dividingBy: HAPBigUInt(7)).quotient == HAPBigUInt())
    }

    @Test("Montgomery multiplication and exponentiation match known values")
    func montgomery() {
        let mersenne = HAPBigUInt(hex: "7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF")!
        let montgomery = HAPMontgomery(modulus: mersenne)!
        let a = HAPBigUInt(hex: "0x18EE90FF6C373E0EE4E3F0AD2")!
        let b = HAPBigUInt(hex: "0xC7748819DFFB62438D1C67EEA")!
        #expect(montgomery.multiply(a, b).description == "6CFE0022E5D56AAFEB06E9E45DA03A50")
        #expect(montgomery.power(a, b).description == "6D589509B403EB9ADA7A819ECEC43DF9")
        #expect(montgomery.power(HAPBigUInt(3), HAPBigUInt(1000)).description == "741DD636FCED9AF3211F927E6E87A273")
        #expect(montgomery.power(a, HAPBigUInt(0)) == HAPBigUInt(1))
        // Even moduli are rejected.
        #expect(HAPMontgomery(modulus: HAPBigUInt(10)) == nil)
        #expect(HAPMontgomery(modulus: HAPBigUInt(1)) == nil)
    }
}

@Suite("HAP SRP-6a")
struct HAPSRPTests {
    // HAP specification 5.5.2 "SRP Test Vectors" (RFC 5054 3072-bit group, SHA-512).
    static let vectorA = hexData("""
        FAB6F5D2 615D1E32 3512E799 1CC37443 F487DA60 4CA8C923 0FCB04E5 41DCE628
        0B27CA46 80B0374F 179DC3BD C7553FE6 2459798C 701AD864 A91390A2 8C93B644
        ADBF9C00 745B942B 79F9012A 21B9B787 82319D83 A1F83628 66FBD6F4 6BFC0DDB
        2E1AB6E4 B45A9906 B82E37F0 5D6F97F6 A3EB6E18 2079759C 4F684783 7B62321A
        C1B4FA68 641FCB4B B98DD697 A0C73641 385F4BAB 25B79358 4CC39FC8 D48D4BD8
        67A9A3C1 0F8EA121 70268E34 FE3BBE6F F89998D6 0DA2F3E4 283CBEC1 393D52AF
        724A5723 0C604E9F BCE583D7 613E6BFF D67596AD 121A8707 EEC46944 95703368
        6A155F64 4D5C5863 B48F61BD BF19A53E AB6DAD0A 186B8C15 2E5F5D8C AD4B0EF8
        AA4EA500 8834C3CD 342E5E0F 167AD045 92CD8BD2 79639398 EF9E114D FAAAB919
        E14E8509 89224DDD 98576D79 385D2210 902E9F9B 1F2D86CF A47EE244 635465F7
        1058421A 0184BE51 DD10CC9D 079E6F16 04E7AA9B 7CF7883C 7D4CE12B 06EBE160
        81E23F27 A231D184 32D7D1BB 55C28AE2 1FFCF005 F57528D1 5A88881B B3BBB7FE
        """)
    static let vectorB = hexData("""
        40F57088 A482D4C7 733384FE 0D301FDD CA9080AD 7D4F6FDF 09A01006 C3CB6D56
        2E41639A E8FA21DE 3B5DBA75 85B27558 9BDB2798 63C56280 7B2B9908 3CD1429C
        DBE89E25 BFBD7E3C AD3173B2 E3C5A0B1 74DA6D53 91E6A06E 465F037A 40062548
        39A56BF7 6DA84B1C 94E0AE20 8576156F E5C140A4 BA4FFC9E 38C3B07B 88845FC6
        F7DDDA93 381FE0CA 6084C4CD 2D336E54 51C464CC B6EC65E7 D16E548A 273E8262
        84AF2559 B6264274 215960FF F47BDD63 D3AFF064 D6137AF7 69661C9D 4FEE4738
        2603C88E AA098058 1D077584 61B777E4 356DDA58 35198B51 FEEA308D 70F75450
        B71675C0 8C7D8302 FD7539DD 1FF2A11C B4258AA7 0D234436 AA42B6A0 615F3F91
        5D55CC3B 966B2716 B36E4D1A 06CE5E5D 2EA3BEE5 A1270E87 51DA45B6 0B997B0F
        FDB0F996 2FEE4F03 BEE780BA 0A845B1D 92714217 83AE6601 A61EA2E3 42E4F2E8
        BC935A40 9EAD19F2 21BD1B74 E2964DD1 9FC845F6 0EFC0933 8B60B6B2 56D8CAC8
        89CCA306 CC370A0B 18C8B886 E95DA0AF 5235FEF4 393020D2 B7F30569 04759042
        """)
    static let vectorVerifier = hexData("""
        9B5E0617 01EA7AEB 39CF6E35 19655A85 3CF94C75 CAF2555E F1FAF759 BB79CB47
        7014E04A 88D68FFC 05323891 D4C205B8 DE81C2F2 03D8FAD1 B24D2C10 9737F1BE
        BBD71F91 2447C4A0 3C26B9FA D8EDB3E7 80778E30 2529ED1E E138CCFC 36D4BA31
        3CC48B14 EA8C22A0 186B222E 655F2DF5 603FD75D F76B3B08 FF895006 9ADD03A7
        54EE4AE8 8587CCE1 BFDE3679 4DBAE459 2B7B904F 442B041C B17AEBAD 1E3AEBE3
        CBE99DE6 5F4BB1FA 00B0E7AF 06863DB5 3B02254E C66E781E 3B62A821 2C86BEB0
        D50B5BA6 D0B478D8 C4E9BBCE C2176532 6FBD1405 8D2BBDE2 C33045F0 3873E539
        48D78B79 4F0790E4 8C36AED6 E880F557 427B2FC0 6DB5E1E2 E1D7E661 AC482D18
        E528D729 5EF74372 95FF1A72 D4027717 13F16876 DD050AE5 B7AD53CC B90855C9
        39566483 58ADFD96 6422F524 98732D68 D1D7FBEF 10D78034 AB8DCB6F 0FCF885C
        C2B2EA2C 3E6AC866 09EA058A 9DA8CC63 531DC915 414DF568 B09482DD AC1954DE
        C7EB714F 6FF7D44C D5B86F6B D1158109 30637C01 D0F6013B C9740FA2 C633BA89
        """)
    static let vectorPremaster = hexData("""
        F1036FEC D017C823 9C0D5AF7 E0FCF0D4 08B009E3 6411618A 60B23AAB BFC38339
        72682312 14BAACDC 94CA1C53 F442FB51 C1B027C3 18AE238E 16414D60 D1881B66
        486ADE10 ED02BA33 D098F6CE 9BCF1BB0 C46CA2C4 7F2F174C 59A9C61E 2560899B
        83EF6113 1E6FB30B 714F4E43 B735C9FE 6080477C 1B83E409 3E4D456B 9BCA492C
        F9339D45 BC42E67C E6C02C24 3E49F5DA 42A869EC 855780E8 4207B8A1 EA6501C4
        78AAC0DF D3D22614 F531A00D 826B7954 AE8B14A9 85A42931 5E6DD366 4CF47181
        496A9432 9CDE8005 CAE63C2F 9CA4969B FE840019 24037C44 6559BDBB 9DB9D4DD
        142FBCD7 5EEF2E16 2C843065 D99E8F05 762C4DB7 ABD9DB20 3D41AC85 A58C05BD
        4E2DBF82 2A934523 D54E0653 D376CE8B 56DCB452 7DDDC1B9 94DC7509 463A7468
        D7F02B1B EB168571 4CE1DD1E 71808A13 7F788847 B7C6B7BF A1364474 B3B7E894
        78954F6A 8E68D45B 85A88E4E BFEC1336 8EC0891C 3BC86CF5 00978801 78D86135
        E7287234 58538858 D715B7B2 47406222 C1019F53 603F0169 52D49710 0858824C
        """)

    @Test("modulus matches the RFC 5054 3072-bit group")
    func modulus() {
        #expect(HAPSRP.modulusHex.count == 768)
        #expect(HAPSRP.modulus.bitLength == 3072)
        #expect(HAPSRP.modulus.bigEndianBytes(paddedTo: 384).count == 384)
        #expect(HAPSRP.modulus.isOdd)
    }

    @Test("matches the HAP specification SRP test vector")
    func knownVector() throws {
        let salt = hexData("BEB25379 D1A8581E B5A72767 3A2441EE")
        let a = hexData("60975527 035CF2AD 1989806F 0407210B C81EDC04 E2762A56 AFD529DD DA2D4393")
        let b = hexData("E487CB59 D31AC550 471E81F0 0F6928E0 1DDA08E9 74A004F4 9E61F5D1 05284D20")
        let expectedU = hexData("""
            03AE5F3C 3FA9EFF1 A50D7DBB 8D2F60A1 EA66EA71 2D50AE97 6EE34641 A1CD0E51
            C4683DA3 83E8595D 6CB56A15 D5FBC754 3E07FBDD D316217E 01A391A1 8EF06DFF
            """)
        let expectedK = hexData("""
            5CBC219D B052138E E1148C71 CD449896 3D682549 CE91CA24 F098468F 06015BEB
            6AF245C2 093F98C3 651BCA83 AB8CAB2B 580BBF02 184FEFDF 26142F73 DF95AC50
            """)

        let x = HAPSRP.computeX(salt: salt, username: "alice", password: "password123")
        #expect(x == hexData("B149ECB0946B0B206D77E73D95DEB7C41BD12E86A5E2EEA3893D5416591A002FF94BFEA384DC0E1C550F7ED4D5A9D2AD1F1526F01C56B5C10577730CC4A4D709"))

        let verifier = HAPSRP.computeVerifier(salt: salt, username: "alice", password: "password123")
        #expect(verifier == Self.vectorVerifier)

        #expect(HAPSRP.clientPublicKey(privateKey: a) == Self.vectorA)
        #expect(HAPSRP.serverPublicKey(verifier: verifier, privateKey: b) == Self.vectorB)
        #expect(HAPSRP.scramblingParameter(A: Self.vectorA, B: Self.vectorB) == expectedU)

        let serverSecret = HAPSRP.serverPremasterSecret(A: Self.vectorA, B: Self.vectorB, privateKey: b, verifier: verifier)
        #expect(serverSecret == Self.vectorPremaster)

        let clientSecret = HAPSRP.clientPremasterSecret(A: Self.vectorA, B: Self.vectorB, privateKey: a, x: x)
        #expect(clientSecret == Self.vectorPremaster)

        #expect(HAPSRP.sessionKey(premasterSecret: Self.vectorPremaster) == expectedK)
    }

    @Test("rejects A or B that is a multiple of N")
    func rejectsZeroModuloN() {
        let zero = Data(repeating: 0, count: 384)
        let modulusBytes = HAPSRP.modulus.bigEndianBytes(paddedTo: 384)
        #expect(HAPSRP.serverPremasterSecret(A: zero, B: Self.vectorB, privateKey: hexData("01"), verifier: Self.vectorVerifier) == nil)
        #expect(HAPSRP.serverPremasterSecret(A: modulusBytes, B: Self.vectorB, privateKey: hexData("01"), verifier: Self.vectorVerifier) == nil)
        #expect(HAPSRP.clientPremasterSecret(A: Self.vectorA, B: zero, privateKey: hexData("01"), x: hexData("02")) == nil)
        #expect(HAPSRP.clientPremasterSecret(A: Self.vectorA, B: modulusBytes, privateKey: hexData("01"), x: hexData("02")) == nil)
    }

    @Test("Pair-Setup client and server agree on S, M1 and M2")
    func pairSetupProofs() {
        let salt = HAPCrypto.randomBytes(16)
        let verifier = HAPSRP.computeVerifier(salt: salt, password: "518-08-582")
        let b = HAPCrypto.randomBytes(32)
        let a = HAPCrypto.randomBytes(32)
        let serverB = HAPSRP.serverPublicKey(verifier: verifier, privateKey: b)
        let clientA = HAPSRP.clientPublicKey(privateKey: a)
        let x = HAPSRP.computeX(salt: salt, password: "518-08-582")

        let serverS = HAPSRP.serverPremasterSecret(A: clientA, B: serverB, privateKey: b, verifier: verifier)
        let clientS = HAPSRP.clientPremasterSecret(A: clientA, B: serverB, privateKey: a, x: x)
        #expect(serverS != nil)
        #expect(serverS == clientS)

        let serverK = HAPSRP.sessionKey(premasterSecret: serverS!)
        let clientK = HAPSRP.sessionKey(premasterSecret: clientS!)
        #expect(serverK == clientK)

        let clientM1 = HAPSRP.serverProofM1(A: clientA, B: serverB, salt: salt, sessionKey: clientK)
        let serverM1 = HAPSRP.serverProofM1(A: clientA, B: serverB, salt: salt, sessionKey: serverK)
        #expect(clientM1 == serverM1)
        #expect(clientM1.count == 64)
        #expect(HAPSRP.proofM2(A: clientA, M1: clientM1, sessionKey: clientK) == HAPSRP.proofM2(A: clientA, M1: serverM1, sessionKey: serverK))

        // A wrong password yields a different premaster secret and proof.
        let wrongVerifier = HAPSRP.computeVerifier(salt: salt, password: "111-11-112")
        let wrongB = HAPSRP.serverPublicKey(verifier: wrongVerifier, privateKey: b)
        let wrongServerS = HAPSRP.serverPremasterSecret(A: clientA, B: wrongB, privateKey: b, verifier: wrongVerifier)
        #expect(wrongServerS != serverS)
    }
}

@Suite("HAP crypto primitives")
struct HAPCryptoTests {
    @Test("HKDF-SHA512 matches independently computed vectors")
    func hkdfVectors() {
        let ikm = Data((0..<64).map { UInt8($0) })
        #expect(hexString(HAPCrypto.hkdfSHA512(inputKey: ikm, salt: Data("Pair-Setup-Encrypt-Salt".utf8), info: Data("Pair-Setup-Encrypt-Info".utf8), outputByteCount: 32))
            == "B6335536162D6629E4C0BADE85F1B712C85A364BAB0DEDB25014CFB814489273")
        #expect(hexString(HAPCrypto.hkdfSHA512(inputKey: ikm, salt: Data("Pair-Setup-Controller-Sign-Salt".utf8), info: Data("Pair-Setup-Controller-Sign-Info".utf8), outputByteCount: 32))
            == "0466A0BF8CE2BAAA4DCF7797775DB7F1C3040E75F035338E97DE03EB2033FCC4")
        #expect(hexString(HAPCrypto.hkdfSHA512(inputKey: ikm, salt: Data("Pair-Setup-Accessory-Sign-Salt".utf8), info: Data("Pair-Setup-Accessory-Sign-Info".utf8), outputByteCount: 32))
            == "E05A60CCF621522918F88F6709298FF62695AC9DDD9F80F589E484E4A74528D9")

        let shared = hexData("11223344556677889900AABBCCDDEEFF11223344556677889900AABBCCDDEEFF")
        #expect(hexString(HAPCrypto.hkdfSHA512(inputKey: shared, salt: Data("Control-Salt".utf8), info: Data("Control-Read-Encryption-Key".utf8), outputByteCount: 32))
            == "5C60D7633B5E81DDC727C52FF4A448F951408C26210F5DB899DE0D951CE4C356")
        #expect(hexString(HAPCrypto.hkdfSHA512(inputKey: shared, salt: Data("Control-Salt".utf8), info: Data("Control-Write-Encryption-Key".utf8), outputByteCount: 32))
            == "CA1AFB8C8BFC47ECA61E9B536E208E990DB6F7F464F6D245EB424718339297CB")

        // Long-output vector (82 bytes) and empty salt/info vector.
        let longInput = Data((0..<80).map { UInt8($0) })
        #expect(hexString(HAPCrypto.hkdfSHA512(inputKey: longInput, salt: Data((0x60..<0xB0).map { UInt8($0) }), info: Data((0xB0..<0x100).map { UInt8($0) }), outputByteCount: 82))
            == "CE6C97192805B346E6161E821ED165673B84F400A2B514B2FE23D84CD189DDF1B695B48CBD1C8388441137B3CE28F16AA64BA33BA466B24DF6CFCB021ECFF235F6A2056CE3AF1DE44D572097A8505D9E7A93")
        #expect(hexString(HAPCrypto.hkdfSHA512(inputKey: Data(repeating: 0x0B, count: 22), salt: Data(), info: Data(), outputByteCount: 42))
            == "F5FA02B18298A72A8C23898A8703472C6EB179DC204C03425C970E3B164BF90FFF22D04836D0E2343BAC")
    }

    @Test("ChaCha20-Poly1305 matches RFC 8439 section 2.8.2")
    func chachaPolyVector() throws {
        let key = hexData("808182838485868788898A8B8C8D8E8F909192939495969798999A9B9C9D9E9F")
        let nonce = hexData("070000004041424344454647")
        let aad = hexData("50515253C0C1C2C3C4C5C6C7")
        let plaintext = Data("Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.".utf8)
        let expectedCiphertext = hexData("""
            D31A8D34648E60DB7B86AFBC53EF7EC2A4ADED51296E08FEA9E2B5A736EE62D6
            3DBEA45E8CA9671282FAFB69DA92728B1A71DE0A9E060B2905D6A5B67ECD3B36
            92DDBD7F2D778B8C9803AEE328091B58FAB324E4FAD675945585808B4831D7BC
            3FF4DEF08E4B7A9DE576D26586CEC64B6116
            """)
        let expectedTag = hexData("1AE10B594F09E26A7E902ECBD0600691")

        let sealed = try HAPCrypto.chacha20Poly1305Seal(key: key, nonce: nonce, plaintext: plaintext, aad: aad)
        #expect(sealed == expectedCiphertext + expectedTag)
        let opened = try HAPCrypto.chacha20Poly1305Open(key: key, nonce: nonce, ciphertextAndTag: sealed, aad: aad)
        #expect(opened == plaintext)

        // Tampering with AAD, ciphertext, or tag fails authentication.
        #expect(throws: HAPCryptoError.authenticationFailed) {
            try HAPCrypto.chacha20Poly1305Open(key: key, nonce: nonce, ciphertextAndTag: sealed, aad: hexData("00"))
        }
        var tampered = sealed
        tampered[tampered.count - 1] ^= 0x01
        #expect(throws: HAPCryptoError.authenticationFailed) {
            try HAPCrypto.chacha20Poly1305Open(key: key, nonce: nonce, ciphertextAndTag: tampered, aad: aad)
        }
    }

    @Test("X25519 matches RFC 7748 section 6.1")
    func x25519Vector() throws {
        let alicePrivate = hexData("77076D0A7318A57D3C16C17251B26645DF4C2F87EBC0992AB177FBA51DB92C2A")
        let alicePublic = hexData("8520F0098930A754748B7DDCB43EF75A0DBF3A0D26381AF4EBA4A98EAA9B4E6A")
        let bobPrivate = hexData("5DAB087E624A8A4B79E17F8B83800EE66F3BB1292618B6FD1C2F8B27FF88E0EB")
        let bobPublic = hexData("DE9EDB7D7B7DC1B4D35B61C2ECE435373F8343C85B78674DADFC7E146F882B4F")
        let shared = hexData("4A5D9D5BA4CE2DE1728E3BF480350F25E07E21C947D19E3376F09B3C1E161742")

        #expect(HAPCrypto.x25519PublicKey(forPrivateKey: alicePrivate) == alicePublic)
        #expect(HAPCrypto.x25519PublicKey(forPrivateKey: bobPrivate) == bobPublic)
        #expect(try HAPCrypto.x25519SharedSecret(privateKey: alicePrivate, publicKey: bobPublic) == shared)
        #expect(try HAPCrypto.x25519SharedSecret(privateKey: bobPrivate, publicKey: alicePublic) == shared)
        #expect(throws: HAPCryptoError.invalidKeyLength) {
            try HAPCrypto.x25519SharedSecret(privateKey: Data([1, 2, 3]), publicKey: alicePublic)
        }
    }

    @Test("Ed25519 matches RFC 8032 test vector 1")
    func ed25519Vector() throws {
        let seed = hexData("9D61B19DEFFD5A60BA844AF492EC2CC44449C5697B326919703BAC031CAE7F60")
        let publicKey = hexData("D75A980182B10AB7D54BFED3C964073A0EE172F3DAA62325AF021A68F707511A")
        // RFC 8032 section 7.1 TEST 1 signature for the empty message. CryptoKit signs with
        // hedged (randomized) nonces, so its own signatures are valid but not byte-identical;
        // our verifier must accept the RFC signature and round-trip CryptoKit's signatures.
        let rfcSignature = hexData("""
            E5564300C360AC729086E2CC806E828A84877F1EB8E5D974D873E06522490155
            5FB8821590A33BACC61E39701CF9B46BD25BF5F0595BBE24655141438E7A100B
            """)
        #expect(HAPCrypto.ed25519PublicKey(forSeed: seed) == publicKey)
        #expect(HAPCrypto.ed25519Verify(signature: rfcSignature, message: Data(), publicKey: publicKey))
        #expect(!HAPCrypto.ed25519Verify(signature: rfcSignature, message: Data([0]), publicKey: publicKey))

        let signature = try HAPCrypto.ed25519Sign(message: Data("hello HAP".utf8), seed: seed)
        #expect(signature.count == 64)
        #expect(HAPCrypto.ed25519Verify(signature: signature, message: Data("hello HAP".utf8), publicKey: publicKey))
        #expect(!HAPCrypto.ed25519Verify(signature: signature, message: Data("hello HAP!".utf8), publicKey: publicKey))
        var badSignature = signature
        badSignature[0] ^= 0xFF
        #expect(!HAPCrypto.ed25519Verify(signature: badSignature, message: Data("hello HAP".utf8), publicKey: publicKey))
    }

    @Test("pairing and frame nonces follow the HAP layout")
    func nonces() {
        #expect(HAPCrypto.pairingNonce("PS-Msg05") == Data([0, 0, 0, 0, 0x50, 0x53, 0x2D, 0x4D, 0x73, 0x67, 0x30, 0x35]))
        #expect(HAPCrypto.frameNonce(counter: 0) == Data(repeating: 0, count: 12))
        #expect(HAPCrypto.frameNonce(counter: 0x0102030405060708) == Data([0, 0, 0, 0, 0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01]))
    }
}

@Suite("HAP encrypted session framing")
struct HAPSessionCipherTests {
    private let readKey = Data((0..<32).map { UInt8($0) })
    private let writeKey = Data((32..<64).map { UInt8($0) })

    @Test("frame layout: little-endian plaintext length, ciphertext, tag, AAD header and counter nonce")
    func frameLayout() throws {
        var cipher = try HAPSessionCipher(readKey: readKey, writeKey: writeKey)
        let plaintext = Data("GET /accessories HTTP/1.1\r\n\r\n".utf8)
        let wire = try cipher.encryptMessage(plaintext)
        #expect(wire.count == 2 + plaintext.count + 16)
        #expect(cipher.sentFrameCount == 1)
        // 2-byte little-endian plaintext length.
        #expect(Array(wire.prefix(2)) == [UInt8(plaintext.count & 0xFF), UInt8(plaintext.count >> 8)])
        // The same bytes are the AAD, the nonce is frame 0.
        let opened = try HAPCrypto.chacha20Poly1305Open(
            key: writeKey,
            nonce: HAPCrypto.frameNonce(counter: 0),
            ciphertextAndTag: Data(wire.dropFirst(2)),
            aad: Data(wire.prefix(2))
        )
        #expect(opened == plaintext)
        // Second frame uses counter 1.
        let second = try cipher.encryptMessage(Data([1, 2, 3]))
        let openedSecond = try HAPCrypto.chacha20Poly1305Open(
            key: writeKey,
            nonce: HAPCrypto.frameNonce(counter: 1),
            ciphertextAndTag: Data(second.dropFirst(2)),
            aad: Data(second.prefix(2))
        )
        #expect(openedSecond == Data([1, 2, 3]))
    }

    @Test("two endpoints exchange messages in both directions with independent counters")
    func roundTripBothDirections() throws {
        var accessory = try HAPSessionCipher(readKey: readKey, writeKey: writeKey)
        var controller = try HAPSessionCipher(readKey: writeKey, writeKey: readKey)

        let request = Data(String(repeating: "A", count: 1500).utf8)
        let wireRequest = try controller.encryptMessage(request)
        // 1024 + 476 bytes -> two frames, each with a 2-byte length and 16-byte tag.
        #expect(wireRequest.count == 1500 + 2 * 18)
        #expect(controller.sentFrameCount == 2)

        accessory.appendInbound(wireRequest)
        let decodedRequest = try accessory.decryptAvailableFrames()
        #expect(decodedRequest == request)
        #expect(accessory.receivedFrameCount == 2)

        let response = Data("HTTP/1.1 200 OK\r\n\r\n{}".utf8)
        let wireResponse = try accessory.encryptMessage(response)
        controller.appendInbound(wireResponse)
        #expect(try controller.decryptAvailableFrames() == response)
        // Accessory write counter and controller read counter are separate from their read/write counterparts.
        #expect(accessory.sentFrameCount == 1)
        #expect(controller.receivedFrameCount == 1)
        #expect(controller.sentFrameCount == 2)
        #expect(accessory.receivedFrameCount == 2)
    }

    @Test("handles partial TCP delivery and multiple frames per read")
    func partialDelivery() throws {
        var sender = try HAPSessionCipher(readKey: writeKey, writeKey: readKey)
        var receiver = try HAPSessionCipher(readKey: readKey, writeKey: writeKey)
        let message = Data((0..<2500).map { UInt8(truncatingIfNeeded: $0) })
        let wire = try sender.encryptMessage(message)

        var received = Data()
        var offset = 0
        for chunkSize in [1, 2, 17, 100, 1023, 1024, 700, 5000] {
            guard offset < wire.count else { break }
            let end = min(offset + chunkSize, wire.count)
            receiver.appendInbound(Data(wire[offset..<end]))
            offset = end
            received.append(try receiver.decryptAvailableFrames())
        }
        if offset < wire.count {
            receiver.appendInbound(Data(wire[offset...]))
            received.append(try receiver.decryptAvailableFrames())
        }
        #expect(received == message)
        #expect(receiver.bufferedInboundByteCount == 0)
        #expect(receiver.receivedFrameCount == 3)
    }

    @Test("tampered frames fail authentication without advancing the counter")
    func tamperDetection() throws {
        var sender = try HAPSessionCipher(readKey: writeKey, writeKey: readKey)
        var receiver = try HAPSessionCipher(readKey: readKey, writeKey: writeKey)
        let wire = try sender.encryptMessage(Data("secret".utf8))
        var tampered = wire
        tampered[tampered.count - 1] ^= 0x80
        receiver.appendInbound(tampered)
        #expect(throws: HAPSessionError.authenticationFailed) {
            try receiver.decryptAvailableFrames()
        }
        #expect(receiver.receivedFrameCount == 0)
    }

    @Test("rejects frames announcing more than 1024 bytes and wrong key sizes")
    func invalidInputs() throws {
        var receiver = try HAPSessionCipher(readKey: readKey, writeKey: writeKey)
        receiver.appendInbound(Data([0x01, 0x04])) // 1025 little-endian
        #expect(throws: HAPSessionError.invalidFrameLength(1025)) {
            try receiver.decryptAvailableFrames()
        }
        #expect(throws: HAPSessionError.invalidKeyLength) {
            try HAPSessionCipher(readKey: Data(repeating: 1, count: 16), writeKey: writeKey)
        }
    }

    @Test("computes wire length for fragmented messages")
    func wireLength() {
        #expect(HAPSessionCipher.wireLength(forPlaintextLength: 0) == 0)
        #expect(HAPSessionCipher.wireLength(forPlaintextLength: 1) == 19)
        #expect(HAPSessionCipher.wireLength(forPlaintextLength: 1024) == 1042)
        #expect(HAPSessionCipher.wireLength(forPlaintextLength: 1025) == 1025 + 36)
    }
}

@Suite("HAP setup code, setup ID, setup payload and hash")
struct HAPSetupPayloadTests {
    @Test("setup payload matches HomeKit ADK vectors")
    func payloadVectors() {
        #expect(HAPSetupPayload.string(setupCode: "518-08-582", setupID: "7OSX", category: 7, isPaired: false, supportsIP: true, supportsBLE: false)
            == "X-HM://0071WK4SM7OSX")
        #expect(HAPSetupPayload.string(setupCode: "000-00-000", setupID: "0000", category: 7, isPaired: false, supportsIP: true, supportsBLE: false)
            == "X-HM://00711PP1C0000")
        #expect(HAPSetupPayload.string(setupCode: "000-00-000", setupID: "0000", category: 7, isPaired: true, supportsIP: true, supportsBLE: false)
            == "X-HM://00739MG3K0000")
        #expect(HAPSetupPayload.string(setupCode: "518-08-582", setupID: "7OSX", category: 7, isPaired: false, supportsIP: false, supportsBLE: true)
            == "X-HM://0076CDMX27OSX")
        // No setup code / setup ID (already paired): zero code and "0000" suffix.
        #expect(HAPSetupPayload.string(setupCode: nil, setupID: nil, category: 7, isPaired: false, supportsIP: true, supportsBLE: false)
            == "X-HM://00711PP1C0000")
        // Bridge category (2), unpaired, IP.
        let bridge = HAPSetupPayload.string(setupCode: "518-08-582", setupID: "7OSX", category: HAPAccessoryCategory.bridge)
        #expect(bridge.hasPrefix("X-HM://"))
        #expect(bridge.hasSuffix("7OSX"))
        #expect(bridge.count == "X-HM://".count + 9 + 4)
    }

    @Test("setup hash is Base64 of the first four SHA-512 bytes of setup ID + device ID")
    func setupHash() {
        let hash = HAPSetupPayload.setupHash(setupID: "7OSX", deviceID: "AA:BB:CC:DD:EE:FF")
        #expect(hash == "XIonQA==")
        #expect(Data(base64Encoded: hash)?.count == 4)
        let identity = makeTestIdentity()
        #expect(identity.setupHash == hash)
        // Bridge category (2) payload for the same setup code and setup ID.
        #expect(identity.setupPayload == "X-HM://0024BRZUU7OSX")
        #expect(makeTestIdentity(category: 7).setupPayload == "X-HM://0071WK4SM7OSX")
    }

    @Test("validates setup codes and setup IDs")
    func validation() {
        #expect(HAPSetupCode.isValid("518-08-582"))
        #expect(HAPSetupCode.isValid("101-48-005"))
        #expect(HAPSetupCode.normalize("51808582") == "518-08-582")
        #expect(HAPSetupCode.normalize("518-08-582") == "518-08-582")
        #expect(HAPSetupCode.normalize("12345678") == nil)
        #expect(HAPSetupCode.normalize("5180858") == nil)
        for invalid in ["000-00-000", "111-11-111", "555-55-555", "999-99-999", "123-45-678", "876-54-321", "518-08-58", "51808582-", "518-0a-582"] {
            #expect(!HAPSetupCode.isValid(invalid), "\(invalid) should be rejected")
        }
        #expect(HAPSetupID.isValid("7OSX"))
        #expect(HAPSetupID.isValid("0000"))
        #expect(!HAPSetupID.isValid("7osx"))
        #expect(!HAPSetupID.isValid("7OS"))
        #expect(!HAPSetupID.isValid("7OS!"))
        for _ in 0..<20 {
            let code = HAPSetupCode.generate()
            #expect(HAPSetupCode.isValid(code))
            let setupID = HAPSetupID.generate()
            #expect(HAPSetupID.isValid(setupID))
        }
    }

    @Test("generated identity is internally consistent")
    func generatedIdentity() throws {
        let identity = HAPBridgeIdentity.generate(name: "Test Bridge")
        #expect(identity.isValid)
        #expect(HAPDeviceID.isValid(identity.deviceID))
        #expect(identity.ed25519Seed.count == 32)
        #expect(identity.longTermPublicKey.count == 32)
        #expect(identity.longTermPublicKey == HAPCrypto.ed25519PublicKey(forSeed: identity.ed25519Seed))
        #expect(identity.category == HAPAccessoryCategory.bridge)
        #expect(identity.stateNumber == 1)
        #expect(identity.setupPayload.hasPrefix("X-HM://"))

        // Codable round trip keeps every field.
        let decoded = try JSONDecoder().decode(HAPBridgeIdentity.self, from: JSONEncoder().encode(identity))
        #expect(decoded == identity)

        // Decoding a legacy/partial record supplies defaults for missing optional fields.
        let partial = try JSONDecoder().decode(HAPBridgeIdentity.self, from: Data("""
            {"deviceID":"AA:BB:CC:DD:EE:FF","ed25519Seed":"\(identity.ed25519Seed.base64EncodedString())","setupCode":"518-08-582","setupID":"7OSX"}
            """.utf8))
        #expect(partial.configurationNumber == 1)
        #expect(partial.stateNumber == 1)
        #expect(partial.category == HAPAccessoryCategory.bridge)
        #expect(partial.name == "SwiftNVR")
    }
}
