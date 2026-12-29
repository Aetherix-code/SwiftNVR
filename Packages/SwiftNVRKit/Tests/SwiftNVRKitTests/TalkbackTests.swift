import CoreMedia
import Darwin
import Foundation
import Network
import Testing
@testable import SwiftNVRKit

// MARK: - Helpers

private final class TalkbackBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Data] = []
    func append(_ data: Data) {
        lock.lock()
        storage.append(data)
        lock.unlock()
    }
    var items: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private final class TalkbackOnceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

private func talkbackTone(frames: Int, sampleRate: Double, frequency: Double = 440, amplitude: Float = 0.25) -> AudioChunk {
    var samples = [Float](repeating: 0, count: frames)
    for i in 0..<frames {
        samples[i] = amplitude * Float(sin(Double(i) * 2 * .pi * frequency / sampleRate))
    }
    let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
    return AudioChunk(sampleRate: sampleRate, channels: [data], frameCount: frames)
}

private func talkbackRTP(ssrc: UInt32, sequence: UInt16, timestamp: UInt32, payload: Data) -> Data {
    var packet = Data([0x80, 0x6F])
    packet.append(UInt8(sequence >> 8))
    packet.append(UInt8(sequence & 0xFF))
    packet.append(UInt8((timestamp >> 24) & 0xFF))
    packet.append(UInt8((timestamp >> 16) & 0xFF))
    packet.append(UInt8((timestamp >> 8) & 0xFF))
    packet.append(UInt8(timestamp & 0xFF))
    packet.append(UInt8((ssrc >> 24) & 0xFF))
    packet.append(UInt8((ssrc >> 16) & 0xFF))
    packet.append(UInt8((ssrc >> 8) & 0xFF))
    packet.append(UInt8(ssrc & 0xFF))
    packet.append(payload)
    return packet
}

@Suite("Doorbell talkback")
struct TalkbackTests {
    // MARK: G.711

    @Test("G.711 mu-law encoder round-trips through the decoder")
    func muLawRoundTrip() {
        let samples: [Int16] = [0, 1, -1, 100, -100, 1000, -1000, 8000, -8000, 30000, -30000]
        for sample in samples {
            let encoded = G711Encoder.muLawByte(for: sample)
            let decoded = G711Decoder.linearSample(for: encoded, codec: .pcmu)
            let tolerance = max(64, abs(Int(sample)) / 8 + 8)
            #expect(abs(Int(decoded) - Int(sample)) <= tolerance)
        }
        let block = G711Encoder.encodeMuLaw([Int16](repeating: 1_000, count: 160))
        #expect(block.count == 160)
    }

    // MARK: Opus talkback transcode

    @Test("HomeKit Opus talkback packets transcode to 8 kHz mu-law audio")
    func opusTalkbackTranscode() throws {
        let encoder = try #require(HAPAudioEncoder(codec: .opus, sampleRate: 16_000, channels: 1))
        let packetFrames = 320 // 20 ms at 16 kHz
        var opusPackets: [Data] = []
        for index in 0..<10 {
            let chunk = talkbackTone(frames: packetFrames, sampleRate: 16_000)
            let timestamp = CMTime(value: CMTimeValue(index * packetFrames), timescale: 16_000)
            opusPackets += try encoder.encode(chunk, timestamp: timestamp).map(\.data)
        }
        #expect(opusPackets.count >= 8)

        let talkback = try #require(HAPTalkbackAudio(sampleRate: 16_000, channels: 1, packetTimeMs: 20))
        var muLaw = Data()
        for packet in opusPackets {
            if let payload = talkback.transcode(opusPacket: packet) {
                muLaw.append(payload)
            }
        }
        // 10 x 20 ms at 8 kHz is 1600 bytes; the converter may prime/drop a few samples.
        #expect(muLaw.count >= 1_280)
        #expect(muLaw.count <= 3_520)

        // The decoded tone is audible (not silence): non-trivial RMS in the 8 kHz mu-law stream.
        var sumSquares = 0.0
        for byte in muLaw {
            let sample = Double(G711Decoder.linearSample(for: byte, codec: .pcmu))
            sumSquares += sample * sample
        }
        let rms = (sumSquares / Double(max(1, muLaw.count))).squareRoot()
        #expect(rms > 1_000)
    }

