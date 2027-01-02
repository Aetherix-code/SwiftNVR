import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("Annex-B start code scan")
struct AnnexBStartCodeScanTests {
    @Test func findsThreeByteStartCodesIncludingAtEdgesAndInSlices() {
        #expect(!MP4NALUnits.containsStartCode(Data()))
        #expect(!MP4NALUnits.containsStartCode(Data([0, 0])))
        #expect(!MP4NALUnits.containsStartCode(Data([0, 0, 0])))
        #expect(!MP4NALUnits.containsStartCode(Data([1, 0, 0, 2])))
        #expect(MP4NALUnits.containsStartCode(Data([0, 0, 1])))
        #expect(MP4NALUnits.containsStartCode(Data([0x65, 0, 0, 1, 0x41])))
        #expect(MP4NALUnits.containsStartCode(Data([0, 0, 0, 1, 0x67])))
        let packet = Data([0xAA, 0xBB, 0, 0, 1, 0x65])
        let slice = packet[2..<packet.count]
        #expect(MP4NALUnits.containsStartCode(slice))
        let plain = Data([0xAA, 0, 0, 0, 1, 0x02, 0, 1])
        #expect(!MP4NALUnits.containsStartCode(plain[0..<4]))
    }
}
