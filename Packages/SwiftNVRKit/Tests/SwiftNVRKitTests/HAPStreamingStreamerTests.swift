import CoreMedia
import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("HAP legacy streamer")
struct HAPStreamingStreamerTests {
    private let sps = hapStreamingTestNAL(type: 7, size: 12, seed: 1)
    private let pps = hapStreamingTestNAL(type: 8, size: 5, seed: 2)

    // MARK: Helpers

    private func decrypt(_ datagrams: [Data], keys: HAPSRTPKeys) throws -> [(header: HAPRTPHeader, packet: Data)] {
        var receiver = HAPSRTPContext(keys: keys)
        var output: [(header: HAPRTPHeader, packet: Data)] = []
        for datagram in datagrams {
            let plain = try receiver.unprotect(datagram)
            let header = try #require(HAPRTPHeader(packet: plain))
            output.append((header, plain))
        }
        return output
    }

    private func depacketize(_ packets: [Data]) -> [(nals: [Data], timestamp: UInt32)] {
        var depacketizer = H264Depacketizer()
        var accessUnits: [(nals: [Data], timestamp: UInt32)] = []
        var current: [Data] = []
        var timestamp: UInt32 = 0
        for packet in packets {
            guard let result = depacketizer.push(packet) else { continue }
            current.append(contentsOf: result.nalUnits)
            timestamp = result.timestamp
            if result.endOfAccessUnit {
                accessUnits.append((current, timestamp))
                current = []
            }
        }
        return accessUnits
    }

    /// Opus CELT full-band 20 ms single-frame packet.
    private func opus20ms(_ marker: UInt8 = 0) -> Data {
        Data([0xF8, 0xA0, marker, 0x11, 0x22, 0x33])
    }

    // MARK: Video

    @Test("video access units are packetized, SRTP protected and sent end to end")
    func videoEndToEnd() async throws {
        let videoKeys = try hapStreamingTestKeys(1)
        let audioKeys = try hapStreamingTestKeys(2)
        let transport = HAPStreamingRecordingTransport()
        let config = HAPLegacyStreamerConfiguration(
            videoPayloadType: 99,
            audioPayloadType: 110,
            videoMaximumPacketSize: 1000,
            videoSSRC: 0x1122_3344,
            audioSSRC: 0x5566_7788,
            initialVideoSequenceNumber: 0xFFFE,
            initialAudioSequenceNumber: 0x00FF,
            initialVideoTimestamp: 0,
            initialAudioTimestamp: 0,
            parameterSets: HAPLegacyH264ParameterSets(sps: sps, pps: pps)
        )
        let streamer = HAPLegacyStreamer(
            configuration: config,
            videoSRTPKeys: videoKeys,
            audioSRTPKeys: audioKeys,
            transport: transport
        )
        #expect(streamer.videoSSRC == 0x1122_3344)
        #expect(streamer.audioSSRC == 0x5566_7788)

        let idr = hapStreamingTestNAL(type: 5, size: 2500, seed: 3)
        let pSmall = hapStreamingTestNAL(type: 1, size: 200, seed: 4)
        let pLarge = hapStreamingTestNAL(type: 1, size: 1500, seed: 5)

        // AU1 already carries SPS/PPS, so cached parameter sets are not injected again.
        let sent1 = await streamer.sendVideo(HAPLegacyVideoAccessUnit(
            nalUnits: [sps, pps, idr], timestamp: CMTime(value: 0, timescale: 30), isKeyframe: true))
        let sent2 = await streamer.sendVideo(HAPLegacyVideoAccessUnit(
            nalUnits: [pSmall], timestamp: CMTime(value: 1, timescale: 30), isKeyframe: false))
        let sent3 = await streamer.sendVideo(HAPLegacyVideoAccessUnit(
            nalUnits: [pLarge], timestamp: CMTime(value: 2, timescale: 30), isKeyframe: false))
        #expect(sent1 == 4) // STAP-A + 3 FU-A fragments
        #expect(sent2 == 1)
        #expect(sent3 == 2)

        let datagrams = transport.video
        #expect(datagrams.count == 7)
        #expect(transport.audio.isEmpty)
        #expect(datagrams.allSatisfy { $0.count <= 1000 + 10 }) // RTP packet + SRTP tag
        // SRTP payloads are encrypted: the plain NAL bytes never appear on the wire.
        #expect(!datagrams.contains { $0.range(of: idr) != nil })

        // Receiver-side decryption with the same negotiated keys.
        let decrypted = try decrypt(datagrams, keys: videoKeys)
        let headers = decrypted.map(\.header)
        #expect(headers.map(\.sequenceNumber) == [0xFFFE, 0xFFFF, 0x0000, 0x0001, 0x0002, 0x0003, 0x0004])
        #expect(headers.allSatisfy { $0.payloadType == 99 && $0.ssrc == 0x1122_3344 })
        #expect(headers.map(\.timestamp) == [0, 0, 0, 0, 3000, 6000, 6000])
        #expect(headers.map(\.marker) == [false, false, false, true, true, false, true])

        // STAP-A with SPS/PPS is the first packet, per HAP's SPS/PPS-as-STAP-A requirement.
        let firstPayload = [UInt8](decrypted[0].packet.dropFirst(12))
        #expect(firstPayload[0] == 0x78)

        let units = depacketize(decrypted.map(\.packet))
        #expect(units.count == 3)
        #expect(units[0].nals == [sps, pps, idr])
        #expect(units[0].timestamp == 0)
        #expect(units[1].nals == [pSmall])
        #expect(units[1].timestamp == 3000)
        #expect(units[2].nals == [pLarge])
        #expect(units[2].timestamp == 6000)

        let stats = await streamer.currentStatistics()
        #expect(stats.videoAccessUnitsSent == 3)
        #expect(stats.videoKeyframesSent == 1)
        #expect(stats.videoNALUnitsSent == 5)
        #expect(stats.videoPacketsSent == 7)
        #expect(stats.audioFramesSent == 0)
        #expect(stats.audioPacketsSent == 0)
        #expect(stats.bytesSent == datagrams.reduce(0) { $0 + $1.count })
        #expect(stats.droppedSamples == 0)
        #expect(stats.protectionFailures == 0)
        #expect(stats.lastVideoRTPTimestamp == 6000)
        #expect(stats.lastAudioRTPTimestamp == nil)

        // A receiver with different keys cannot decrypt the stream.
        var wrongReceiver = HAPSRTPContext(keys: try hapStreamingTestKeys(9))
        #expect(throws: HAPSRTPError.authenticationFailed) {
            _ = try wrongReceiver.unprotect(datagrams[0])
        }

