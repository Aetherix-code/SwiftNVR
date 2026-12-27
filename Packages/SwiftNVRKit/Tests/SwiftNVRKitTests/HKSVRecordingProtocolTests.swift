import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("Classic HKSV recording configuration TLV protocol")
struct HKSVRecordingProtocolTests {
    // MARK: - Helpers

    private func captureError<T>(_ body: () throws -> T) -> HKSVRecordingProtocolError? {
        do {
            _ = try body()
            return nil
        } catch let error as HKSVRecordingProtocolError {
            return error
        } catch {
            return nil
        }
    }

    private func isMalformed(_ error: HKSVRecordingProtocolError?) -> Bool {
        if case .malformedTLV = error { return true }
        return false
    }

    private func isMissing(_ error: HKSVRecordingProtocolError?) -> Bool {
        if case .missingField = error { return true }
        return false
    }

    private func isInvalidLength(_ error: HKSVRecordingProtocolError?) -> Bool {
        if case .invalidFieldLength = error { return true }
        return false
    }

    private func isInvalidValue(_ error: HKSVRecordingProtocolError?) -> Bool {
        if case .invalidValue = error { return true }
        return false
    }

    private func isUnsupportedCodec(_ error: HKSVRecordingProtocolError?) -> Bool {
        if case .unsupportedCodec = error { return true }
        return false
    }

