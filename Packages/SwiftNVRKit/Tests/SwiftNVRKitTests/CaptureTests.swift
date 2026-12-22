import CoreMedia
import CoreText
import CoreVideo
import Foundation
import Network
import Testing
import VideoToolbox
@testable import SwiftNVRKit

// MARK: - H.264 test encoder (VideoToolbox)

/// Produces a real H.264 elementary stream with VideoToolbox so capture tests need no fixtures.
final class H264TestEncoder: @unchecked Sendable {
    struct Stream {
        let sps: Data
        let pps: Data
        /// NAL units per frame (video slices only).
        let accessUnits: [[Data]]
    }

    private let lock = NSLock()
    private var encoded: [CMSampleBuffer] = []

    static func makeStream(width: Int = 640, height: Int = 360, frameCount: Int = 4, drawText: Bool = false) throws -> Stream {
        try H264TestEncoder().encode(width: width, height: height, frameCount: frameCount, drawText: drawText)
    }

    private func encode(width: Int, height: Int, frameCount: Int, drawText: Bool) throws -> Stream {
        var session: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard createStatus == noErr, let session else {
            throw NSError(domain: "H264TestEncoder", code: Int(createStatus), userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionCreate failed"])
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTCompressionSessionPrepareToEncodeFrames(session)

        for frameIndex in 0..<frameCount {
            let pixelBuffer = try Self.makePixelBuffer(width: width, height: height, frameIndex: frameIndex, drawText: drawText)
            let status = VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: CMTime(value: CMTimeValue(frameIndex), timescale: 30),
                duration: CMTime(value: 1, timescale: 30),
                frameProperties: nil,
                infoFlagsOut: nil
            ) { [weak self] status, _, sampleBuffer in
                guard status == noErr, let sampleBuffer, let self else { return }
                self.lock.lock()
                self.encoded.append(sampleBuffer)
                self.lock.unlock()
            }
            guard status == noErr else {
                throw NSError(domain: "H264TestEncoder", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionEncodeFrame failed"])
            }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)

        var buffers: [CMSampleBuffer] = []
        for _ in 0..<100 {
            lock.lock()
            buffers = encoded
            lock.unlock()
            if buffers.count >= frameCount { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard let first = buffers.first else {
            throw NSError(domain: "H264TestEncoder", code: -1, userInfo: [NSLocalizedDescriptionKey: "No frames were encoded"])
        }
        let (sps, pps, _) = Self.parse(first)
        guard let sps, let pps else {
            throw NSError(domain: "H264TestEncoder", code: -2, userInfo: [NSLocalizedDescriptionKey: "Encoded stream has no SPS/PPS"])
        }

        var accessUnits: [[Data]] = []
        for buffer in buffers {
            let (_, _, nals) = Self.parse(buffer)
            if !nals.isEmpty { accessUnits.append(nals) }
        }
        return Stream(sps: sps, pps: pps, accessUnits: accessUnits)
    }

    private static func makePixelBuffer(width: Int, height: Int, frameIndex: Int, drawText: Bool) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else {
            throw NSError(domain: "H264TestEncoder", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "CVPixelBufferCreate failed"])
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else {
            throw NSError(domain: "H264TestEncoder", code: -3, userInfo: [NSLocalizedDescriptionKey: "CGContext failed"])
        }
        let shade = 0.12 + 0.18 * CGFloat(frameIndex % 4)
        context.setFillColor(CGColor(red: shade, green: 0.28, blue: 0.48, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.95, green: 0.9, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 80 + 70 * (frameIndex % 4), y: 24, width: 170, height: 110))
        if drawText {
            context.setFillColor(CGColor(red: 0.93, green: 0.91, blue: 0.86, alpha: 1))
            context.fill(CGRect(x: 90, y: 200, width: 460, height: 130))
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 92, nil)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: CGColor(red: 0.02, green: 0.02, blue: 0.02, alpha: 1),
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: "EXIT 42", attributes: attributes))
            context.textPosition = CGPoint(x: 112, y: 228)
            CTLineDraw(line, context)
        }
        return buffer
    }

    /// Extracts parameter sets from the format description and AVCC NAL units from the data buffer.
    private static func parse(_ sampleBuffer: CMSampleBuffer) -> (sps: Data?, pps: Data?, nalUnits: [Data]) {
        var sps: Data?
        var pps: Data?
        if let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                guard status == noErr, let pointer else { continue }
                let data = Data(bytes: pointer, count: size)
                if let first = data.first, first & 0x1F == 7 { sps = data }
                if let first = data.first, first & 0x1F == 8 { pps = data }
            }
        }

        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return (sps, pps, []) }
        var lengthAtOffset = 0
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset, totalLengthOut: &totalLength, dataPointerOut: &dataPointer)
        guard let dataPointer, totalLength > 0 else { return (sps, pps, []) }
        let bytes = UnsafeRawBufferPointer(start: dataPointer, count: totalLength)
        var nalUnits: [Data] = []
        var offset = 0
        while offset + 4 <= totalLength {
            let length = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            offset += 4
            guard length > 0, offset + length <= totalLength else { break }
            nalUnits.append(Data(bytes[offset..<(offset + length)]))
            offset += length
        }
        return (sps, pps, nalUnits)
    }
}