        // Empty access units are dropped without advancing sequence numbers or sending anything.
        let empty = await streamer.sendVideo(HAPLegacyVideoAccessUnit(nalUnits: [], timestamp: CMTime(value: 3, timescale: 30)))
        #expect(empty == 0)
        #expect(transport.video.count == 7)
        let afterEmpty = await streamer.currentStatistics()
        #expect(afterEmpty.droppedSamples == 1)
    }

    @Test("cached SPS/PPS are injected ahead of keyframes that lack them")
    func parameterSetInjection() async throws {
        let videoKeys = try hapStreamingTestKeys(1)
        let audioKeys = try hapStreamingTestKeys(2)
        let sets = HAPLegacyH264ParameterSets(sps: sps, pps: pps)
        let idr = hapStreamingTestNAL(type: 5, size: 100, seed: 3)
        let pSlice = hapStreamingTestNAL(type: 1, size: 100, seed: 4)

        // Injection enabled (default): an IDR without SPS/PPS gets them prepended.
        let transport = HAPStreamingRecordingTransport()
        let config = HAPLegacyStreamerConfiguration(
            videoSSRC: 7, initialVideoSequenceNumber: 0, initialVideoTimestamp: 500, parameterSets: sets)
        let streamer = HAPLegacyStreamer(configuration: config, videoSRTPKeys: videoKeys, audioSRTPKeys: audioKeys, transport: transport)

        // isKeyframe is false, but the IDR NAL type (5) marks it as a keyframe automatically.
        let first = await streamer.sendVideo(HAPLegacyVideoAccessUnit(nalUnits: [idr], timestamp: .zero))
        #expect(first == 1)
        let second = await streamer.sendVideo(HAPLegacyVideoAccessUnit(nalUnits: [pSlice], timestamp: CMTime(value: 1, timescale: 30)))
        #expect(second == 1)
        // Already contains SPS and PPS: no duplicate injection.
        let third = await streamer.sendVideo(HAPLegacyVideoAccessUnit(nalUnits: [sps, pps, idr], timestamp: CMTime(value: 2, timescale: 30)))
        #expect(third == 1)
        // Explicit keyframe hint with a non-IDR slice also gets parameter sets.
        let fourth = await streamer.sendVideo(HAPLegacyVideoAccessUnit(nalUnits: [pSlice], timestamp: CMTime(value: 3, timescale: 30), isKeyframe: true))
        #expect(fourth == 1)

        let decrypted = try decrypt(transport.video, keys: videoKeys)
        let units = depacketize(decrypted.map(\.packet))
        #expect(units.count == 4)
        #expect(units[0].nals == [sps, pps, idr])
        #expect(units[0].timestamp == 500)
        #expect(units[1].nals == [pSlice])
        #expect(units[2].nals == [sps, pps, idr])
        #expect(units[3].nals == [sps, pps, pSlice])
        let stats = await streamer.currentStatistics()
        #expect(stats.videoKeyframesSent == 3)
        #expect(stats.videoNALUnitsSent == 3 + 1 + 3 + 3)

        // Injection disabled: the IDR is sent without global headers.
        let plainTransport = HAPStreamingRecordingTransport()
        let plainConfig = HAPLegacyStreamerConfiguration(
            videoSSRC: 7, initialVideoSequenceNumber: 0, initialVideoTimestamp: 0,
            parameterSets: sets, injectParameterSetsOnKeyframe: false)
        let plainStreamer = HAPLegacyStreamer(configuration: plainConfig, videoSRTPKeys: videoKeys, audioSRTPKeys: audioKeys, transport: plainTransport)
        _ = await plainStreamer.sendVideo(HAPLegacyVideoAccessUnit(nalUnits: [idr], timestamp: .zero))
        let plainDecrypted = try decrypt(plainTransport.video, keys: videoKeys)
        #expect(depacketize(plainDecrypted.map(\.packet))[0].nals == [idr])

        // HAPLegacyVideoAccessUnit helper flags.
        #expect(HAPLegacyVideoAccessUnit(nalUnits: [sps, pps, idr], timestamp: .zero).containsIDR)
        #expect(HAPLegacyVideoAccessUnit(nalUnits: [sps, pps, idr], timestamp: .zero).containsParameterSets)
        #expect(!HAPLegacyVideoAccessUnit(nalUnits: [pSlice], timestamp: .zero).containsIDR)
        #expect(!HAPLegacyVideoAccessUnit(nalUnits: [sps, idr], timestamp: .zero).containsParameterSets)
    }

    // MARK: Audio

    @Test("Opus frames use the negotiated sample-rate clock, TOC duration, marker and SRTP")
    func audioEndToEnd() async throws {
        let videoKeys = try hapStreamingTestKeys(1)
        let audioKeys = try hapStreamingTestKeys(2)
        let transport = HAPStreamingRecordingTransport()
        let config = HAPLegacyStreamerConfiguration(
            audioPayloadType: 110,
            audioSSRC: 0x5566_7788,
            initialAudioSequenceNumber: 0xFFFE,
            initialAudioTimestamp: 0xFFFF_FC00,
            audioClockRate: 16_000
        )
        let streamer = HAPLegacyStreamer(configuration: config, videoSRTPKeys: videoKeys, audioSRTPKeys: audioKeys, transport: transport)

        let frame = opus20ms()
        #expect(await streamer.sendAudio(HAPLegacyAudioFrame(opusFrame: frame)) == 1)
        #expect(await streamer.sendAudio(HAPLegacyAudioFrame(opusFrame: frame)) == 1)
        #expect(await streamer.sendAudio(HAPLegacyAudioFrame(opusFrame: frame)) == 1)

        // Explicit CMTime timestamp: 1 second at 16 kHz = 16,000 ticks offset by the base.
        let oneSecond = CMTime(value: 1, timescale: 1)
        #expect(await streamer.sendAudio(HAPLegacyAudioFrame(opusFrame: frame, timestamp: oneSecond)) == 1)
        // The internal clock continues after the explicitly timestamped frame.
        #expect(await streamer.sendAudio(HAPLegacyAudioFrame(opusFrame: frame)) == 1)

        // Invalid timestamp and empty frame are dropped without producing packets.
        #expect(await streamer.sendAudio(HAPLegacyAudioFrame(opusFrame: frame, timestamp: .invalid)) == 0)
        #expect(await streamer.sendAudio(HAPLegacyAudioFrame(opusFrame: Data())) == 0)

        // A 60 ms Opus packet (TOC 0x18) at 0x3D00 advances the 16 kHz clock by 960 ticks.
        let silk60 = Data([0x18, 0x01, 0x02])
        #expect(await streamer.sendAudio(HAPLegacyAudioFrame(opusFrame: silk60)) == 1)
        #expect(transport.audio.count == 6)

        let decrypted = try decrypt(transport.audio, keys: audioKeys)
        let headers = decrypted.map(\.header)
        #expect(headers.map(\.sequenceNumber) == [0xFFFE, 0xFFFF, 0x0000, 0x0001, 0x0002, 0x0003])
        #expect(headers.map(\.timestamp) == [0xFFFF_FC00, 0xFFFF_FD40, 0xFFFF_FE80, 0x0000_3A80, 0x0000_3BC0, 0x0000_3D00])
        #expect(headers.map(\.marker) == [true, false, false, false, false, false])
        #expect(headers.allSatisfy { $0.payloadType == 110 && $0.ssrc == 0x5566_7788 })
        #expect(decrypted.prefix(5).allSatisfy { Array($0.packet.dropFirst(12)) == [UInt8](frame) })
        #expect(Array(decrypted[5].packet.dropFirst(12)) == [UInt8](silk60))

        let stats = await streamer.currentStatistics()
        #expect(stats.audioFramesSent == 6)
        #expect(stats.audioPacketsSent == 6)
        #expect(stats.videoAccessUnitsSent == 0)
        #expect(stats.droppedSamples == 2)
        #expect(stats.bytesSent == transport.audio.reduce(0) { $0 + $1.count })
        #expect(stats.lastAudioRTPTimestamp == 0x0000_3D00)

        // A 24 kHz HAP stream advances by 480 ticks per 20 ms and 1440 per 60 ms.
        let transport24 = HAPStreamingRecordingTransport()
        let config24 = HAPLegacyStreamerConfiguration(
            audioSSRC: 0x5566_7788,
            initialAudioSequenceNumber: 0,
            initialAudioTimestamp: 0,
            audioClockRate: 24_000
        )
        let streamer24 = HAPLegacyStreamer(
            configuration: config24, videoSRTPKeys: videoKeys, audioSRTPKeys: audioKeys, transport: transport24)
        #expect(await streamer24.sendAudio(HAPLegacyAudioFrame(opusFrame: opus20ms())) == 1)
        #expect(await streamer24.sendAudio(HAPLegacyAudioFrame(opusFrame: silk60)) == 1)
        let headers24 = try decrypt(transport24.audio, keys: audioKeys).map(\.header)
        #expect(headers24.map(\.timestamp) == [0, 480])
        let stats24 = await streamer24.currentStatistics()
        #expect(stats24.lastAudioRTPTimestamp == 480)
        #expect(await streamer24.sendAudio(HAPLegacyAudioFrame(opusFrame: Data([0x18, 0x03]))) == 1)
        let headers24b = try decrypt(transport24.audio, keys: audioKeys).map(\.header)
        #expect(headers24b.map(\.timestamp) == [0, 480, 1_920]) // 480 + 60 ms * 24 ticks/ms
    }

    // MARK: Timestamps

    @Test("CMTime is mapped exactly to 90 kHz RTP ticks with base offset and wrap")
    func videoTimestampMapping() async throws {
        let videoKeys = try hapStreamingTestKeys(1)
        let audioKeys = try hapStreamingTestKeys(2)
        let transport = HAPStreamingRecordingTransport()
        let config = HAPLegacyStreamerConfiguration(
            videoSSRC: 0x0102_0304,
            initialVideoSequenceNumber: 0,
            initialVideoTimestamp: 0xFFFF_0000,
            parameterSets: nil
        )
        let streamer = HAPLegacyStreamer(configuration: config, videoSRTPKeys: videoKeys, audioSRTPKeys: audioKeys, transport: transport)
        let nal = hapStreamingTestNAL(type: 1, size: 20)

        let times: [CMTime] = [
            CMTime(value: 1, timescale: 3),       // 1/3 s -> 30,000 ticks
            CMTime(value: 1001, timescale: 30000), // 33.3667 ms -> 3,003 ticks
            CMTime(value: 100000, timescale: 90000), // 100,000 ticks -> 32-bit wrap
            .invalid,                              // fallback: previous + 3000
            CMTime(value: -1, timescale: 1),       // negative -> base
            CMTime(value: 0, timescale: 30),       // zero -> base
        ]
        for time in times {
            _ = await streamer.sendVideo(HAPLegacyVideoAccessUnit(nalUnits: [nal], timestamp: time))
        }
        let headers = try decrypt(transport.video, keys: videoKeys).map(\.header)
        #expect(headers.map(\.timestamp) == [0xFFFF_7530, 0xFFFF_0BBB, 0x0000_86A0, 0x0000_9258, 0xFFFF_0000, 0xFFFF_0000])
        #expect(headers.map(\.sequenceNumber) == [0, 1, 2, 3, 4, 5])

        // The pure mapping helper: exact rational conversion and nil for invalid input.
        #expect(HAPLegacyStreamer.mapTimestamp(CMTime(value: 1, timescale: 3), clockRate: 90_000, base: 0) == 30_000)
        #expect(HAPLegacyStreamer.mapTimestamp(CMTime(value: 1001, timescale: 30000), clockRate: 90_000, base: 0) == 3_003)
        #expect(HAPLegacyStreamer.mapTimestamp(CMTime(value: 1, timescale: 48000), clockRate: 48_000, base: 100) == 101)
        #expect(HAPLegacyStreamer.mapTimestamp(CMTime(value: 2, timescale: 90000), clockRate: 90_000, base: 0xFFFF_FFFF) == 0x0000_0001)
        #expect(HAPLegacyStreamer.mapTimestamp(.invalid, clockRate: 90_000, base: 0) == nil)
        #expect(HAPLegacyStreamer.mapTimestamp(.indefinite, clockRate: 90_000, base: 0) == nil)
        #expect(HAPLegacyStreamer.mapTimestamp(CMTime(value: -5, timescale: 1), clockRate: 90_000, base: 77) == 77)
    }

    // MARK: Lifecycle

    @Test("run consumes an AsyncStream of samples and stops the session at the end")
    func runLoop() async throws {
        let videoKeys = try hapStreamingTestKeys(1)
        let audioKeys = try hapStreamingTestKeys(2)
        let transport = HAPStreamingRecordingTransport()
        let config = HAPLegacyStreamerConfiguration(
            videoSSRC: 11,
            audioSSRC: 22,
            initialVideoSequenceNumber: 0,
            initialAudioSequenceNumber: 0,
            initialVideoTimestamp: 0,
            initialAudioTimestamp: 0
        )
        let streamer = HAPLegacyStreamer(configuration: config, videoSRTPKeys: videoKeys, audioSRTPKeys: audioKeys, transport: transport)

        let (stream, continuation) = AsyncStream<HAPLegacyMediaSample>.makeStream()
        continuation.yield(.video(HAPLegacyVideoAccessUnit(nalUnits: [hapStreamingTestNAL(type: 1, size: 40, seed: 1)], timestamp: .zero)))
        continuation.yield(.audio(HAPLegacyAudioFrame(opusFrame: opus20ms())))
        continuation.yield(.video(HAPLegacyVideoAccessUnit(nalUnits: [hapStreamingTestNAL(type: 1, size: 60, seed: 2)], timestamp: CMTime(value: 1, timescale: 30))))
        continuation.finish()

        await streamer.run(stream)

        #expect(transport.video.count == 2)
        #expect(transport.audio.count == 1)
        #expect(transport.closeCount == 1)
        #expect(await streamer.isStopped)

        let videoHeaders = try decrypt(transport.video, keys: videoKeys).map(\.header)
        #expect(videoHeaders.map(\.sequenceNumber) == [0, 1])
        #expect(videoHeaders.map(\.timestamp) == [0, 3000])
        let audioHeaders = try decrypt(transport.audio, keys: audioKeys).map(\.header)
        #expect(audioHeaders.map(\.sequenceNumber) == [0])
        #expect(audioHeaders.map(\.timestamp) == [0])

        // After stop everything is dropped and stop() is idempotent.
        #expect(await streamer.sendVideo(HAPLegacyVideoAccessUnit(nalUnits: [hapStreamingTestNAL(type: 1, size: 20)], timestamp: .zero)) == 0)
        #expect(await streamer.sendAudio(HAPLegacyAudioFrame(opusFrame: opus20ms())) == 0)
        await streamer.stop()
        await streamer.stop()
        #expect(transport.closeCount == 1)
        #expect(transport.video.count == 2)
        #expect(transport.audio.count == 1)
        let stats = await streamer.currentStatistics()
        #expect(stats.videoAccessUnitsSent == 2)
        #expect(stats.audioFramesSent == 1)
        #expect(stats.droppedSamples == 2)
    }

    @Test("cancelling the run task stops the streamer and closes the transport")
    func runCancellation() async throws {
        let transport = HAPStreamingRecordingTransport()
        let config = HAPLegacyStreamerConfiguration(videoSSRC: 1, audioSSRC: 2, initialVideoSequenceNumber: 0, initialVideoTimestamp: 0)
        let streamer = HAPLegacyStreamer(
            configuration: config,
            videoSRTPKeys: try hapStreamingTestKeys(1),
            audioSRTPKeys: try hapStreamingTestKeys(2),
            transport: transport
        )
        let (stream, continuation) = AsyncStream<HAPLegacyMediaSample>.makeStream()
        let task = Task { await streamer.run(stream) }

        continuation.yield(.video(HAPLegacyVideoAccessUnit(nalUnits: [hapStreamingTestNAL(type: 5, size: 32)], timestamp: .zero)))
        // Wait until the first sample has been processed by the streamer actor.
        var processed = false
        for _ in 0..<2_000 {
            if transport.video.count == 1 {
                processed = true
                break
            }
            await Task.yield()
        }
        #expect(processed)
        #expect(!transport.isClosed)

        task.cancel()
        await task.value
        continuation.finish()
        #expect(transport.closeCount == 1)
        #expect(await streamer.isStopped)
        #expect(await streamer.sendVideo(HAPLegacyVideoAccessUnit(nalUnits: [hapStreamingTestNAL(type: 1, size: 10)], timestamp: CMTime(value: 1, timescale: 30))) == 0)
        #expect(transport.video.count == 1)
    }

    // MARK: Protocol integration

    @Test("negotiated SetupEndpoints and SelectedRTPStreamConfiguration drive a decryptable stream")
    func negotiationToStreamer() async throws {
        let sessionID = UUID(uuidString: "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0")!
        let controllerRequest = HAPLegacySetupEndpointsRequest(
            sessionID: sessionID,
            controllerAddress: HAPLegacyEndpointAddress(ipVersion: .ipv4, address: "127.0.0.1", videoRTPPort: 50000, audioRTPPort: 50002),
            videoSRTP: .random(),
            audioSRTP: .random()
        )
        // Wire round trip of the controller's SetupEndpoints write.
        let parsedRequest = try HAPLegacySetupEndpointsRequest(tlv: controllerRequest.encodedTLV)
        #expect(parsedRequest == controllerRequest)

        // Accessory answer with fresh keys and SSRCs, also round-tripped through TLV8.
        let response = HAPLegacySetupEndpointsResponse.respond(to: parsedRequest)
        let parsedResponse = try HAPLegacySetupEndpointsResponse(tlv: response.encodedTLV)
        #expect(parsedResponse == response)
        let videoKeys = try #require(parsedResponse.videoSRTP?.srtpKeys)
        let audioKeys = try #require(parsedResponse.audioSRTP?.srtpKeys)
        let videoSSRC = try #require(parsedResponse.videoSSRC)
        let audioSSRC = try #require(parsedResponse.audioSSRC)

        // Controller selects 720p30 H.264 main@4.0 with a 1000-byte MTU and Opus 16 kHz / 20 ms.
        let video = HAPLegacySelectedVideoParameters(
            profileID: HAPLegacySelectedVideoParameters.profileMain,
            level: HAPLegacySelectedVideoParameters.level4_0,
            width: 1280,
            height: 720,
            frameRate: 30,
            rtp: HAPLegacyRTPParameters(
                payloadType: 99, ssrc: videoSSRC, maximumBitrate: 800, minimumRTCPInterval: 0.5, maximumMTU: 1000)
        )
        let audio = HAPLegacySelectedAudioParameters(
            codecType: HAPLegacySelectedAudioParameters.codecOpus,
            sampleRate: HAPLegacySelectedAudioParameters.sampleRate16kHz,
            packetTime: 20,
            rtp: HAPLegacyRTPParameters(
                payloadType: 110, ssrc: audioSSRC, maximumBitrate: 24, minimumRTCPInterval: 5.0, comfortNoisePayloadType: 13)
        )
        let start = HAPLegacySelectedStreamConfiguration.starting(sessionID: sessionID, video: video, audio: audio)
        let parsedStart = try HAPLegacySelectedStreamConfiguration(tlv: start.encodedTLV)
        #expect(parsedStart == start)
        #expect(parsedStart.sessionControl.sessionID == parsedResponse.sessionID)
        #expect(parsedStart.sessionControl.command == .start)

        var config = HAPLegacyStreamerConfiguration.make(
            selected: parsedStart,
            setupResponse: parsedResponse,
            parameterSets: HAPLegacyH264ParameterSets(sps: sps, pps: pps)
        )
        #expect(config.videoPayloadType == 99)
        #expect(config.audioPayloadType == 110)
        #expect(config.videoMaximumPacketSize == 1000)
        #expect(config.videoSSRC == videoSSRC)
        #expect(config.audioSSRC == audioSSRC)
        #expect(config.sendRTCPReports)
        config.sendRTCPReports = false
        config.initialVideoTimestamp = 0
        config.initialAudioTimestamp = 0
        config.initialVideoSequenceNumber = 0
        config.initialAudioSequenceNumber = 0

        let transport = HAPStreamingRecordingTransport()
        let streamer = HAPLegacyStreamer(
            configuration: config, videoSRTPKeys: videoKeys, audioSRTPKeys: audioKeys, transport: transport)
        #expect(streamer.videoSSRC == videoSSRC)
        #expect(streamer.audioSSRC == audioSSRC)

        let idr = hapStreamingTestNAL(type: 5, size: 3000, seed: 11)
        // 0.5 s -> 45,000 ticks. Parameter sets are injected ahead of the IDR.
        let videoSent = await streamer.sendVideo(HAPLegacyVideoAccessUnit(
            nalUnits: [idr], timestamp: CMTime(value: 15, timescale: 30), isKeyframe: true))
        let audioSent = await streamer.sendAudio(HAPLegacyAudioFrame(opusFrame: opus20ms()))
        #expect(videoSent == 5) // STAP-A + 4 FU-A fragments
        #expect(audioSent == 1)

        // The controller decrypts with the accessory's response keys, not the keys it sent.
        let videoHeaders = try decrypt(transport.video, keys: videoKeys).map(\.header)
        #expect(videoHeaders.count == 5)
        #expect(videoHeaders.allSatisfy { $0.payloadType == 99 && $0.ssrc == videoSSRC && $0.timestamp == 45_000 })
        #expect(videoHeaders.map(\.sequenceNumber) == [0, 1, 2, 3, 4])
        #expect(videoHeaders.map(\.marker) == [false, false, false, false, true])
        let audioHeaders = try decrypt(transport.audio, keys: audioKeys).map(\.header)
        #expect(audioHeaders.count == 1)
        #expect(audioHeaders[0].payloadType == 110)
        #expect(audioHeaders[0].ssrc == audioSSRC)
        #expect(audioHeaders[0].sequenceNumber == 0)
        #expect(audioHeaders[0].timestamp == 0)
        #expect(audioHeaders[0].marker)

        // The controller's own request key material cannot decrypt the accessory's stream.
        var controllerReceiver = HAPSRTPContext(keys: try #require(parsedRequest.videoSRTP.srtpKeys))
        #expect(throws: HAPSRTPError.authenticationFailed) {
            _ = try controllerReceiver.unprotect(transport.video[0])
        }

        // End command parses back and stops the session.
        let end = HAPLegacySelectedStreamConfiguration.ending(sessionID: sessionID)
        let parsedEnd = try HAPLegacySelectedStreamConfiguration(tlv: end.encodedTLV)
        #expect(parsedEnd == end)
        #expect(parsedEnd.sessionControl.command == .end)
        await streamer.stop()
        #expect(transport.isClosed)
        #expect(await streamer.isStopped)
    }

    // MARK: Real UDP loopback

    @Test("UDP transport sends decryptable SRTP datagrams over IPv4 loopback")
    func udpLoopbackIPv4() async throws {
        let receiver = try HAPStreamingUDPReceiver()
        #expect(receiver.port != 0)
        let videoKeys = try hapStreamingTestKeys(1)
        let audioKeys = try hapStreamingTestKeys(2)
        let transport = try HAPUDPRTPTransport(
            address: "127.0.0.1", videoPort: receiver.port, audioPort: receiver.port, ipVersion: .ipv4)
        let config = HAPLegacyStreamerConfiguration(
            videoMaximumPacketSize: 1200,
            videoSSRC: 0x1122_3344,
            audioSSRC: 0x5566_7788,
            initialVideoSequenceNumber: 0xFFFF,
            initialAudioSequenceNumber: 0xFFFE,
            initialVideoTimestamp: 9000,
            initialAudioTimestamp: 4800
        )
        let streamer = HAPLegacyStreamer(configuration: config, videoSRTPKeys: videoKeys, audioSRTPKeys: audioKeys, transport: transport)

        let sps = self.sps
        let pps = self.pps
        let idr = hapStreamingTestNAL(type: 5, size: 2000, seed: 7)
        let frame = opus20ms()
        let videoSent = await streamer.sendVideo(HAPLegacyVideoAccessUnit(nalUnits: [sps, pps, idr], timestamp: CMTime(value: 1, timescale: 10)))
        let audioSent = await streamer.sendAudio(HAPLegacyAudioFrame(opusFrame: frame))
        // STAP-A + ceil(1999 / 1186) = 3 video packets and 1 audio packet.
        #expect(videoSent == 3)
        #expect(audioSent == 1)

        let datagrams = receiver.receive(count: videoSent + audioSent)
        #expect(datagrams.count == 4)

        // The RTP header is in the clear, so route each datagram by payload type before
        // decrypting with the matching receiver context.
        var videoReceiver = HAPSRTPContext(keys: videoKeys)
        var audioReceiver = HAPSRTPContext(keys: audioKeys)
        var videoPlain: [Data] = []
        var audioPlain: [Data] = []
        for datagram in datagrams {
            let header = try #require(HAPRTPHeader(packet: datagram))
            switch header.payloadType {
            case 99:
                let plain = try videoReceiver.unprotect(datagram)
                #expect(HAPRTPHeader(packet: plain)?.ssrc == 0x1122_3344)
                videoPlain.append(plain)
            case 110:
                let plain = try audioReceiver.unprotect(datagram)
                let audioHeader = try #require(HAPRTPHeader(packet: plain))
                #expect(audioHeader.ssrc == 0x5566_7788)
                #expect(audioHeader.sequenceNumber == 0xFFFE)
                #expect(audioHeader.marker)
                #expect(audioHeader.timestamp == 4800)
                #expect(Array(plain.dropFirst(12)) == [UInt8](frame))
                audioPlain.append(plain)
            default:
                #expect(header.payloadType == 99 || header.payloadType == 110, "unexpected payload type \(header.payloadType)")
            }
        }
        #expect(videoPlain.count == 3)
        #expect(audioPlain.count == 1)

        // UDP datagrams from one socket arrive in send order, so the video packets line up.
        let units = depacketize(videoPlain)
        #expect(units.count == 1)
        #expect(units[0].nals == [sps, pps, idr])
        // 0.1 s = 9,000 ticks offset by the configured base timestamp 9,000.
        #expect(units[0].timestamp == 18_000)
        let videoHeaders = videoPlain.compactMap { HAPRTPHeader(packet: $0) }
        #expect(videoHeaders.map(\.sequenceNumber) == [0xFFFF, 0x0000, 0x0001])
        #expect(videoHeaders.map(\.marker) == [false, false, true])
        #expect(videoHeaders.map(\.timestamp) == [18_000, 18_000, 18_000])

        let stats = await streamer.currentStatistics()
        #expect(stats.videoPacketsSent == 3)
        #expect(stats.audioPacketsSent == 1)
        #expect(stats.bytesSent == datagrams.reduce(0) { $0 + $1.count })

        await streamer.stop()
        #expect(await streamer.isStopped)
        // Sending on a closed transport (or through a stopped streamer) is a harmless no-op.
        transport.send(Data([0x80, 0x63, 0, 0]), channel: .video)
        #expect(await streamer.sendAudio(HAPLegacyAudioFrame(opusFrame: frame)) == 0)
    }

    @Test("UDP transport works over IPv6 loopback and validates its address")
    func udpLoopbackIPv6AndValidation() async throws {
        let receiver = try HAPStreamingUDPReceiver(ipv6: true)
        #expect(receiver.port != 0)
        let videoKeys = try hapStreamingTestKeys(1)
        let audioKeys = try hapStreamingTestKeys(2)
        let transport = try HAPUDPRTPTransport(
            address: "::1", videoPort: receiver.port, audioPort: receiver.port, ipVersion: .ipv6)
        let config = HAPLegacyStreamerConfiguration(
            videoSSRC: 0x0A0B_0C0D,
            audioSSRC: 0x0102_0304,
            initialVideoSequenceNumber: 5,
            initialVideoTimestamp: 0,
            parameterSets: HAPLegacyH264ParameterSets(sps: sps, pps: pps)
        )
        let streamer = HAPLegacyStreamer(configuration: config, videoSRTPKeys: videoKeys, audioSRTPKeys: audioKeys, transport: transport)
        let idr = hapStreamingTestNAL(type: 5, size: 300, seed: 8)
        #expect(await streamer.sendVideo(HAPLegacyVideoAccessUnit(nalUnits: [idr], timestamp: .zero)) == 1)

        let datagrams = receiver.receive(count: 1)
        #expect(datagrams.count == 1)
        var videoReceiver = HAPSRTPContext(keys: videoKeys)
        let plain = try videoReceiver.unprotect(datagrams[0])
        let header = try #require(HAPRTPHeader(packet: plain))
        #expect(header.ssrc == 0x0A0B_0C0D)
        #expect(header.sequenceNumber == 5)
        #expect(header.timestamp == 0)
        #expect(depacketize([plain])[0].nals == [sps, pps, idr])
        await streamer.stop()

        // Invalid numeric addresses and family mismatches are rejected at construction.
        #expect(throws: HAPUDPTransportError.invalidAddress("not-an-ip")) {
            _ = try HAPUDPRTPTransport(address: "not-an-ip", videoPort: 5000, audioPort: 5001, ipVersion: .ipv4)
        }
        #expect(throws: HAPUDPTransportError.invalidAddress("::1")) {
            _ = try HAPUDPRTPTransport(address: "::1", videoPort: 5000, audioPort: 5001, ipVersion: .ipv4)
        }
        #expect(throws: HAPUDPTransportError.invalidAddress("127.0.0.1")) {
            _ = try HAPUDPRTPTransport(address: "127.0.0.1", videoPort: 5000, audioPort: 5001, ipVersion: .ipv6)
        }
    }
}
