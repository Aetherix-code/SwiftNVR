import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("HKSV fragmented MP4 helpers")
struct HKSVFMP4Tests {
    @Test("prft box matches the guide's 32-byte layout")
    func prftBox() {
        let start = Date(timeIntervalSince1970: 1_768_501_805.321)
        let ntp = HKSVFMP4.ntpTimestamp(from: start)
        let box = HKSVFMP4.prftBox(referenceTrackID: 1, startDate: start, mediaTime: 1000)

        let expected = hexData("""
            00000020 70726674
            01 000018
            00000001
            ED13B0AD522D1000
            00000000000003E8
            """)
        #expect(box == expected)
        #expect(box.count == 32)

        // Inspect fields explicitly.
        let bytes = [UInt8](box)
        #expect(bytes[0..<4] == [0x00, 0x00, 0x00, 0x20])
        #expect(Array(bytes[4..<8]) == Array("prft".utf8))
        #expect(bytes[8] == 1)
        #expect(Array(bytes[9..<12]) == [0x00, 0x00, 0x18])
        #expect(Array(bytes[12..<16]) == [0x00, 0x00, 0x00, 0x01])
        #expect(Array(bytes[16..<24]) == Array(hexData("ED13B0AD522D1000")))
        #expect(Array(bytes[24..<32]) == [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03, 0xE8])

        // Direct NTP overload produces the same bytes.
        #expect(HKSVFMP4.prftBox(referenceTrackID: 1, ntpTimestamp: ntp, mediaTime: 1000) == box)

        // The box parses as a single 32-byte prft box.
        let boxes = HKSVFMP4.parseBoxes(in: box)
        #expect(boxes.count == 1)
        #expect(boxes.first?.type == "prft")
        #expect(boxes.first?.size == 32)
        #expect(boxes.first?.payloadSize == 24)
    }

    @Test("NTP timestamp conversion uses the 1900 epoch with a 32-bit fraction")
    func ntpTimestamps() {
        #expect(HKSVFMP4.ntpTimestamp(from: Date(timeIntervalSince1970: 0)) == 0x83AA_7E80_0000_0000)
        #expect(HKSVFMP4.ntpTimestamp(from: Date(timeIntervalSince1970: 0.5)) == 0x83AA_7E80_8000_0000)
        #expect(HKSVFMP4.date(fromNTPTimestamp: 0x83AA_7E80_0000_0000) == Date(timeIntervalSince1970: 0))
        #expect(HKSVFMP4.date(fromNTPTimestamp: 0x83AA_7E80_8000_0000) == Date(timeIntervalSince1970: 0.5))

        let date = Date(timeIntervalSince1970: 1_768_501_805.321)
        let roundTripped = HKSVFMP4.date(fromNTPTimestamp: HKSVFMP4.ntpTimestamp(from: date))
        #expect(abs(roundTripped.timeIntervalSince1970 - date.timeIntervalSince1970) < 0.000_001)

        // Upper 32 bits are seconds since 1900: 2026-01-15T18:30:05Z is 0xED13B0AD.
        #expect(HKSVFMP4.ntpTimestamp(from: date) >> 32 == 0xED13_B0AD)
    }