// MARK: - RTP packetizer for tests

enum RTPTestPacketizer {
    static func packet(payload: Data, marker: Bool, timestamp: UInt32, sequence: UInt16, payloadType: UInt8 = 96, ssrc: UInt32 = 0x1234_5678) -> Data {
        var packet = Data()
        packet.append(0x80) // V=2, P=0, X=0, CC=0
        packet.append((marker ? 0x80 : 0x00) | (payloadType & 0x7F))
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

    /// Packetizes one access unit. The RTP marker is set on the last packet of the last NAL.
    static func packets(for nalUnits: [Data], timestamp: UInt32, sequenceStart: inout UInt16) -> [Data] {
        var packets: [Data] = []
        for (index, nal) in nalUnits.enumerated() {
            let isLastNAL = index == nalUnits.count - 1
            let bytes = [UInt8](nal)
            if bytes.count <= 1200 {
                packets.append(packet(payload: nal, marker: isLastNAL, timestamp: timestamp, sequence: sequenceStart))
                sequenceStart &+= 1
                continue
            }
            // Fragment with FU-A (1000-byte payloads).
            let header = bytes[0]
            let indicator = (header & 0xE0) | 28
            let type = header & 0x1F
            var offset = 1
            while offset < bytes.count {
                let end = min(offset + 1000, bytes.count)
                let isStart = offset == 1
                let isEnd = end == bytes.count
                var fuHeader = type
                if isStart { fuHeader |= 0x80 }
                if isEnd { fuHeader |= 0x40 }
                var payload = Data([indicator, fuHeader])
                payload.append(contentsOf: bytes[offset..<end])
                packets.append(packet(payload: payload, marker: isLastNAL && isEnd, timestamp: timestamp, sequence: sequenceStart))
                sequenceStart &+= 1
                offset = end
            }
        }
        return packets
    }
}

// MARK: - Mock RTSP camera (TCP interleaved RTP)

final class MockRTSPCamera: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "app.swiftnvr.tests.mockcamera")
    private let sps: Data
    private let pps: Data
    private let rtpPackets: [Data]
    private let lock = NSLock()
    private var connections: [NWConnection] = []

    init(sps: Data, pps: Data, rtpPackets: [Data]) throws {
        self.sps = sps
        self.pps = pps
        self.rtpPackets = rtpPackets
        self.listener = try NWListener(using: .tcp, on: .any)
    }

    func start() async throws -> Int {
        let once = PortContinuation()
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                once.resume(port: Int(self?.listener.port?.rawValue ?? 0))
            case .failed(let error):
                once.resume(throwing: error)
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
        return try await once.wait()
    }

    func stop() {
        listener.cancel()
        lock.lock()
        let open = connections
        connections = []
        lock.unlock()
        open.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.lock()
        connections.append(connection)
        lock.unlock()
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil || isComplete { return }
            var next = buffer
            if let data { next.append(data) }
            self.process(connection, buffer: next)
        }
    }

    private func process(_ connection: NWConnection, buffer: Data) {
        var rest = buffer
        while let range = rest.range(of: Data("\r\n\r\n".utf8)) {
            let head = String(decoding: rest[rest.startIndex..<range.lowerBound], as: UTF8.self)
            rest = Data(rest[range.upperBound...])
            let lines = head.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else { continue }
            let parts = requestLine.split(separator: " ")
            guard let method = parts.first.map(String.init) else { continue }
            var cseq = "0"
            for line in lines.dropFirst() where line.lowercased().hasPrefix("cseq:") {
                cseq = line.split(separator: ":", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? "0"
            }
            handle(method: method, cseq: cseq, connection: connection)
        }
        receive(connection, buffer: rest)
    }

    private func respond(_ connection: NWConnection, cseq: String, headers: [String: String] = [:], body: Data = Data()) {
        var merged = headers
        if !body.isEmpty { merged["Content-Length"] = "\(body.count)" }
        var lines = ["RTSP/1.0 200 OK", "CSeq: \(cseq)"]
        for key in merged.keys.sorted() {
            lines.append("\(key): \(merged[key]!)")
        }
        lines.append("")
        lines.append("")
        var data = Data(lines.joined(separator: "\r\n").utf8)
        data.append(body)
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    private func handle(method: String, cseq: String, connection: NWConnection) {
        switch method {
        case "OPTIONS":
            respond(connection, cseq: cseq, headers: ["Public": "OPTIONS, DESCRIBE, SETUP, PLAY, TEARDOWN"])
        case "DESCRIBE":
            let sdp = [
                "v=0",
                "o=- 0 0 IN IP4 127.0.0.1",
                "s=Mock Camera",
                "t=0 0",
                "a=control:*",
                "m=video 0 RTP/AVP 96",
                "a=rtpmap:96 H264/90000",
                "a=fmtp:96 packetization-mode=1; sprop-parameter-sets=\(sps.base64EncodedString()),\(pps.base64EncodedString())",
                "a=control:trackID=0",
                "",
            ].joined(separator: "\r\n")
            respond(connection, cseq: cseq, headers: ["Content-Type": "application/sdp"], body: Data(sdp.utf8))
        case "SETUP":
            respond(connection, cseq: cseq, headers: [
                "Transport": "RTP/AVP/TCP;unicast;interleaved=0-1",
                "Session": "12345678;timeout=60",
            ])
        case "PLAY":
            respond(connection, cseq: cseq, headers: ["Session": "12345678", "Range": "npt=0.000-"])
            sendPackets(connection)
        default:
            respond(connection, cseq: cseq)
        }
    }

    private func sendPackets(_ connection: NWConnection) {
        for (index, packet) in rtpPackets.enumerated() {
            var frame = Data([0x24, 0x00, UInt8((packet.count >> 8) & 0xFF), UInt8(packet.count & 0xFF)])
            frame.append(packet)
            let isLast = index == rtpPackets.count - 1
            connection.send(content: frame, completion: .contentProcessed { _ in
                if isLast {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
                    }
                }
            })
        }
    }
}