    private func videoBody(
        codec: UInt8 = 0,
        profiles: [UInt8] = [0],
        levels: [UInt8] = [0],
        bitrate: UInt32? = nil,
        iframe: UInt32? = nil,
        attributes: [HKSVVideoAttributes] = [HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30)]
    ) -> Data {
        var parameterItems: [TLV8.Item] = []
        for (index, profile) in profiles.enumerated() {
            if index > 0 { parameterItems.append(TLV8.Item(type: 0x00)) }
            parameterItems.append(TLV8.Item(type: 0x01, byte: profile))
        }
        for (index, level) in levels.enumerated() {
            if index > 0 { parameterItems.append(TLV8.Item(type: 0x00)) }
            parameterItems.append(TLV8.Item(type: 0x02, byte: level))
        }
        if let bitrate {
            var little = bitrate.littleEndian
            parameterItems.append(TLV8.Item(type: 0x03, value: withUnsafeBytes(of: &little) { Data($0) }))
        }
        if let iframe {
            var little = iframe.littleEndian
            parameterItems.append(TLV8.Item(type: 0x04, value: withUnsafeBytes(of: &little) { Data($0) }))
        }
        var items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, byte: codec),
            TLV8.Item(type: 0x02, value: TLV8(parameterItems).encoded),
        ]
        for (index, attribute) in attributes.enumerated() {
            if index > 0 { items.append(TLV8.Item(type: 0x00)) }
            items.append(TLV8.Item(type: 0x03, value: attribute.encoded))
        }
        return TLV8(items).encoded
    }

    private func audioBody(
        codec: UInt8 = 0,
        channels: UInt8 = 1,
        bitrateMode: UInt8 = 0,
        sampleRates: [UInt8] = [1],
        maxBitrate: UInt32? = nil
    ) -> Data {
        var parameterItems: [TLV8.Item] = [
            TLV8.Item(type: 0x01, byte: channels),
            TLV8.Item(type: 0x02, byte: bitrateMode),
        ]
        for (index, rate) in sampleRates.enumerated() {
            if index > 0 { parameterItems.append(TLV8.Item(type: 0x00)) }
            parameterItems.append(TLV8.Item(type: 0x03, byte: rate))
        }
        if let maxBitrate {
            var little = maxBitrate.littleEndian
            parameterItems.append(TLV8.Item(type: 0x04, value: withUnsafeBytes(of: &little) { Data($0) }))
        }
        return TLV8([
            TLV8.Item(type: 0x01, byte: codec),
            TLV8.Item(type: 0x02, value: TLV8(parameterItems).encoded),
        ]).encoded
    }

    private func selectedBody(
        recording: Data = HKSVCameraRecordingConfiguration.default().encoded,
        video: Data = HKSVVideoRecordingConfiguration(
            codecType: .h264,
            profiles: [0],
            levels: [0],
            bitrateKbps: 2000,
            iframeIntervalMs: 4000,
            attributes: [HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30)]
        ).encodeSelected(),
        audio: Data = HKSVAudioRecordingConfiguration(
            codecType: .aacLC,
            channels: 1,
            bitrateMode: .variable,
            sampleRates: [.khz16],
            maxAudioBitrateKbps: 64
        ).encodeSelected()
    ) -> Data {
        TLV8([
            TLV8.Item(type: 0x01, value: recording),
            TLV8.Item(type: 0x02, value: video),
            TLV8.Item(type: 0x03, value: audio),
        ]).encoded
    }

    // MARK: - Supported general configuration

    @Test("supported camera recording configuration matches the reference wire layout and round-trips")
    func supportedGeneralLayoutRoundTrip() throws {
        let data = HKSVRecordingCapabilities.supportedCameraRecordingConfiguration()
        #expect(data == hexData("""
            01 04 A0 0F 00 00
            02 08 01 00 00 00 00 00 00 00
            03 0B 01 01 00 02 06 01 04 A0 0F 00 00
            """))

        let decoded = try HKSVCameraRecordingConfiguration.decode(data)
        #expect(decoded == .default())
        #expect(decoded.prebufferLengthMs == 4000)
        #expect(decoded.eventTriggerOptions == 0x01)
        #expect(decoded.mediaContainers == [
            HKSVMediaContainerConfiguration(containerType: 0, fragmentLengthMs: 4000),
        ])
        #expect(try HKSVCameraRecordingConfiguration(tlv: data).encoded == data)

        // Custom values and an explicit event trigger bitmask.
        let custom = HKSVCameraRecordingConfiguration(
            prebufferLengthMs: 6000,
            eventTriggerOptions: 0x03,
            mediaContainers: [
                HKSVMediaContainerConfiguration(containerType: 0, fragmentLengthMs: 4000),
                HKSVMediaContainerConfiguration(containerType: 0, fragmentLengthMs: 2000),
            ]
        )
        let customEncoded = custom.encoded
        let outer = try TLV8(data: customEncoded)
        #expect(outer.items.map(\.type) == [0x01, 0x02, 0x03, 0x00, 0x03])
        #expect(outer.items[0].value == hexData("70 17 00 00"))
        #expect(outer.items[1].value == hexData("03 00 00 00 00 00 00 00"))
        #expect(try HKSVCameraRecordingConfiguration.decode(customEncoded) == custom)
    }

    @Test("media container and video attributes encode and decode their nested TLVs")
    func mediaContainerAndAttributes() throws {
        let container = HKSVMediaContainerConfiguration(containerType: 0, fragmentLengthMs: 4000)
        #expect(container.encoded == hexData("01 01 00 02 06 01 04 A0 0F 00 00"))
        #expect(container.encode() == container.encoded)
        #expect(try HKSVMediaContainerConfiguration.decode(container.encoded) == container)

        let attribute = HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30)
        #expect(attribute.encoded == hexData("01 02 80 07 02 02 38 04 03 01 1E"))
        #expect(attribute.encode() == attribute.encoded)
        #expect(try HKSVVideoAttributes.decode(attribute.encoded) == attribute)

        let small = HKSVVideoAttributes(width: 320, height: 240, frameRate: 15)
        #expect(try HKSVVideoAttributes(tlv: small.encoded) == small)
    }

    // MARK: - Supported video configuration

    @Test("supported video recording configuration encodes profile/level lists and separate attribute TLVs")
    func supportedVideoLayoutRoundTrip() throws {
        let data = HKSVRecordingCapabilities.supportedVideoRecordingConfiguration()
        let outer = try TLV8(data: data)
        #expect(outer.items.map(\.type) == [0x01])
        #expect(outer.items[0].value.count > 100)

        let codecTLV = try TLV8(data: outer.items[0].value)
        #expect(codecTLV.items.map(\.type) == [0x01, 0x02, 0x03, 0x00, 0x03, 0x00, 0x03, 0x00, 0x03, 0x00, 0x03])
        #expect(codecTLV.byte(ofType: 0x01) == 0)

        let parametersData = try #require(codecTLV.value(ofType: 0x02))
        #expect(parametersData == hexData("""
            01 01 00 00 00 01 01 01 00 00 01 01 02
            02 01 00 00 00 02 01 01 00 00 02 01 02
            """))
        let parameters = try TLV8(data: parametersData)
        #expect(parameters.items.map(\.type) == [0x01, 0x00, 0x01, 0x00, 0x01, 0x02, 0x00, 0x02, 0x00, 0x02])
        #expect(parameters.values(ofType: 0x01) == [Data([0]), Data([1]), Data([2])])
        #expect(parameters.values(ofType: 0x02) == [Data([0]), Data([1]), Data([2])])

        let attributeTLVs = codecTLV.items.filter { $0.type == 0x03 }.map(\.value)
        #expect(attributeTLVs.count == 5)
        #expect(attributeTLVs[0] == HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30).encoded)
        #expect(attributeTLVs[1] == HKSVVideoAttributes(width: 1280, height: 720, frameRate: 30).encoded)
        #expect(attributeTLVs[2] == HKSVVideoAttributes(width: 640, height: 360, frameRate: 30).encoded)
        #expect(attributeTLVs[3] == HKSVVideoAttributes(width: 640, height: 360, frameRate: 15).encoded)
        #expect(attributeTLVs[4] == HKSVVideoAttributes(width: 320, height: 240, frameRate: 15).encoded)
        #expect(codecTLV.items.filter { $0.type == 0x00 }.allSatisfy { $0.value.isEmpty })
        #expect(codecTLV.items.filter { $0.type == 0x00 }.count == 4)

        let decodedList = try HKSVVideoRecordingConfiguration.decodeSupportedList(data)
        #expect(decodedList.count == 1)
        let decoded = try #require(decodedList.first)
        #expect(decoded.codecType == .h264)
        #expect(decoded.profiles == [0, 1, 2])
        #expect(decoded.levels == [0, 1, 2])
        #expect(decoded.bitrateKbps == nil)
        #expect(decoded.iframeIntervalMs == nil)
        #expect(decoded.attributes == HKSVRecordingCapabilities.defaultResolutions)

        // Re-encoding the decoded single configuration reproduces the characteristic value.
        #expect(HKSVVideoRecordingConfiguration.encodeSupportedList(decodedList) == data)
    }

    @Test("supported video list handles multiple codecs with top-level separators")
    func supportedVideoMultipleCodecs() throws {
        let h264 = HKSVVideoRecordingConfiguration(
            codecType: .h264,
            profiles: [0, 1],
            levels: [0, 1],
            attributes: [
                HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30),
                HKSVVideoAttributes(width: 1280, height: 720, frameRate: 30),
            ]
        )
        let hevc = HKSVVideoRecordingConfiguration(
            codecType: .hevc,
            profiles: [0, 1, 2],
            levels: [0, 1, 2],
            attributes: [
                HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 60),
                HKSVVideoAttributes(width: 1280, height: 720, frameRate: 60),
            ]
        )

        let encoded = HKSVVideoRecordingConfiguration.encodeSupportedList([h264, hevc])
        let outer = try TLV8(data: encoded)
        #expect(outer.items.map(\.type) == [0x01, 0x00, 0x01])
        #expect(outer.items[1].value.isEmpty)

        let decoded = try HKSVVideoRecordingConfiguration.decodeSupportedList(encoded)
        #expect(decoded == [h264, hevc])
        #expect(decoded[1].codecType == .hevc)
        #expect(decoded[1].attributes[0].frameRate == 60)
    }

    @Test("long supported video lists fragment over 255 bytes and reassemble")
    func supportedVideoFragmentation() throws {
        var resolutions: [HKSVVideoAttributes] = []
        for index in 0..<20 {
            let width = UInt16(320 + index * 80)
            let height = UInt16(240 + index * 45)
            let frameRate: UInt8 = index.isMultiple(of: 2) ? 30 : 15
            resolutions.append(HKSVVideoAttributes(width: width, height: height, frameRate: frameRate))
        }
        let data = HKSVRecordingCapabilities.supportedVideoRecordingConfiguration(resolutions: resolutions)
        #expect(data.count > 255)
        #expect(Array(data.prefix(2)) == [0x01, 0xFF])

        let decoded = try HKSVVideoRecordingConfiguration.decodeSupportedList(data)
        #expect(decoded.count == 1)
        #expect(decoded[0].attributes == resolutions)
    }

    // MARK: - Supported audio configuration

    @Test("supported audio recording configuration matches the reference wire layout and round-trips")
    func supportedAudioLayoutRoundTrip() throws {
        let data = HKSVRecordingCapabilities.supportedAudioRecordingConfiguration()
        #expect(data == hexData("""
            01 0E 01 01 00 02 09 01 01 01 02 01 00 03 01 01
            """))

        let decodedList = try HKSVAudioRecordingConfiguration.decodeSupportedList(data)
        #expect(decodedList == [HKSVRecordingCapabilities.defaultAudioConfiguration])
        let decoded = try #require(decodedList.first)
        #expect(decoded.codecType == .aacLC)
        #expect(decoded.channels == 1)
        #expect(decoded.bitrateMode == .variable)
        #expect(decoded.sampleRates == [.khz16])
        #expect(decoded.maxAudioBitrateKbps == nil)

        let multiRate = HKSVAudioRecordingConfiguration(
            codecType: .aacLC,
            channels: 2,
            bitrateMode: .constant,
            sampleRates: [.khz16, .khz48]
        )
        let body = multiRate.encodeSupported()
        let tlv = try TLV8(data: body)
        #expect(tlv.byte(ofType: 0x01) == 0)
        let parameters = try TLV8(data: try #require(tlv.value(ofType: 0x02)))
        #expect(parameters.items.map(\.type) == [0x01, 0x02, 0x03, 0x00, 0x03])
        #expect(parameters.items.map(\.value) == [
            Data([2]), Data([1]), Data([1]), Data(), Data([5]),
        ])
        #expect(try HKSVAudioRecordingConfiguration.decodeSupported(body) == multiRate)
    }

    @Test("supported audio list decodes multiple codecs with separators")
    func supportedAudioMultipleCodecs() throws {
        let aac = HKSVRecordingCapabilities.defaultAudioConfiguration
        let eld = HKSVAudioRecordingConfiguration(
            codecType: .aacELD,
            channels: 2,
            bitrateMode: .constant,
            sampleRates: [.khz16, .khz24, .khz48]
        )
        let encoded = HKSVAudioRecordingConfiguration.encodeSupportedList([aac, eld])
        let outer = try TLV8(data: encoded)
        #expect(outer.items.map(\.type) == [0x01, 0x00, 0x01])
        #expect(outer.items[1].value.isEmpty)

        let decoded = try HKSVAudioRecordingConfiguration.decodeSupportedList(encoded)
        #expect(decoded == [aac, eld])
        #expect(decoded[1].codecType == .aacELD)
        #expect(decoded[1].sampleRates == [.khz16, .khz24, .khz48])
    }

    // MARK: - Selected configuration

    @Test("selected configuration decodes the 1080p30 2000 kbps / AAC-LC 16 kHz 64 kbps payload")
    func selectedDecode1080p() throws {
        let data = hexData("""
            01 1D
              01 04 A0 0F 00 00
              02 08 01 00 00 00 00 00 00 00
              03 0B 01 01 00 02 06 01 04 A0 0F 00 00
            02 24
              01 01 00
              02 12 01 01 00 02 01 00 03 04 D0 07 00 00 04 04 A0 0F 00 00
              03 0B 01 02 80 07 02 02 38 04 03 01 1E
            03 14
              01 01 00
              02 0F 01 01 01 02 01 00 03 01 01 04 04 40 00 00 00
            """)

        let selected = try HKSVSelectedRecordingConfiguration(tlv: data)
        #expect(selected.recording == .default())
        #expect(selected.video.codecType == .h264)
        #expect(selected.video.profiles == [0])
        #expect(selected.video.levels == [0])
        #expect(selected.video.bitrateKbps == 2000)
        #expect(selected.video.iframeIntervalMs == 4000)
        #expect(selected.video.attributes == [HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30)])
        #expect(selected.audio == HKSVAudioRecordingConfiguration(
            codecType: .aacLC,
            channels: 1,
            bitrateMode: .variable,
            sampleRates: [.khz16],
            maxAudioBitrateKbps: 64
        ))

        #expect(selected.videoWidth == 1920)
        #expect(selected.videoHeight == 1080)
        #expect(selected.videoFrameRate == 30)
        #expect(selected.videoBitrateBps == 2_000_000)
        #expect(selected.keyFrameIntervalMs == 4000)
        #expect(selected.audioSampleRateHz == 16_000)
        #expect(selected.audioChannels == 1)
        #expect(selected.audioMaxBitrateBps == 64_000)
        #expect(selected.prebufferLengthMs == 4000)
        #expect(selected.fragmentLengthMs == 4000)

        #expect(selected.encoded == data)
    }

    @Test("selected configuration decodes 720p30 and other negotiated rates")
    func selectedDecode720p() throws {
        let data = hexData("""
            01 1D
              01 04 70 17 00 00
              02 08 03 00 00 00 00 00 00 00
              03 0B 01 01 00 02 06 01 04 D0 07 00 00
            02 24
              01 01 00
              02 12 01 01 01 02 01 01 03 04 E8 03 00 00 04 04 D0 07 00 00
              03 0B 01 02 00 05 02 02 D0 02 03 01 1E
            03 14
              01 01 00
              02 0F 01 01 02 02 01 01 03 01 05 04 04 80 00 00 00
            """)

        let selected = try HKSVSelectedRecordingConfiguration(tlv: data)
        #expect(selected.recording.prebufferLengthMs == 6000)
        #expect(selected.recording.eventTriggerOptions == 0x03)
        #expect(selected.recording.mediaContainers == [
            HKSVMediaContainerConfiguration(containerType: 0, fragmentLengthMs: 2000),
        ])
        #expect(selected.video.profiles == [1])
        #expect(selected.video.levels == [1])
        #expect(selected.video.bitrateKbps == 1000)
        #expect(selected.video.iframeIntervalMs == 2000)
        #expect(selected.audio.codecType == .aacLC)
        #expect(selected.audio.channels == 2)
        #expect(selected.audio.bitrateMode == .constant)
        #expect(selected.audio.sampleRates == [.khz48])
        #expect(selected.audio.maxAudioBitrateKbps == 128)

        #expect(selected.videoWidth == 1280)
        #expect(selected.videoHeight == 720)
        #expect(selected.videoFrameRate == 30)
        #expect(selected.videoBitrateBps == 1_000_000)
        #expect(selected.keyFrameIntervalMs == 2000)
        #expect(selected.audioSampleRateHz == 48_000)
        #expect(selected.audioChannels == 2)
        #expect(selected.audioMaxBitrateBps == 128_000)
        #expect(selected.prebufferLengthMs == 6000)
        #expect(selected.fragmentLengthMs == 2000)

        #expect(selected.encoded == data)
    }

    @Test("selected configuration encode/decode round-trips for varied resolutions and audio")
    func selectedRoundTrip() throws {
        let configurations: [(HKSVVideoAttributes, HKSVVideoCodecType, UInt32, UInt32, HKSVAudioSampleRate)] = [
            (HKSVVideoAttributes(width: 640, height: 360, frameRate: 15), .h264, 300, 4000, .khz8),
            (HKSVVideoAttributes(width: 640, height: 360, frameRate: 30), .h264, 600, 2000, .khz16),
            (HKSVVideoAttributes(width: 1280, height: 720, frameRate: 30), .h264, 1500, 4000, .khz24),
            (HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30), .h264, 2000, 4000, .khz32),
            (HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 60), .hevc, 4000, 4000, .khz44_1),
            (HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30), .hevc, 2500, 8000, .khz48),
        ]

        for entry in configurations {
            let (attributes, codec, bitrate, iframe, sampleRate) = entry
            let selected = HKSVSelectedRecordingConfiguration(
                recording: .default(prebufferMs: 5000, fragmentMs: 2000),
                video: HKSVVideoRecordingConfiguration(
                    codecType: codec,
                    profiles: [2],
                    levels: [2],
                    bitrateKbps: bitrate,
                    iframeIntervalMs: iframe,
                    attributes: [attributes]
                ),
                audio: HKSVAudioRecordingConfiguration(
                    codecType: .aacLC,
                    channels: 1,
                    bitrateMode: .variable,
                    sampleRates: [sampleRate],
                    maxAudioBitrateKbps: 64
                )
            )
            let encoded = selected.encoded
            let decoded = try HKSVSelectedRecordingConfiguration(tlv: encoded)
            #expect(decoded == selected)
            #expect(decoded.encoded == encoded)
            #expect(decoded.videoWidth == Int(attributes.width))
            #expect(decoded.videoHeight == Int(attributes.height))
            #expect(decoded.videoFrameRate == Int(attributes.frameRate))
            #expect(decoded.videoBitrateBps == Int(bitrate) * 1000)
            #expect(decoded.keyFrameIntervalMs == Int(iframe))
            #expect(decoded.audioSampleRateHz == sampleRate.hertz)
            #expect(decoded.audioChannels == 1)
            #expect(decoded.audioMaxBitrateBps == 64_000)
            #expect(decoded.prebufferLengthMs == 5000)
            #expect(decoded.fragmentLengthMs == 2000)
        }
    }

    @Test("selected convenience properties apply defaults for absent optional fields")
    func selectedConvenienceDefaults() throws {
        let selected = HKSVSelectedRecordingConfiguration(
            recording: .default(),
            video: HKSVVideoRecordingConfiguration(
                codecType: .h264,
                profiles: [0],
                levels: [0],
                bitrateKbps: nil,
                iframeIntervalMs: nil,
                attributes: [HKSVVideoAttributes(width: 640, height: 360, frameRate: 15)]
            ),
            audio: HKSVAudioRecordingConfiguration(
                codecType: .aacLC,
                channels: 1,
                bitrateMode: .variable,
                sampleRates: [.khz16],
                maxAudioBitrateKbps: nil
            )
        )

        #expect(selected.videoWidth == 640)
        #expect(selected.videoHeight == 360)
        #expect(selected.videoFrameRate == 15)
        #expect(selected.videoBitrateBps == 2_000_000)
        #expect(selected.keyFrameIntervalMs == 4000)
        #expect(selected.audioSampleRateHz == 16_000)
        #expect(selected.audioChannels == 1)
        #expect(selected.audioMaxBitrateBps == 64_000)
        #expect(selected.prebufferLengthMs == 4000)
        #expect(selected.fragmentLengthMs == 4000)

        let decoded = try HKSVSelectedRecordingConfiguration(tlv: selected.encoded)
        #expect(decoded.video.bitrateKbps == 2000)
        #expect(decoded.video.iframeIntervalMs == 4000)
        #expect(decoded.audio.maxAudioBitrateKbps == 64)
    }

    // MARK: - Enumerations

    @Test("audio sample rate raw values and hertz conversions match the specification")
    func sampleRateConversions() {
        #expect(HKSVAudioSampleRate.allCases.map(\.rawValue) == [0, 1, 2, 3, 4, 5])
        #expect(HKSVAudioSampleRate.allCases.map(\.hertz) == [8000, 16_000, 24_000, 32_000, 44_100, 48_000])
        #expect(HKSVAudioSampleRate.khz8.rawValue == 0)
        #expect(HKSVAudioSampleRate.khz16.rawValue == 1)
        #expect(HKSVAudioSampleRate.khz24.rawValue == 2)
        #expect(HKSVAudioSampleRate.khz32.rawValue == 3)
        #expect(HKSVAudioSampleRate.khz44_1.rawValue == 4)
        #expect(HKSVAudioSampleRate.khz48.rawValue == 5)

        for rate in HKSVAudioSampleRate.allCases {
            #expect(HKSVAudioSampleRate(hertz: rate.hertz) == rate)
            #expect(rate.hertz == Int(rate.hertz))
        }
        #expect(HKSVAudioSampleRate(hertz: 12_000) == nil)
        #expect(HKSVAudioSampleRate(hertz: 0) == nil)

        #expect(HKSVVideoCodecType.h264.rawValue == 0)
        #expect(HKSVVideoCodecType.hevc.rawValue == 1)
        #expect(HKSVAudioCodecType.aacLC.rawValue == 0)
        #expect(HKSVAudioCodecType.aacELD.rawValue == 1)
        #expect(HKSVAudioBitrateMode.variable.rawValue == 0)
        #expect(HKSVAudioBitrateMode.constant.rawValue == 1)
    }

    // MARK: - Capability defaults

    @Test("default capabilities advertise 1080p H.264 profiles/levels and AAC-LC 16 kHz mono")
    func defaultCapabilities() throws {
        #expect(HKSVRecordingCapabilities.defaultResolutions.map(\.width) == [1920, 1280, 640, 640, 320])
        #expect(HKSVRecordingCapabilities.defaultResolutions.map(\.height) == [1080, 720, 360, 360, 240])
        #expect(HKSVRecordingCapabilities.defaultResolutions.map(\.frameRate) == [30, 30, 30, 15, 15])
        #expect(HKSVRecordingCapabilities.defaultResolutions.contains(HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30)))
        #expect(HKSVRecordingCapabilities.defaultResolutions.contains(HKSVVideoAttributes(width: 1280, height: 720, frameRate: 30)))

        let general = try HKSVCameraRecordingConfiguration.decode(
            HKSVRecordingCapabilities.supportedCameraRecordingConfiguration()
        )
        #expect(general.prebufferLengthMs == 4000)
        #expect(general.eventTriggerOptions == 0x01)
        #expect(general.mediaContainers.first?.containerType == 0)
        #expect(general.mediaContainers.first?.fragmentLengthMs == 4000)

        let videoList = try HKSVVideoRecordingConfiguration.decodeSupportedList(
            HKSVRecordingCapabilities.supportedVideoRecordingConfiguration()
        )
        #expect(videoList.count == 1)
        #expect(videoList[0].codecType == .h264)
        #expect(videoList[0].codecType.rawValue == 0)
        #expect(videoList[0].profiles == [0, 1, 2])
        #expect(videoList[0].levels == [0, 1, 2])
        #expect(videoList[0].attributes == HKSVRecordingCapabilities.defaultResolutions)

        let audioList = try HKSVAudioRecordingConfiguration.decodeSupportedList(
            HKSVRecordingCapabilities.supportedAudioRecordingConfiguration()
        )
        #expect(audioList.count == 1)
        #expect(audioList[0] == HKSVRecordingCapabilities.defaultAudioConfiguration)
        #expect(audioList[0].codecType == .aacLC)
        #expect(audioList[0].channels == 1)
        #expect(audioList[0].bitrateMode == .variable)
        #expect(audioList[0].sampleRates == [.khz16])

        // Explicit event trigger bitmask and custom fragment/prebuffer lengths.
        let custom = try HKSVCameraRecordingConfiguration.decode(
            HKSVRecordingCapabilities.supportedCameraRecordingConfiguration(
                prebufferMs: 5000,
                eventTriggerOptions: 0x03,
                fragmentMs: 2000
            )
        )
        #expect(custom.prebufferLengthMs == 5000)
        #expect(custom.eventTriggerOptions == 0x03)
        #expect(custom.mediaContainers.first?.fragmentLengthMs == 2000)
    }

    // MARK: - Errors

    @Test("truncated TLV data throws malformedTLV")
    func truncatedTLV() {
        let truncated = Data([0x01, 0x04, 0x00])
        #expect(isMalformed(captureError { try HKSVCameraRecordingConfiguration.decode(truncated) }))
        #expect(isMalformed(captureError { try HKSVVideoRecordingConfiguration.decodeSupportedList(truncated) }))
        #expect(isMalformed(captureError { try HKSVAudioRecordingConfiguration.decodeSupportedList(truncated) }))
        #expect(isMalformed(captureError { try HKSVSelectedRecordingConfiguration(tlv: truncated) }))
        #expect(isMalformed(captureError { try HKSVMediaContainerConfiguration.decode(Data([0x01, 0x03, 0x00])) }))
        #expect(isMalformed(captureError { try HKSVVideoAttributes.decode(Data([0x01, 0x02, 0x80])) }))
    }

    @Test("missing fields throw missingField")
    func missingFields() throws {
        let container = HKSVMediaContainerConfiguration().encoded
        let generalMissingPrebuffer = TLV8([
            TLV8.Item(type: 0x02, value: hexData("01 00 00 00 00 00 00 00")),
            TLV8.Item(type: 0x03, value: container),
        ]).encoded
        #expect(captureError { try HKSVCameraRecordingConfiguration.decode(generalMissingPrebuffer) }
            == .missingField("Camera Recording Configuration.Prebuffer Length"))

        let generalMissingContainers = TLV8([
            TLV8.Item(type: 0x01, value: hexData("A0 0F 00 00")),
            TLV8.Item(type: 0x02, value: hexData("01 00 00 00 00 00 00 00")),
        ]).encoded
        #expect(captureError { try HKSVCameraRecordingConfiguration.decode(generalMissingContainers) }
            == .missingField("Camera Recording Configuration.Media Container Configurations"))

        // Container missing nested parameters.
        #expect(captureError { try HKSVMediaContainerConfiguration.decode(Data([0x01, 0x01, 0x00])) }
            == .missingField("Media Container Configuration.Container Parameters"))

        // Video config missing codec, profile list, levels, attributes.
        let attribute = HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30).encoded
        let noCodec = TLV8([
            TLV8.Item(type: 0x02, value: TLV8([TLV8.Item(type: 0x01, byte: 0), TLV8.Item(type: 0x02, byte: 0)]).encoded),
            TLV8.Item(type: 0x03, value: attribute),
        ]).encoded
        #expect(isMissing(captureError { try HKSVVideoRecordingConfiguration.decodeSupported(noCodec) }))

        let noProfiles = videoBody(profiles: [], attributes: [HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30)])
        #expect(isMissing(captureError { try HKSVVideoRecordingConfiguration.decodeSupported(noProfiles) }))

        let noLevels = videoBody(levels: [])
        #expect(isMissing(captureError { try HKSVVideoRecordingConfiguration.decodeSupported(noLevels) }))

        let noAttributes = TLV8([
            TLV8.Item(type: 0x01, byte: 0),
            TLV8.Item(type: 0x02, value: TLV8([TLV8.Item(type: 0x01, byte: 0), TLV8.Item(type: 0x02, byte: 0)]).encoded),
        ]).encoded
        #expect(isMissing(captureError { try HKSVVideoRecordingConfiguration.decodeSelected(noAttributes) }))

        // Audio config missing sample rate.
        let audioMissingSampleRate = audioBody(sampleRates: [])
        #expect(isMissing(captureError { try HKSVAudioRecordingConfiguration.decodeSupported(audioMissingSampleRate) }))

        // An empty encoded sample-rate list is a zero-length type-3 item, which is an invalid length.
        let emptySampleRateList = HKSVAudioRecordingConfiguration(
            codecType: .aacLC,
            channels: 1,
            bitrateMode: .variable,
            sampleRates: []
        ).encodeSupported()
        #expect(isInvalidLength(captureError { try HKSVAudioRecordingConfiguration.decodeSupported(emptySampleRateList) }))

        let audioNoSampleRateField = TLV8([
            TLV8.Item(type: 0x01, byte: 0),
            TLV8.Item(type: 0x02, value: TLV8([
                TLV8.Item(type: 0x01, byte: 1),
                TLV8.Item(type: 0x02, byte: 0),
            ]).encoded),
        ]).encoded
        #expect(isMissing(captureError { try HKSVAudioRecordingConfiguration.decodeSupported(audioNoSampleRateField) }))

        // Selected config missing each top-level component.
        let selectedVideoOnly = selectedBody()
        let selectedTLV = try TLV8(data: selectedVideoOnly)
        let missingAudio = TLV8(selectedTLV.items.filter { $0.type != 0x03 }).encoded
        #expect(captureError { try HKSVSelectedRecordingConfiguration(tlv: missingAudio) }
            == .missingField("Selected Recording Configuration.Selected Audio Configuration"))
        let missingVideo = TLV8(selectedTLV.items.filter { $0.type != 0x02 }).encoded
        #expect(captureError { try HKSVSelectedRecordingConfiguration(tlv: missingVideo) }
            == .missingField("Selected Recording Configuration.Selected Video Configuration"))
        let missingRecording = TLV8(selectedTLV.items.filter { $0.type != 0x01 }).encoded
        #expect(captureError { try HKSVSelectedRecordingConfiguration(tlv: missingRecording) }
            == .missingField("Selected Recording Configuration.Selected Recording Configuration"))
    }

    @Test("invalid field lengths throw invalidFieldLength")
    func invalidFieldLengths() throws {
        let container = HKSVMediaContainerConfiguration().encoded

        // Prebuffer length is 3 bytes instead of 4.
        let badPrebuffer = TLV8([
            TLV8.Item(type: 0x01, value: Data([0x01, 0x02, 0x03])),
            TLV8.Item(type: 0x02, value: hexData("01 00 00 00 00 00 00 00")),
            TLV8.Item(type: 0x03, value: container),
        ]).encoded
        #expect(captureError { try HKSVCameraRecordingConfiguration.decode(badPrebuffer) }
            == .invalidFieldLength(field: "Camera Recording Configuration.Prebuffer Length", expected: "4", actual: 3))

        // Event trigger options is 4 bytes instead of 8.
        let badTriggers = TLV8([
            TLV8.Item(type: 0x01, value: hexData("A0 0F 00 00")),
            TLV8.Item(type: 0x02, value: hexData("01 00 00 00")),
            TLV8.Item(type: 0x03, value: container),
        ]).encoded
        #expect(isInvalidLength(captureError { try HKSVCameraRecordingConfiguration.decode(badTriggers) }))

        // Container type is 2 bytes.
        let badContainerType = TLV8([
            TLV8.Item(type: 0x01, value: Data([0x00, 0x00])),
            TLV8.Item(type: 0x02, value: TLV8([TLV8.Item(type: 0x01, value: hexData("A0 0F 00 00"))]).encoded),
        ]).encoded
        #expect(isInvalidLength(captureError { try HKSVMediaContainerConfiguration.decode(badContainerType) }))

        // Fragment length is 2 bytes.
        let badFragment = TLV8([
            TLV8.Item(type: 0x01, byte: 0),
            TLV8.Item(type: 0x02, value: TLV8([TLV8.Item(type: 0x01, value: hexData("A0 0F"))]).encoded),
        ]).encoded
        #expect(isInvalidLength(captureError { try HKSVMediaContainerConfiguration.decode(badFragment) }))

        // Video attribute width/height/fps lengths, profile byte length, bitrate/iframe lengths.
        let badWidth = TLV8([
            TLV8.Item(type: 0x01, value: Data([0x80])),
            TLV8.Item(type: 0x02, value: hexData("38 04")),
            TLV8.Item(type: 0x03, byte: 30),
        ]).encoded
        #expect(isInvalidLength(captureError { try HKSVVideoAttributes.decode(badWidth) }))

        let badHeight = TLV8([
            TLV8.Item(type: 0x01, value: hexData("80 07")),
            TLV8.Item(type: 0x02, value: Data([0x38])),
            TLV8.Item(type: 0x03, byte: 30),
        ]).encoded
        #expect(isInvalidLength(captureError { try HKSVVideoAttributes.decode(badHeight) }))

        let badFrameRate = TLV8([
            TLV8.Item(type: 0x01, value: hexData("80 07")),
            TLV8.Item(type: 0x02, value: hexData("38 04")),
            TLV8.Item(type: 0x03, value: Data([30, 0])),
        ]).encoded
        #expect(isInvalidLength(captureError { try HKSVVideoAttributes.decode(badFrameRate) }))

        let badProfile = videoBody(profiles: [0, 1])
        // videoBody separates multiple profiles correctly; build one profile item with 2 bytes.
        let longProfile = TLV8([
            TLV8.Item(type: 0x01, byte: 0),
            TLV8.Item(type: 0x02, value: TLV8([
                TLV8.Item(type: 0x01, value: Data([0, 1])),
                TLV8.Item(type: 0x02, byte: 0),
            ]).encoded),
            TLV8.Item(type: 0x03, value: HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30).encoded),
        ]).encoded
        #expect(isInvalidLength(captureError { try HKSVVideoRecordingConfiguration.decodeSupported(longProfile) }))
        #expect(try HKSVVideoRecordingConfiguration.decodeSupported(badProfile).profiles == [0, 1])

        let longLevel = TLV8([
            TLV8.Item(type: 0x01, byte: 0),
            TLV8.Item(type: 0x02, value: TLV8([
                TLV8.Item(type: 0x01, byte: 0),
                TLV8.Item(type: 0x02, value: Data([0, 1])),
            ]).encoded),
            TLV8.Item(type: 0x03, value: HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30).encoded),
        ]).encoded
        #expect(isInvalidLength(captureError { try HKSVVideoRecordingConfiguration.decodeSupported(longLevel) }))

        let badBitrate = videoBody(bitrate: nil, iframe: nil)
        let shortBitrate = TLV8([
            TLV8.Item(type: 0x01, byte: 0),
            TLV8.Item(type: 0x02, value: TLV8([
                TLV8.Item(type: 0x01, byte: 0),
                TLV8.Item(type: 0x02, byte: 0),
                TLV8.Item(type: 0x03, value: Data([0x01, 0x02, 0x03])),
            ]).encoded),
            TLV8.Item(type: 0x03, value: HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30).encoded),
        ]).encoded
        #expect(isInvalidLength(captureError { try HKSVVideoRecordingConfiguration.decodeSelected(shortBitrate) }))
        #expect(try HKSVVideoRecordingConfiguration.decodeSelected(badBitrate) == HKSVVideoRecordingConfiguration(
            codecType: .h264,
            profiles: [0],
            levels: [0],
            bitrateKbps: nil,
            iframeIntervalMs: nil,
            attributes: [HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30)]
        ))

        let shortIframe = TLV8([
            TLV8.Item(type: 0x01, byte: 0),
            TLV8.Item(type: 0x02, value: TLV8([
                TLV8.Item(type: 0x01, byte: 0),
                TLV8.Item(type: 0x02, byte: 0),
                TLV8.Item(type: 0x04, value: Data([0x01, 0x02])),
            ]).encoded),
            TLV8.Item(type: 0x03, value: HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30).encoded),
        ]).encoded
        #expect(isInvalidLength(captureError { try HKSVVideoRecordingConfiguration.decodeSelected(shortIframe) }))

        // Audio channels/sample rate/max bitrate lengths.
        let badChannels = TLV8([
            TLV8.Item(type: 0x01, byte: 0),
            TLV8.Item(type: 0x02, value: TLV8([
                TLV8.Item(type: 0x01, value: Data([1, 0])),
                TLV8.Item(type: 0x02, byte: 0),
                TLV8.Item(type: 0x03, byte: 1),
            ]).encoded),
        ]).encoded
        #expect(isInvalidLength(captureError { try HKSVAudioRecordingConfiguration.decodeSupported(badChannels) }))

        let badSampleRateLength = TLV8([
            TLV8.Item(type: 0x01, byte: 0),
            TLV8.Item(type: 0x02, value: TLV8([
                TLV8.Item(type: 0x01, byte: 1),
                TLV8.Item(type: 0x02, byte: 0),
                TLV8.Item(type: 0x03, value: Data([1, 2])),
            ]).encoded),
        ]).encoded
        #expect(isInvalidLength(captureError { try HKSVAudioRecordingConfiguration.decodeSupported(badSampleRateLength) }))

        let shortMaxBitrate = TLV8([
            TLV8.Item(type: 0x01, byte: 0),
            TLV8.Item(type: 0x02, value: TLV8([
                TLV8.Item(type: 0x01, byte: 1),
                TLV8.Item(type: 0x02, byte: 0),
                TLV8.Item(type: 0x03, byte: 1),
                TLV8.Item(type: 0x04, value: Data([0x40, 0x00])),
            ]).encoded),
        ]).encoded
        #expect(isInvalidLength(captureError { try HKSVAudioRecordingConfiguration.decodeSelected(shortMaxBitrate) }))
    }

    @Test("invalid values and unsupported codecs throw typed errors")
    func invalidValuesAndCodecs() throws {
        let container = HKSVMediaContainerConfiguration().encoded

        // Prebuffer below the 4000 ms minimum.
        let shortPrebuffer = TLV8([
            TLV8.Item(type: 0x01, value: hexData("D0 07 00 00")),
            TLV8.Item(type: 0x02, value: hexData("01 00 00 00 00 00 00 00")),
            TLV8.Item(type: 0x03, value: container),
        ]).encoded
        #expect(captureError { try HKSVCameraRecordingConfiguration.decode(shortPrebuffer) }
            == .invalidValue(field: "Camera Recording Configuration.Prebuffer Length", value: "2000"))

        // Unsupported video codec raw value 2.
        let badVideoCodec = videoBody(codec: 2)
        #expect(captureError { try HKSVVideoRecordingConfiguration.decodeSupported(badVideoCodec) }
            == .unsupportedCodec(field: "Video Codec Configuration.Codec Type", rawValue: 2))
        #expect(captureError { try HKSVVideoRecordingConfiguration.decodeSelected(badVideoCodec) }
            == .unsupportedCodec(field: "Selected Video Configuration.Codec Type", rawValue: 2))

        // Unsupported audio codec raw value 2.
        let badAudioCodec = audioBody(codec: 2)
        #expect(captureError { try HKSVAudioRecordingConfiguration.decodeSupported(badAudioCodec) }
            == .unsupportedCodec(field: "Audio Codec Configuration.Codec Type", rawValue: 2))
        #expect(isUnsupportedCodec(captureError { try HKSVAudioRecordingConfiguration.decodeSelected(badAudioCodec) }))

        // Invalid audio sample rate raw value 6 and invalid bitrate mode raw value 2.
        let badSampleRate = audioBody(sampleRates: [6])
        #expect(isInvalidValue(captureError { try HKSVAudioRecordingConfiguration.decodeSupported(badSampleRate) }))
        let badBitrateMode = audioBody(bitrateMode: 2)
        #expect(isInvalidValue(captureError { try HKSVAudioRecordingConfiguration.decodeSupported(badBitrateMode) }))

        // Unknown top-level TLV types are rejected.
        let unknownGeneralField = TLV8([
            TLV8.Item(type: 0x01, value: hexData("A0 0F 00 00")),
            TLV8.Item(type: 0x02, value: hexData("01 00 00 00 00 00 00 00")),
            TLV8.Item(type: 0x03, value: container),
            TLV8.Item(type: 0x04, byte: 1),
        ]).encoded
        #expect(isMalformed(captureError { try HKSVCameraRecordingConfiguration.decode(unknownGeneralField) }))

        // Non-empty type-0 separator is malformed.
        let nonEmptySeparator = TLV8([
            TLV8.Item(type: 0x01, value: hexData("A0 0F 00 00")),
            TLV8.Item(type: 0x02, value: hexData("01 00 00 00 00 00 00 00")),
            TLV8.Item(type: 0x03, value: container),
            TLV8.Item(type: 0x00, value: Data([1])),
        ]).encoded
        #expect(isMalformed(captureError { try HKSVCameraRecordingConfiguration.decode(nonEmptySeparator) }))
    }

    @Test("missing list separators and malformed list shapes throw malformedTLV")
    func malformedLists() throws {
        let config = HKSVVideoRecordingConfiguration(
            codecType: .h264,
            profiles: [0],
            levels: [0],
            attributes: [HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30)]
        )
        let body = config.encodeSupported()

        // Two top-level video codec configurations without the empty type-0 separator.
        #expect(isMalformed(captureError { try HKSVVideoRecordingConfiguration.decodeSupportedList(body + body) }))

        // Profile list missing the separator between entries.
        let paramsNoSeparator = TLV8([
            TLV8.Item(type: 0x01, byte: 0),
            TLV8.Item(type: 0x01, byte: 1),
            TLV8.Item(type: 0x02, byte: 0),
        ]).encoded
        let missingProfileSeparator = TLV8([
            TLV8.Item(type: 0x01, byte: 0),
            TLV8.Item(type: 0x02, value: paramsNoSeparator),
            TLV8.Item(type: 0x03, value: HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30).encoded),
        ]).encoded
        #expect(isMalformed(captureError { try HKSVVideoRecordingConfiguration.decodeSupported(missingProfileSeparator) }))

        // Audio codec configurations without separator.
        let audio = HKSVRecordingCapabilities.defaultAudioConfiguration.encodeSupported()
        #expect(isMalformed(captureError { try HKSVAudioRecordingConfiguration.decodeSupportedList(audio + audio) }))

        // Sample rate list missing separator.
        let audioParamsNoSeparator = TLV8([
            TLV8.Item(type: 0x01, byte: 1),
            TLV8.Item(type: 0x02, byte: 0),
            TLV8.Item(type: 0x03, byte: 1),
            TLV8.Item(type: 0x03, byte: 5),
        ]).encoded
        let badAudio = TLV8([
            TLV8.Item(type: 0x01, byte: 0),
            TLV8.Item(type: 0x02, value: audioParamsNoSeparator),
        ]).encoded
        #expect(isMalformed(captureError { try HKSVAudioRecordingConfiguration.decodeSupported(badAudio) }))
    }

    @Test("selected configuration rejects duplicate top-level fields and multiple selected values")
    func selectedMalformedShapes() throws {
        let recording = HKSVCameraRecordingConfiguration.default().encoded
        let video = HKSVVideoRecordingConfiguration(
            codecType: .h264,
            profiles: [0],
            levels: [0],
            bitrateKbps: 2000,
            iframeIntervalMs: 4000,
            attributes: [HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30)]
        )
        let audio = HKSVAudioRecordingConfiguration(
            codecType: .aacLC,
            channels: 1,
            bitrateMode: .variable,
            sampleRates: [.khz16],
            maxAudioBitrateKbps: 64
        )

        // Duplicate top-level type 1.
        let duplicateTop = TLV8([
            TLV8.Item(type: 0x01, value: recording),
            TLV8.Item(type: 0x01, value: recording),
            TLV8.Item(type: 0x02, value: video.encodeSelected()),
            TLV8.Item(type: 0x03, value: audio.encodeSelected()),
        ]).encoded
        #expect(isMalformed(captureError { try HKSVSelectedRecordingConfiguration(tlv: duplicateTop) }))

        // Selected video with two profiles.
        let multiProfileVideo = videoBody(profiles: [0, 1], levels: [0], bitrate: 2000, iframe: 4000)
        #expect(isMalformed(captureError { try HKSVVideoRecordingConfiguration.decodeSelected(multiProfileVideo) }))

        // Selected video with two levels.
        let multiLevelVideo = videoBody(profiles: [0], levels: [0, 1], bitrate: 2000, iframe: 4000)
        #expect(isMalformed(captureError { try HKSVVideoRecordingConfiguration.decodeSelected(multiLevelVideo) }))

        // Selected audio with two sample rates.
        let multiRateAudio = audioBody(sampleRates: [1, 5], maxBitrate: 64)
        #expect(isMalformed(captureError { try HKSVAudioRecordingConfiguration.decodeSelected(multiRateAudio) }))
    }
}