    @Test("box parser walks top-level boxes, containers and 64-bit sizes")
    func boxParsing() {
        let ftyp = HKSVFMP4.box(type: "ftyp", payload: Data("isom0000".utf8))
        let mvhd = HKSVFMP4.fullBox(type: "mvhd", version: 0, flags: 0, payload: Data([0, 0, 0, 0]))
        let trakPayload = HKSVFMP4.box(type: "tkhd", payload: Data([1, 2, 3, 4]))
        let trak = HKSVFMP4.box(type: "trak", payload: trakPayload)
        let moov = HKSVFMP4.box(type: "moov", payload: mvhd + trak)
        let initialization = ftyp + moov

        let topLevel = HKSVFMP4.parseBoxes(in: initialization)
        #expect(topLevel.map(\.type) == ["ftyp", "moov"])
        #expect(topLevel[0].offset == 0)
        #expect(topLevel[0].size == ftyp.count)
        #expect(topLevel[1].offset == ftyp.count)
        #expect(topLevel[1].size == moov.count)
        #expect(topLevel[0].payloadRange == 8..<ftyp.count)
        #expect(topLevel[1].isContainer)
        #expect(HKSVFMP4.isInitializationSegment(initialization))
        #expect(!HKSVFMP4.isMediaFragment(initialization))
        #expect(!HKSVFMP4.hasProducerReferenceTime(initialization))

        // Container children are parsed from the parent's payload range.
        let moovChildren = HKSVFMP4.childBoxes(of: topLevel[1], in: initialization)
        #expect(moovChildren.map(\.type) == ["mvhd", "trak"])
        #expect(moovChildren[0].offset == topLevel[1].offset + 8)
        #expect(moovChildren[0].size == 16)
        let trakChildren = HKSVFMP4.childBoxes(of: moovChildren[1], in: initialization)
        #expect(trakChildren.map(\.type) == ["tkhd"])
        #expect(trakChildren[0].payloadSize == 4)
        // Non-container boxes have no children.
        #expect(HKSVFMP4.childBoxes(of: moovChildren[0], in: initialization).isEmpty)

        // Fragment: prft + moof( mfhd, traf( tfhd ) ) + mdat.
        let prft = HKSVFMP4.prftBox(referenceTrackID: 2, ntpTimestamp: 0xED13_B0AD_522D_1000, mediaTime: 900)
        let mfhd = HKSVFMP4.fullBox(type: "mfhd", payload: Data([0, 0, 0, 1]))
        let tfhd = HKSVFMP4.fullBox(type: "tfhd", payload: Data([0, 0, 0, 2]))
        let traf = HKSVFMP4.box(type: "traf", payload: tfhd)
        let moof = HKSVFMP4.box(type: "moof", payload: mfhd + traf)
        let mdat = HKSVFMP4.box(type: "mdat", payload: Data(repeating: 0xAB, count: 100))
        let fragment = prft + moof + mdat

        let fragmentBoxes = HKSVFMP4.parseBoxes(in: fragment)
        #expect(fragmentBoxes.map(\.type) == ["prft", "moof", "mdat"])
        #expect(fragmentBoxes[0].size == 32)
        #expect(HKSVFMP4.isMediaFragment(fragment))
        #expect(HKSVFMP4.hasProducerReferenceTime(fragment))
        #expect(!HKSVFMP4.isInitializationSegment(fragment))
        let moofIndex = fragmentBoxes[1]
        #expect(HKSVFMP4.childBoxes(of: moofIndex, in: fragment).map(\.type) == ["mfhd", "traf"])
        let trafBox = HKSVFMP4.childBoxes(of: moofIndex, in: fragment)[1]
        #expect(HKSVFMP4.childBoxes(of: trafBox, in: fragment).map(\.type) == ["tfhd"])
        #expect(fragmentBoxes[2].payloadSize == 100)

        // A fragment without prft is recognized as a fragment but lacks the required box.
        let noPrft = moof + mdat
        #expect(HKSVFMP4.isMediaFragment(noPrft))
        #expect(!HKSVFMP4.hasProducerReferenceTime(noPrft))

        // 64-bit largesize box: size32 = 1, type, 64-bit size, payload.
        var largeBox = Data([0x00, 0x00, 0x00, 0x01])
        largeBox.append(Data("mdat".utf8))
        largeBox.append(Data([0, 0, 0, 0, 0, 0, 0, 24])) // 16-byte header + 8 payload bytes
        largeBox.append(Data(repeating: 0x11, count: 8))
        let largeParsed = HKSVFMP4.parseBoxes(in: largeBox)
        #expect(largeParsed.count == 1)
        #expect(largeParsed[0].type == "mdat")
        #expect(largeParsed[0].size == 24)
        #expect(largeParsed[0].headerSize == 16)
        #expect(largeParsed[0].payloadSize == 8)
        #expect(largeParsed[0].payloadRange == 16..<24)

        // size 0 means "extends to the end of the buffer".
        var toEnd = Data([0x00, 0x00, 0x00, 0x00])
        toEnd.append(Data("free".utf8))
        toEnd.append(Data(repeating: 0x22, count: 12))
        let toEndParsed = HKSVFMP4.parseBoxes(in: toEnd)
        #expect(toEndParsed.count == 1)
        #expect(toEndParsed[0].size == 20)
        #expect(toEndParsed[0].headerSize == 8)
        #expect(toEndParsed[0].payloadSize == 12)

        // Truncated boxes stop parsing without producing a bogus box.
        let truncated = Data([0x00, 0x00, 0x00, 0x20, 0x6D, 0x64, 0x61, 0x74, 0x01, 0x02])
        #expect(HKSVFMP4.parseBoxes(in: truncated).isEmpty)
        #expect(HKSVFMP4.parseBoxes(in: ftyp + truncated).map(\.type) == ["ftyp"])
        #expect(HKSVFMP4.parseBoxes(in: Data([0x00, 0x00, 0x00])).isEmpty)
        #expect(HKSVFMP4.parseBoxes(in: Data()).isEmpty)
    }

    @Test("fullBox prefixes version and 24-bit flags")
    func fullBoxEncoding() {
        let mfhd = HKSVFMP4.fullBox(type: "mfhd", version: 0, flags: 0, payload: Data([0, 0, 0, 1]))
        #expect(mfhd == hexData("00000010 6D666864 00 000000 00000001"))
        let flagged = HKSVFMP4.fullBox(type: "prft", version: 1, flags: 0xABCDEF, payload: Data())
        #expect(flagged == hexData("0000000C 70726674 01 ABCDEF"))
        // Box type padding and size calculation.
        let box = HKSVFMP4.box(type: "abcd", payload: Data([9, 8, 7]))
        #expect(box == hexData("0000000B 61626364 090807"))
    }
}