    @Test("HomeKit 24 kHz 60 ms Opus talkback decodes to mu-law")
    func opusTalkback24k60ms() throws {
        let encoder = try #require(HAPAudioEncoder(configuration: HAPAudioEncoderConfiguration(
            codec: .opus, sampleRate: 24_000, channels: 1, opusPacketTimeMs: 60
        )))
        let packetFrames = 1_440 // 60 ms at 24 kHz
        var opusPackets: [Data] = []
        for index in 0..<5 {
            let chunk = talkbackTone(frames: packetFrames, sampleRate: 24_000)
            let timestamp = CMTime(value: CMTimeValue(index * packetFrames), timescale: 24_000)
            opusPackets += try encoder.encode(chunk, timestamp: timestamp).map(\.data)
        }
        #expect(!opusPackets.isEmpty)
        // Decoder is configured for 20 ms (e.g. as initially negotiated); the TOC byte reveals the
        // actual 60 ms packet duration and rebuilds the converter.
        #expect(HAPTalkbackAudio.opusPacketDurationMs(opusPackets[0]) == 60)
        let talkback = try #require(HAPTalkbackAudio(sampleRate: 24_000, channels: 1, packetTimeMs: 20))
        var muLaw = Data()
        for packet in opusPackets {
            if let payload = talkback.transcode(opusPacket: packet) {
                muLaw.append(payload)
            }
        }
        // 60 ms at 8 kHz is 480 bytes per packet.
        #expect(muLaw.count >= 1_920)
        #expect(muLaw.count <= 3_840)

        // RTP payloads handed to the decoder are Data slices with a non-zero start index.
        let padded = Data([0x00, 0x00]) + opusPackets[0]
        let slice = padded[2...]
        #expect(slice.startIndex == 2)
        #expect(HAPTalkbackAudio.opusPacketDurationMs(slice) == 60)
        #expect((talkback.transcode(opusPacket: slice)?.isEmpty ?? true) == false)
    }

    // MARK: Backchannel SDP

    @Test("backchannel SDP parser picks the sendonly PCMU track")
    func backchannelSDP() throws {
        // Captured from a Reolink Video Doorbell PoE DESCRIBE with
        // Require: www.onvif.org/ver20/backchannel.
        let sdp = """
        v=0
        o=- 0 0 IN IP4 0.0.0.0
        s=Media Server
        c=IN IP4 0.0.0.0
        t=0 0
        a=control:*
        m=video 0 RTP/AVP 96
        a=rtpmap:96 H264/90000
        a=fmtp:96 packetization-mode=1;profile-level-id=640033;sprop-parameter-sets=Z2QAM6wVFKAoAPGhAAAE9gAAxnAE,aO48sA==
        a=recvonly
        a=control:track1
        m=audio 0 RTP/AVP 97
        a=rtpmap:97 MPEG4-GENERIC/16000
        a=fmtp:97 streamtype=5;profile-level-id=1;mode=AAC-hbr;sizelength=13;indexlength=3;indexdeltalength=3;config=1408
        a=recvonly
        a=control:track2
        m=audio 0 RTP/AVP 0
        a=control:track3
        a=rtpmap:0 PCMU/8000
        a=sendonly
        """
        let track = try #require(ONVIFBackchannelSession.parseBackchannelTrack(sdp: sdp))
        #expect(track.payloadType == 0)
        #expect(track.codec == .pcmu)
        #expect(track.sampleRate == 8_000)
        #expect(track.control == "track3")

        let videoOnly = """
        v=0
        s=Media Server
        a=control:*
        m=video 0 RTP/AVP 96
        a=rtpmap:96 H264/90000
        a=recvonly
        a=control:track1
        """
        #expect(ONVIFBackchannelSession.parseBackchannelTrack(sdp: videoOnly) == nil)
    }

    // MARK: Streamer inbound talkback SRTP

    @Test("streamer forwards controller talkback SRTP received on the audio port")
    func streamerForwardsTalkback() async throws {
        let videoKeys = try hapStreamingTestKeys(1)
        let audioKeys = try hapStreamingTestKeys(2)
        let transport = HAPStreamingRecordingTransport()
        let streamer = HAPLegacyStreamer(
            configuration: HAPLegacyStreamerConfiguration(videoSSRC: 0x1111_1111, audioSSRC: 0x2222_2222),
            videoSRTPKeys: videoKeys,
            audioSRTPKeys: audioKeys,
            transport: transport
        )
        let received = TalkbackBox()
        await streamer.setTalkbackHandler { payload in
            received.append(payload)
        }

        // The controller protects talkback with the audio keys from SetupEndpoints and its own SSRC.
        var sender = HAPSRTPContext(keys: audioKeys)
        let opus = Data([0xF8, 0xA0, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66])
        let protected = try sender.protect(talkbackRTP(ssrc: 0x0A0B_0C0D, sequence: 100, timestamp: 9000, payload: opus))
        await streamer.handleRTCP(protected, channel: .audio)

        #expect(received.items == [opus])
        let stats = await streamer.currentStatistics()
        #expect(stats.talkbackPacketsReceived == 1)
        #expect(stats.rtcpDatagramsReceived == 0)
    }

    @Test("streamer decrypts controller talkback and RTCP with the controller's SetupEndpoints keys")
    func streamerUsesControllerKeysForInboundTraffic() async throws {
        let accessoryVideoKeys = try hapStreamingTestKeys(1)
        let accessoryAudioKeys = try hapStreamingTestKeys(2)
        let controllerVideoKeys = try hapStreamingTestKeys(3)
        let controllerAudioKeys = try hapStreamingTestKeys(4)
        let transport = HAPStreamingRecordingTransport()
        let streamer = HAPLegacyStreamer(
            configuration: HAPLegacyStreamerConfiguration(videoSSRC: 0x1111_1111, audioSSRC: 0x2222_2222),
            videoSRTPKeys: accessoryVideoKeys,
            audioSRTPKeys: accessoryAudioKeys,
            transport: transport,
            controllerVideoSRTPKeys: controllerVideoKeys,
            controllerAudioSRTPKeys: controllerAudioKeys
        )
        let received = TalkbackBox()
        await streamer.setTalkbackHandler { payload in received.append(payload) }

        // Talkback encrypted with the controller's request keys (as HomeKit does).
        var talkbackSender = HAPSRTPContext(keys: controllerAudioKeys)
        let opus = Data([0xF8, 0xA0, 0x21, 0x22, 0x33, 0x44])
        let protected = try talkbackSender.protect(talkbackRTP(ssrc: 0x0A0B_0C0D, sequence: 7, timestamp: 480, payload: opus))
        await streamer.handleRTCP(protected, channel: .audio)
        #expect(received.items == [opus])

        // Controller RTCP receiver report, also under the controller's keys.
        var rtcpSender = HAPSRTPContext(keys: controllerVideoKeys)
        let report = Data([0x80, 0xC9, 0x00, 0x01, 0x0A, 0x0B, 0x0C, 0x0D])
        let protectedRTCP = try rtcpSender.protectRTCP(report)
        await streamer.handleRTCP(protectedRTCP, channel: .video)

        let stats = await streamer.currentStatistics()
        #expect(stats.talkbackPacketsReceived == 1)
        #expect(stats.rtcpDatagramsReceived == 1)
        #expect(stats.rtcpDatagramsRejected == 0)
    }

    // MARK: ONVIF backchannel session

    @Test("backchannel session negotiates an ONVIF audio backchannel and sends RTP PCMU")
    func backchannelSessionUDP() async throws {
        let camera = try MockBackchannelCamera()
        let port = try await camera.start()
        defer { camera.stop() }

        let session = ONVIFBackchannelSession(url: try RTSPURL("rtsp://admin:pw@127.0.0.1:\(port)/Preview_01_main"))
        let configuration = try await session.start()
        #expect(configuration.codec == .pcmu)
        #expect(configuration.payloadType == 0)
        #expect(configuration.sampleRate == 8_000)
        #expect(!configuration.usesTCP)

        let firstPayload = Data(repeating: 0x55, count: 160)
        let secondPayload = Data(repeating: 0xAA, count: 160)
        session.send(payload: firstPayload)
        session.send(payload: secondPayload)

        let packets = try await camera.waitForRTP(count: 2, timeout: 3)
        let first = packets[0]
        let second = packets[1]
        #expect(first.count == 12 + 160)
        #expect(first[0] == 0x80)
        #expect(first[1] & 0x7F == 0) // PCMU
        #expect(first[1] & 0x80 == 0x80) // marker on the first packet of the talkspurt
        #expect(second[1] & 0x80 == 0) // no marker on the next packet
        #expect(Data(first[12...]) == firstPayload)
        #expect(Data(second[12...]) == secondPayload)
        let seq1 = UInt16(first[2]) << 8 | UInt16(first[3])
        let seq2 = UInt16(second[2]) << 8 | UInt16(second[3])
        #expect(seq2 == seq1 &+ 1)
        let ts1 = first[4...7].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let ts2 = second[4...7].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        #expect(ts2 == ts1 &+ 160)

        await session.stop()
        #expect(camera.sawBackchannelRequire)
        #expect(await camera.waitForMethod("TEARDOWN", timeout: 1))
    }
}