private final class PortContinuation: @unchecked Sendable {
    private var continuation: CheckedContinuation<Int, Error>?
    private let lock = NSLock()

    func resume(port: Int) {
        lock.lock()
        let current = continuation
        continuation = nil
        lock.unlock()
        current?.resume(returning: port)
    }

    func resume(throwing error: Error) {
        lock.lock()
        let current = continuation
        continuation = nil
        lock.unlock()
        current?.resume(throwing: error)
    }

    func wait() async throws -> Int {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
        }
    }
}

// MARK: - Tests

@Suite("Capture")
struct CaptureTests {
    @Test("RTSP URL parsing keeps credentials out of the request URL")
    func urlParsing() throws {
        let url = try RTSPURL("rtsp://admin:secret@192.168.1.42:554/h264Preview_01_sub")
        #expect(url.host == "192.168.1.42")
        #expect(url.port == 554)
        #expect(url.path == "/h264Preview_01_sub")
        #expect(url.baseURL == "rtsp://192.168.1.42/h264Preview_01_sub")
        #expect(url.authorization == "Basic " + Data("admin:secret".utf8).base64EncodedString())
        #expect(throws: (any Error).self) { try RTSPURL("http://example.com/stream") }
        #expect(throws: (any Error).self) { try RTSPURL("rtsp:///nohost") }
    }

    @Test("SDP parser extracts the H.264 track, control URL and parameter sets")
    func sdpParsing() throws {
        let sps = Data([0x67, 0x42, 0x00, 0x1F])
        let pps = Data([0x68, 0xCE, 0x3C, 0x80])
        let sdp = [
            "v=0",
            "o=- 0 0 IN IP4 192.168.1.42",
            "s=Media Server",
            "t=0 0",
            "m=audio 0 RTP/AVP 97",
            "a=rtpmap:97 MPEG4-GENERIC/16000",
            "a=control:trackID=1",
            "m=video 0 RTP/AVP 96",
            "a=rtpmap:96 H264/90000",
            "a=fmtp:96 packetization-mode=1; sprop-parameter-sets=\(sps.base64EncodedString()),\(pps.base64EncodedString()); profile-level-id=42001F",
            "a=framesize:96 640-360",
            "a=control:trackID=0",
            "",
        ].joined(separator: "\r\n")

        let info = try #require(SDPParser.parse(sdp))
        #expect(info.payloadType == 96)
        #expect(info.clockRate == 90000)
        #expect(info.control == "trackID=0")
        #expect(info.width == 640)
        #expect(info.height == 360)
        #expect(info.sps == [sps])
        #expect(info.pps == [pps])

        let audioOnly = "v=0\r\nm=audio 0 RTP/AVP 97\r\na=rtpmap:97 MPEG4-GENERIC/16000\r\n"
        #expect(SDPParser.parse(audioOnly) == nil)
    }

