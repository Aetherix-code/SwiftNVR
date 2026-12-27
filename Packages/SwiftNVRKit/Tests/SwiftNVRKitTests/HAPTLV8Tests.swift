import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("HAP TLV8")
struct HAPTLV8Tests {
    private func hex(_ string: String) -> Data {
        let cleaned = string.replacingOccurrences(of: " ", with: "")
        var data = Data()
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            data.append(UInt8(cleaned[index..<next], radix: 16)!)
            index = next
        }
        return data
    }

    @Test("encodes and decodes simple items in order, including empty values")
    func roundTrip() throws {
        let tlv = TLV8([
            TLV8.Item(type: 0x06, value: Data([2])),
            TLV8.Item(type: 0x03, value: Data([0xAA, 0xBB, 0xCC])),
            TLV8.Item(type: 0xFF, value: Data()),
            TLV8.Item(type: 0x01, string: "Pair-Setup"),
        ])
        let encoded = tlv.encoded
        #expect(encoded.prefix(2) == Data([0x06, 0x01]))
        let decoded = try TLV8(data: encoded)
        #expect(decoded == tlv)
        #expect(decoded.byte(ofType: 0x06) == 2)
        #expect(decoded.value(ofType: 0x03) == Data([0xAA, 0xBB, 0xCC]))
        #expect(decoded.contains(type: 0xFF))
        #expect(decoded.string(ofType: 0x01) == "Pair-Setup")
    }

    @Test("fragments values over 255 bytes and reassembles them")
    func fragmentation() throws {
        let value = Data((0..<600).map { UInt8($0 & 0xFF) })
        let encoded = TLV8([TLV8.Item(type: 0x03, value: value)]).encoded
        // 255 + 255 + 90 plus three 2-byte headers.
        #expect(encoded.count == 600 + 6)
        #expect(Array(encoded.prefix(2)) == [0x03, 0xFF])
        #expect(Array(encoded[257..<259]) == [0x03, 0xFF])
        #expect(Array(encoded[514..<516]) == [0x03, 90])

        let decoded = try TLV8(data: encoded)
        #expect(decoded.items.count == 1)
        #expect(decoded.value(ofType: 0x03) == value)
    }

    @Test("exact multiples of 255 bytes round trip")
    func exactFragments() throws {
        for length in [255, 510, 765] {
            let value = Data(repeating: 0x5A, count: length)
            let encoded = TLV8([TLV8.Item(type: 0x0C, value: value)]).encoded
            let decoded = try TLV8(data: encoded)
            #expect(decoded.items.count == 1)
            #expect(decoded.value(ofType: 0x0C) == value)
        }
    }

    @Test("a zero-length item ends a 255-byte item and starts a repeated item")
    func repeatedAfterFullFragment() throws {
        let first = Data(repeating: 0x11, count: 255)
        let encoded = TLV8([
            TLV8.Item(type: 0x01, value: first),
            TLV8.Item(type: 0x01, value: Data()),
            TLV8.Item(type: 0x01, value: Data([0x22])),
        ]).encoded
        let decoded = try TLV8(data: encoded)
        #expect(decoded.items.count == 3)
        #expect(decoded.items[0].value == first)
        #expect(decoded.items[1].value.isEmpty)
        #expect(decoded.items[2].value == Data([0x22]))
    }

    @Test("preserves pairing separator lists")
    func separatorList() throws {
        let encoded = TLV8([
            TLV8.Item(type: 0x06, value: Data([2])),
            TLV8.Item(type: 0x01, string: "controller-one"),
            TLV8.Item(type: 0x0B, value: Data([1])),
            TLV8.Item(type: 0xFF, value: Data()),
            TLV8.Item(type: 0x01, string: "controller-two"),
            TLV8.Item(type: 0x0B, value: Data([0])),
        ]).encoded
        let decoded = try TLV8(data: encoded)
        #expect(decoded.values(ofType: 0x01) == [Data("controller-one".utf8), Data("controller-two".utf8)])
        #expect(decoded.items.filter { $0.type == 0xFF }.count == 1)
    }

    @Test("decodes the nested list convention with type-0 delimiters")
    func nestedListDelimiter() throws {
        // 01 01 00 | 00 00 | 01 01 02  (profile list 0, 2)
        let bytes = hex("01 01 00 00 00 01 01 02")
        let decoded = try TLV8(data: bytes)
        #expect(decoded.items.count == 3)
        #expect(decoded.items[0].value == Data([0x00]))
        #expect(decoded.items[1].type == 0x00)
        #expect(decoded.items[1].value.isEmpty)
        #expect(decoded.items[2].value == Data([0x02]))
    }

    @Test("set replaces existing items of the same type")
    func setReplaces() {
        var tlv = TLV8([TLV8.Item(type: 0x06, value: Data([1])), TLV8.Item(type: 0x06, value: Data([9]))])
        tlv.set(0x06, byte: 2)
        #expect(tlv.items.count == 1)
        #expect(tlv.byte(ofType: 0x06) == 2)
        #expect(tlv.byte(ofType: 0x07) == nil)
    }

    @Test("rejects truncated headers and values")
    func truncated() {
        #expect(throws: TLV8Error.truncated) { try TLV8(data: Data([0x06])) }
        #expect(throws: TLV8Error.truncated) { try TLV8(data: Data([0x06, 0x03, 0x01, 0x02])) }
        #expect(throws: TLV8Error.truncated) { try TLV8(data: Data([0x06, 0x01, 0x02, 0x07])) }
    }

    @Test("builds pairing error TLVs")
    func pairingErrors() throws {
        let error = TLV8.pairingError(state: 4, HAPPairingErrorCode.authentication)
        #expect(error == Data([0x06, 0x01, 0x04, 0x07, 0x01, 0x02]))
        let decoded = try TLV8(data: error)
        #expect(decoded.byte(ofType: HAPTLVType.state) == 4)
        #expect(decoded.byte(ofType: HAPTLVType.error) == 2)
    }
}
