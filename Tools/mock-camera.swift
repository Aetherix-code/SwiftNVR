#!/usr/bin/env swift
//
//  mock-camera.swift — a tiny local RTSP test camera for developing SwiftNVR without hardware.
//
//  Usage:  swift Tools/mock-camera.swift
//
//  It prints an rtsp:// URL. Add it in SwiftNVR via "Add manually…" (or the Add camera flow)
//  and point it at 127.0.0.1. The stream is a synthetic H.264 substream (640×360) with a moving
//  box and large "EXIT 42" text so Apple Vision has something to recognize. Everything here uses
//  Apple frameworks only: VideoToolbox for encoding, Network.framework for RTSP/RTP.

import AppKit
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import Network
import VideoToolbox

// MARK: - Frame generation + H.264 encoding

final class FrameEncoder: @unchecked Sendable {
    private let lock = NSLock()
    private var buffers: [CMSampleBuffer] = []

    struct Stream {
        let sps: Data
        let pps: Data
        let accessUnits: [[Data]]
    }

    func makeStream(frameCount: Int = 10) -> Stream? {
        let width = 640
        let height = 360
        var session: VTCompressionSession?
        let created = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session
        )
        guard created == noErr, let session else { return nil }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTCompressionSessionPrepareToEncodeFrames(session)

        for index in 0..<frameCount {
            guard let pixels = makePixelBuffer(width: width, height: height, index: index) else { continue }
            _ = VTCompressionSessionEncodeFrame(
                session, imageBuffer: pixels,
                presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: 15),
                duration: CMTime(value: 1, timescale: 15),
                frameProperties: nil, infoFlagsOut: nil
            ) { [weak self] status, _, sampleBuffer in
                guard status == noErr, let sampleBuffer, let self else { return }
                self.lock.lock()
                self.buffers.append(sampleBuffer)
                self.lock.unlock()
            }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)

        var collected: [CMSampleBuffer] = []
        for _ in 0..<100 {
            lock.lock()
            collected = buffers
            lock.unlock()
            if collected.count >= frameCount { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard let first = collected.first else { return nil }
        let (sps, pps, _) = Self.parse(first)
        guard let sps, let pps else { return nil }

        var accessUnits: [[Data]] = []
        for buffer in collected {
            let (_, _, nals) = Self.parse(buffer)
            if !nals.isEmpty { accessUnits.append(nals) }
        }
        return Stream(sps: sps, pps: pps, accessUnits: accessUnits)
    }

    private func makePixelBuffer(width: Int, height: Int, index: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else { return nil }

        // Dusk-like background with a slow colour shift so preview frames visibly move.
        let phase = CGFloat(index % 10) / 10.0
        context.setFillColor(CGColor(red: 0.08 + 0.12 * phase, green: 0.12 + 0.10 * phase, blue: 0.26, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.10, green: 0.13, blue: 0.16, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: 110))

        // Moving "person-like" white box.
        context.setFillColor(CGColor(red: 0.95, green: 0.9, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 40 + 50 * (index % 10), y: 30, width: 70, height: 110))

        // Sign with large text for Apple Vision's text recognizer.
        context.setFillColor(CGColor(red: 0.93, green: 0.91, blue: 0.86, alpha: 1))
        context.fill(CGRect(x: 90, y: 200, width: 460, height: 130))
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 92, nil)
        let textAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: CGColor(red: 0.02, green: 0.02, blue: 0.02, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "EXIT 42", attributes: textAttributes))
        context.textPosition = CGPoint(x: 112, y: 228)
        CTLineDraw(line, context)
        return buffer
    }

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

// MARK: - RTP packetization

func rtpPacket(payload: Data, marker: Bool, timestamp: UInt32, sequence: UInt16, payloadType: UInt8 = 96) -> Data {
    var packet = Data()
    packet.append(0x80)
    packet.append((marker ? 0x80 : 0x00) | (payloadType & 0x7F))
    packet.append(UInt8(sequence >> 8))
    packet.append(UInt8(sequence & 0xFF))
    packet.append(UInt8((timestamp >> 24) & 0xFF))
    packet.append(UInt8((timestamp >> 16) & 0xFF))
    packet.append(UInt8((timestamp >> 8) & 0xFF))
    packet.append(UInt8(timestamp & 0xFF))
    packet.append(contentsOf: [UInt8](repeating: 0, count: 4)) // SSRC
    packet.append(payload)
    return packet
}