    @Test("depacketizer reassembles STAP-A, single NAL and FU-A packets")
    func depacketization() throws {
        let sps = Data([0x67, 0x42, 0x00, 0x1F, 0xAA, 0xBB])
        let pps = Data([0x68, 0xCE, 0x3C, 0x80])
        var large = Data([0x65])
        large.append(Data(repeating: 0x5A, count: 3000))
        let small = Data([0x41, 0x9A, 0x01, 0x02])

        var sequence: UInt16 = 1
        var depacketizer = H264Depacketizer()

        // STAP-A carrying SPS + PPS.
        var stapPayload = Data([24])
        for nal in [sps, pps] {
            let length = UInt16(nal.count)
            stapPayload.append(UInt8(length >> 8))
            stapPayload.append(UInt8(length & 0xFF))
            stapPayload.append(nal)
        }
        let stapPacket = RTPTestPacketizer.packet(payload: stapPayload, marker: false, timestamp: 100, sequence: sequence)
        sequence &+= 1
        let stapOptional = depacketizer.push(stapPacket)
        let stapResult = try #require(stapOptional)
        #expect(stapResult.nalUnits == [sps, pps])
        #expect(!stapResult.endOfAccessUnit)

        // FU-A for the large NAL, then a single-NAL packet for the small one; marker on the last packet.
        let packets = RTPTestPacketizer.packets(for: [large, small], timestamp: 100, sequenceStart: &sequence)
        var output: [Data] = []
        var lastTimestamp: UInt32 = 0
        var sawEnd = false
        for packet in packets {
            guard let result = depacketizer.push(packet) else { continue }
            output += result.nalUnits
            lastTimestamp = result.timestamp
            if result.endOfAccessUnit { sawEnd = true }
        }
        #expect(output == [large, small])
        #expect(sawEnd)
        #expect(lastTimestamp == 100)
        #expect(depacketizer.push(Data([0x00, 0x01, 0x02])) == nil) // not RTP
    }

    @Test("VideoToolbox decoder turns an encoded H.264 stream into pixel buffers")
    func videoToolboxRoundTrip() throws {
        let stream = try H264TestEncoder.makeStream()
        #expect(stream.accessUnits.count == 4)

        let decoder = H264Decoder()
        // Parameter sets from the SDP configure the decoder and produce no frame.
        #expect(try decoder.decode(accessUnit: [stream.sps, stream.pps]).isEmpty)
        #expect(decoder.dimensions?.width == 640)
        #expect(decoder.dimensions?.height == 360)

        var frames: [CVPixelBuffer] = []
        for accessUnit in stream.accessUnits {
            frames += try decoder.decode(accessUnit: accessUnit)
        }
        #expect(frames.count == stream.accessUnits.count)
        let first = try #require(frames.first)
        #expect(CVPixelBufferGetWidth(first) == 640)
        #expect(CVPixelBufferGetHeight(first) == 360)
        #expect(CVPixelBufferGetPixelFormatType(first) == kCVPixelFormatType_32BGRA)
    }

    @Test("mock RTSP camera → TCP-interleaved RTP → H.264 decode, end to end")
    func rtspEndToEnd() async throws {
        let stream = try H264TestEncoder.makeStream(frameCount: 3)

        var sequence: UInt16 = 1
        var timestamp: UInt32 = 90000
        var rtpPackets: [Data] = []
        for (index, accessUnit) in stream.accessUnits.enumerated() {
            // Repeat SPS/PPS in-band on the first access unit; later units carry slices only.
            let nals = index == 0 ? [stream.sps, stream.pps] + accessUnit : accessUnit
            rtpPackets += RTPTestPacketizer.packets(for: nals, timestamp: timestamp, sequenceStart: &sequence)
            timestamp += 3000
        }

        let camera = try MockRTSPCamera(sps: stream.sps, pps: stream.pps, rtpPackets: rtpPackets)
        let port = try await camera.start()
        defer { camera.stop() }

        let client = RTSPClient(url: try RTSPURL("rtsp://127.0.0.1:\(port)/cam"))
        defer { client.stop() }
        let info = try await client.start()
        #expect(info.payloadType == 96)
        #expect(info.control == "trackID=0")
        #expect(info.sps == [stream.sps])
        #expect(info.pps == [stream.pps])

        let decoder = H264Decoder()
        var depacketizer = H264Depacketizer()
        var accessUnit: [Data] = []
        var frames = 0
        var accessUnitsSeen = 0

        while let packet = try await client.nextPacket() {
            guard let result = depacketizer.push(packet) else { continue }
            accessUnit += result.nalUnits
            if result.endOfAccessUnit {
                accessUnitsSeen += 1
                frames += try decoder.decode(accessUnit: accessUnit).count
                accessUnit = []
                if accessUnitsSeen == stream.accessUnits.count { break }
            }
        }

        #expect(accessUnitsSeen == stream.accessUnits.count)
        #expect(frames == stream.accessUnits.count)
        #expect(decoder.dimensions?.width == 640)
        #expect(decoder.dimensions?.height == 360)
    }
}
