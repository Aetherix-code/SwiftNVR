import CoreMedia
import Foundation

/// HEVC decoder configuration parameter sets (VPS, SPS, PPS) used by the generic fragmented-MP4
/// muxer for `hvc1`/`hev1` tracks. Each value is a raw NAL unit including its 2-byte HEVC NAL
/// unit header, without a start code or length prefix (NAL unit types 32, 33 and 34).
public struct HEVCParameterSets: Sendable, Equatable {
    public let vps: Data
    public let sps: Data
    public let pps: Data

    public init(vps: Data, sps: Data, pps: Data) {
        self.vps = Data(vps)
        self.sps = Data(sps)
        self.pps = Data(pps)
    }

    /// Collects VPS (type 32), SPS (type 33) and PPS (type 34) NAL units from a list of raw
    /// NAL units (for example the `nalUnits` of a camera pipeline `EncodedVideoFrame` or the
    /// parameter sets parsed from an SDP `sprop-parameter-sets-inline`). NAL units are
    /// identified by the 6-bit type in the first byte, `(byte0 >> 1) & 0x3F`; the first
    /// occurrence of each type wins and unrelated NAL units are ignored. Throws
    /// `FragmentedMP4MuxerError.incompleteParameterSets` when any of the three is missing,
    /// mirroring `H264ParameterSets.init(nalUnits:)`.
    public init(nalUnits: [Data]) throws {
        var vps: Data?
        var sps: Data?
        var pps: Data?
        for nal in nalUnits {
            guard let first = nal.first else { continue }
            switch (first >> 1) & 0x3F {
            case 32 where vps == nil: vps = nal
            case 33 where sps == nil: sps = nal
            case 34 where pps == nil: pps = nal
            default: break
            }
        }
        guard let vps, let sps, let pps else {
            throw FragmentedMP4MuxerError.incompleteParameterSets("No HEVC VPS/SPS/PPS NAL units found")
        }
        self.init(vps: vps, sps: sps, pps: pps)
    }

    public init(formatDescription: CMVideoFormatDescription) throws {
        var count = 0
        let countStatus = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            formatDescription,
            parameterSetIndex: 0,
            parameterSetPointerOut: nil,
            parameterSetSizeOut: nil,
            parameterSetCountOut: &count,
            nalUnitHeaderLengthOut: nil
        )
        guard countStatus == noErr, count > 0 else {
            throw FragmentedMP4MuxerError.parameterSetExtractionFailed(countStatus)
        }
        var vps: Data?
        var sps: Data?
        var pps: Data?
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDescription,
                parameterSetIndex: index,
                parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &size,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            )
            guard status == noErr, let pointer, size > 0 else {
                throw FragmentedMP4MuxerError.parameterSetExtractionFailed(status)
            }
            let data = Data(bytes: pointer, count: size)
            guard let first = data.first else { continue }
            switch (first >> 1) & 0x3F {
            case 32: vps = data
            case 33: sps = data
            case 34: pps = data
            default: break
            }
        }
        guard let vps, let sps, let pps else {
            throw FragmentedMP4MuxerError.incompleteParameterSets("HEVC format description has no VPS/SPS/PPS")
        }
        self.init(vps: vps, sps: sps, pps: pps)
    }

    public var isValid: Bool {
        guard let vpsType = vps.first.map({ Int(($0 >> 1) & 0x3F) }), vpsType == 32,
              let spsType = sps.first.map({ Int(($0 >> 1) & 0x3F) }), spsType == 33,
              let ppsType = pps.first.map({ Int(($0 >> 1) & 0x3F) }), ppsType == 34 else {
            return false
        }
        return true
    }

    public var all: [Data] { [vps, sps, pps] }
}