/// Packetizes each access unit into RTP packets (single NAL, FU-A for large NALs) and groups them.
func packetize(_ stream: FrameEncoder.Stream) -> [[Data]] {
    var sequence: UInt16 = 1
    var result: [[Data]] = []
    for (unitIndex, accessUnit) in stream.accessUnits.enumerated() {
        let nals = unitIndex == 0 ? [stream.sps, stream.pps] + accessUnit : accessUnit
        let timestamp = UInt32(90000 + unitIndex * 6000)
        var packets: [Data] = []
        for (nalIndex, nal) in nals.enumerated() {
            let isLastNAL = nalIndex == nals.count - 1
            let bytes = [UInt8](nal)
            if bytes.count <= 1200 {
                packets.append(rtpPacket(payload: nal, marker: isLastNAL, timestamp: timestamp, sequence: sequence))
                sequence &+= 1
                continue
            }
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
                packets.append(rtpPacket(payload: payload, marker: isLastNAL && isEnd, timestamp: timestamp, sequence: sequence))
                sequence &+= 1
                offset = end
            }
        }
        result.append(packets)
    }
    return result
}

// MARK: - RTSP server

final class MockCamera: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "app.swiftnvr.mockcamera")
    private let sps: Data
    private let pps: Data
    private let units: [[Data]]
    private let lock = NSLock()
    private var connections: [NWConnection] = []

    init(sps: Data, pps: Data, units: [[Data]]) throws {
        self.sps = sps
        self.pps = pps
        self.units = units
        self.listener = try NWListener(using: .tcp, on: .any)
    }

    func start() -> Int {
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state, let self, let port = self.listener.port?.rawValue {
                print("Mock camera ready: rtsp://127.0.0.1:\(port)/cam")
                print("Add it in SwiftNVR via Add camera → Add manually… (use this Mac's H.264 substream). Ctrl+C to stop.")
                fflush(stdout)
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.lock.lock()
            self.connections.append(connection)
            self.lock.unlock()
            connection.start(queue: self.queue)
            self.receive(connection, buffer: Data())
        }
        listener.start(queue: queue)
        return 0
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, error == nil, !isComplete else { return }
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
            guard let requestLine = lines.first, let method = requestLine.split(separator: " ").first.map(String.init) else { continue }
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
        for key in merged.keys.sorted() { lines.append("\(key): \(merged[key]!)") }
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
                "v=0", "o=- 0 0 IN IP4 127.0.0.1", "s=SwiftNVR Mock Camera", "t=0 0", "a=control:*",
                "m=video 0 RTP/AVP 96", "a=rtpmap:96 H264/90000",
                "a=fmtp:96 packetization-mode=1; sprop-parameter-sets=\(sps.base64EncodedString()),\(pps.base64EncodedString())",
                "a=framesize:96 640-360", "a=control:trackID=0", "",
            ].joined(separator: "\r\n")
            respond(connection, cseq: cseq, headers: ["Content-Type": "application/sdp"], body: Data(sdp.utf8))
        case "SETUP":
            respond(connection, cseq: cseq, headers: ["Transport": "RTP/AVP/TCP;unicast;interleaved=0-1", "Session": "12345678;timeout=60"])
        case "PLAY":
            respond(connection, cseq: cseq, headers: ["Session": "12345678", "Range": "npt=0.000-"])
            print("PLAY received — streaming")
            fflush(stdout)
            stream(connection)
        case "TEARDOWN":
            respond(connection, cseq: cseq)
            connection.cancel()
        default:
            respond(connection, cseq: cseq)
        }
    }

    private func stream(_ connection: NWConnection) {
        let units = self.units
        let queue = self.queue
        DispatchQueue.global().async {
            var cycle = 0
            while true {
                cycle += 1
                for unit in units {
                    // Send one access unit as interleaved RTP frames.
                    let group = DispatchGroup()
                    var failed = false
                    for packet in unit {
                        var frame = Data([0x24, 0x00, UInt8((packet.count >> 8) & 0xFF), UInt8(packet.count & 0xFF)])
                        frame.append(packet)
                        group.enter()
                        queue.async {
                            connection.send(content: frame, completion: .contentProcessed { error in
                                if error != nil { failed = true }
                                group.leave()
                            })
                        }
                    }
                    group.wait()
                    if failed {
                        print("Client send failed — stream loop stopped")
                        fflush(stdout)
                        return
                    }
                    Thread.sleep(forTimeInterval: 1.0 / 15.0)
                }
                if cycle % 20 == 0 {
                    print("Streaming… (\(cycle) cycles)")
                    fflush(stdout)
                }
            }
        }
    }
}

// MARK: - Main

let encoder = FrameEncoder()
guard let stream = encoder.makeStream() else {
    fputs("Failed to encode the mock H.264 stream.\n", stderr)
    exit(1)
}
let units = packetize(stream)
let camera = try MockCamera(sps: stream.sps, pps: stream.pps, units: units)
_ = camera.start()
RunLoop.main.run()