// MARK: - Mock ONVIF backchannel camera

/// Minimal RTSP + UDP backchannel server: answers OPTIONS/DESCRIBE/SETUP/PLAY/GET_PARAMETER/
/// TEARDOWN on loopback and records the RTP packets the client sends to the advertised
/// `server_port`.
private final class MockBackchannelCamera: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "mock.backchannel")
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var methodStorage: [String] = []
    private var rtpStorage: [Data] = []
    private var requireSeen = false
    private var udpFD: Int32 = -1
    private var udpSource: DispatchSourceRead?
    private let udpPort: UInt16
    private var started = false

    init() throws {
        self.listener = try NWListener(using: .tcp, on: .any)
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw NSError(domain: "MockBackchannelCamera", code: 1) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "MockBackchannelCamera", code: 2)
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        self.udpFD = fd
        self.udpPort = UInt16(bigEndian: actual.sin_port)
        // Non-blocking so the drain loop returns to the serial queue between datagrams.
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.readUDP() }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
        self.udpSource = source
    }

    deinit {
        udpSource?.cancel()
    }

    func start() async throws -> Int {
        let once = TalkbackOnceBox()
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if once.claim() {
                        continuation.resume(returning: Int(self?.listener.port?.rawValue ?? 0))
                    }
                case .failed(let error):
                    if once.claim() {
                        continuation.resume(throwing: error)
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
        lock.lock()
        let active = connections
        connections = []
        lock.unlock()
        for connection in active { connection.cancel() }
        udpSource?.cancel()
    }

    var methods: [String] { lock.withLock { methodStorage } }
    var sawBackchannelRequire: Bool { lock.withLock { requireSeen } }

    func waitForMethod(_ method: String, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if lock.withLock({ methodStorage.contains(method) }) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return lock.withLock { methodStorage.contains(method) }
    }

    func waitForRTP(count: Int, timeout: TimeInterval) async throws -> [Data] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let packets = lock.withLock { rtpStorage }
            if packets.count >= count { return packets }
            try await Task.sleep(for: .milliseconds(25))
        }
        return lock.withLock { rtpStorage }
    }

    private func readUDP() {
        var buffer = [UInt8](repeating: 0, count: 2_048)
        while true {
            let count = recvfrom(udpFD, &buffer, buffer.count, 0, nil, nil)
            if count > 0 {
                lock.lock()
                rtpStorage.append(Data(buffer[0..<count]))
                lock.unlock()
            } else {
                break
            }
        }
    }

    private func accept(_ connection: NWConnection) {
        lock.lock()
        connections.append(connection)
        lock.unlock()
        connection.stateUpdateHandler = { state in
            if case .failed = state { connection.cancel() }
        }
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var accumulated = buffer
            if let data { accumulated.append(data) }
            if error != nil || (isComplete && data == nil) {
                connection.cancel()
                return
            }
            while let range = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: accumulated[accumulated.startIndex..<range.lowerBound], as: UTF8.self)
                let consumed = range.upperBound - accumulated.startIndex
                accumulated = Data(accumulated[range.upperBound...])
                self.handle(requestHead: head, on: connection)
                _ = consumed
            }
            self.receive(on: connection, buffer: accumulated)
        }
    }

    private func handle(requestHead: String, on connection: NWConnection) {
        let lines = requestHead.components(separatedBy: "\r\n")
        let requestLine = lines.first ?? ""
        let parts = requestLine.split(separator: " ").map(String.init)
        let method = parts.first ?? ""
        let url = parts.count > 1 ? parts[1] : ""
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
        }
        let cseq = headers["cseq"] ?? "0"
        lock.lock()
        methodStorage.append(method)
        if headers["require"]?.lowercased().contains("backchannel") == true { requireSeen = true }
        lock.unlock()

        func respond(status: String, extra: [String: String] = [:], body: Data? = nil) {
            var text = "RTSP/1.0 \(status)\r\nCSeq: \(cseq)\r\n"
            for (key, value) in extra { text += "\(key): \(value)\r\n" }
            if let body { text += "Content-Length: \(body.count)\r\n" }
            text += "\r\n"
            var response = Data(text.utf8)
            if let body { response.append(body) }
            connection.send(content: response, completion: .contentProcessed { _ in })
        }

        switch method {
        case "OPTIONS":
            respond(status: "200 OK", extra: ["Public": "OPTIONS, DESCRIBE, SETUP, PLAY, TEARDOWN, GET_PARAMETER"])
        case "DESCRIBE":
            let sdp = """
            v=0\r
            o=- 0 0 IN IP4 127.0.0.1\r
            s=Mock Backchannel\r
            c=IN IP4 0.0.0.0\r
            t=0 0\r
            a=control:*\r
            m=video 0 RTP/AVP 96\r
            a=rtpmap:96 H264/90000\r
            a=recvonly\r
            a=control:track1\r
            m=audio 0 RTP/AVP 0\r
            a=control:track3\r
            a=rtpmap:0 PCMU/8000\r
            a=sendonly\r
            """
            respond(status: "200 OK", extra: ["Content-Type": "application/sdp"], body: Data(sdp.utf8))
        case "SETUP":
            let transport = headers["transport"] ?? ""
            if transport.uppercased().contains("RTP/AVP/TCP") {
                respond(status: "200 OK", extra: [
                    "Transport": "RTP/AVP/TCP;unicast;interleaved=0-1;ssrc=12345678",
                    "Session": "12345678;timeout=30",
                ])
            } else {
                respond(status: "200 OK", extra: [
                    "Transport": "RTP/AVP;unicast;server_port=\(udpPort)-\(udpPort + 1);ssrc=12345678",
                    "Session": "12345678;timeout=30",
                ])
            }
            _ = url
        case "PLAY":
            respond(status: "200 OK", extra: ["Session": "12345678", "Range": "npt=0.000-"])
        case "GET_PARAMETER":
            respond(status: "200 OK", extra: ["Session": "12345678"])
        case "TEARDOWN":
            respond(status: "200 OK", extra: ["Session": "12345678"])
        default:
            respond(status: "200 OK")
        }
    }
}
