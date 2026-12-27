import CoreMedia
import CoreVideo
import Foundation
import Network
import Testing
@testable import SwiftNVRKit

/// All HKSV recording tests run serially: VideoToolbox and AVFoundation share a finite pool of
/// hardware encoder/decoder sessions, so serializing keeps the suite deterministic and avoids
/// starving the rest of the package's parallel tests.
@Suite(.serialized)
struct HKSVRecordingTests {}

// MARK: - Collectors

final class HKSVRecordingCollector<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []

    func append(_ value: Value) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }

    var values: [Value] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.count
    }
}

// MARK: - Synthetic media

let hksvRecordingBaseDate = Date(timeIntervalSince1970: 1_800_000_000)
let hksvRecordingCameraKey = Data(repeating: 0x5A, count: 32)
let hksvRecordingKeyNumber: UInt64 = 0x0011_2233_4455

func hksvRecordingContentKey() -> HAPCMAFContentKey {
    HAPCMAFContentKey(cameraKey: hksvRecordingCameraKey, keyNumber: hksvRecordingKeyNumber)
}

/// 20 ms of a 440 Hz mono sine wave as non-interleaved Float32 PCM.
func hksvRecordingSineChunk(
    sampleIndex: Int,
    frameCount: Int = 480,
    sampleRate: Double = 24_000,
    frequency: Double = 440,
    amplitude: Float = 0.25
) -> AudioChunk {
    var samples = [Float](repeating: 0, count: frameCount)
    for index in 0..<frameCount {
        samples[index] = amplitude * Float(sin(Double(sampleIndex + index) * 2 * .pi * frequency / sampleRate))
    }
    let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
    return AudioChunk(sampleRate: sampleRate, channels: [data], frameCount: frameCount)
}

/// Creates a pipeline anchored at `hksvRecordingBaseDate` with media time zero.
func hksvRecordingMakePipeline(
    configuration: HKSVRecordingConfiguration,
    anchor: Date = hksvRecordingBaseDate
) throws -> HKSVRecordingPipeline {
    try HKSVRecordingPipeline(
        configuration: configuration,
        anchor: HKSVWallClockAnchor(wallClock: anchor, mediaTime: .zero)
    )
}

/// Feeds `seconds` of synthetic 30 fps BGRA video and 24 kHz mono sine audio (20 ms chunks) whose
/// camera timeline starts at zero; the pipeline's current anchor maps zero to wall-clock time.
func hksvRecordingFeedSynthetic(
    _ pipeline: HKSVRecordingPipeline,
    seconds: Double,
    sourceWidth: Int = 640,
    sourceHeight: Int = 360,
    audioSampleRate: Double = 24_000
) async throws {
    let framesPerSecond = 30
    let frameCount = Int((seconds * Double(framesPerSecond)).rounded())
    let audioFrameCount = Int(audioSampleRate / 50) // 20 ms
    let totalAudioChunks = Int((seconds * 50).rounded())
    var audioChunkIndex = 0

    for frameIndex in 0..<frameCount {
        let pixelBuffer = hksvMakePixelBuffer(width: sourceWidth, height: sourceHeight, frameIndex: frameIndex)
        let mediaTime = CMTime(value: CMTimeValue(frameIndex * 3_000), timescale: 90_000)
        try await pipeline.ingest(pixelBuffer: pixelBuffer, timestamp: mediaTime)

        // Feed every 20 ms audio chunk that ends at or before this frame's display time.
        let frameEnd = Double(frameIndex + 1) / Double(framesPerSecond)
        while audioChunkIndex < totalAudioChunks,
              Double(audioChunkIndex + 1) * 0.02 <= frameEnd + 1e-9 {
            let chunk = hksvRecordingSineChunk(
                sampleIndex: audioChunkIndex * audioFrameCount,
                frameCount: audioFrameCount,
                sampleRate: audioSampleRate
            )
            let timestamp = CMTime(
                value: CMTimeValue(audioChunkIndex * audioFrameCount),
                timescale: CMTimeScale(audioSampleRate)
            )
            try await pipeline.ingest(audio: chunk, timestamp: timestamp)
            audioChunkIndex += 1
        }
    }
    while audioChunkIndex < totalAudioChunks {
        let chunk = hksvRecordingSineChunk(
            sampleIndex: audioChunkIndex * audioFrameCount,
            frameCount: audioFrameCount,
            sampleRate: audioSampleRate
        )
        let timestamp = CMTime(
            value: CMTimeValue(audioChunkIndex * audioFrameCount),
            timescale: CMTimeScale(audioSampleRate)
        )
        try await pipeline.ingest(audio: chunk, timestamp: timestamp)
        audioChunkIndex += 1
    }
}

// MARK: - Segment helpers

/// Base media decode time (`tfdt`) of the first track fragment in a CMAF media segment, in the
/// track's media timescale ticks. Returns nil when the segment has no `moof`/`traf`/`tfdt`.
func hksvRecordingFirstTFDTTicks(in segmentData: Data) -> UInt64? {
    let boxes = HKSVFMP4.parseBoxes(in: segmentData)
    guard let moof = boxes.first(where: { $0.type == "moof" }),
          let traf = HKSVFMP4.childBoxes(of: moof, in: segmentData).first(where: { $0.type == "traf" }),
          let tfdt = HKSVFMP4.childBoxes(of: traf, in: segmentData).first(where: { $0.type == "tfdt" }) else {
        return nil
    }
    let bytes = [UInt8](segmentData)
    let payloadStart = tfdt.payloadRange.lowerBound
    guard payloadStart + 4 <= bytes.count else { return nil }
    let version = bytes[payloadStart]
    var value: UInt64 = 0
    if version == 1 {
        guard payloadStart + 12 <= bytes.count else { return nil }
        for index in 0..<8 {
            value = (value << 8) | UInt64(bytes[payloadStart + 4 + index])
        }
    } else {
        guard payloadStart + 8 <= bytes.count else { return nil }
        for index in 0..<4 {
            value = (value << 8) | UInt64(bytes[payloadStart + 4 + index])
        }
    }
    return value
}

// MARK: - Loopback HTTP server (for HKSVClipUploader tests)

final class HKSVRecordingLoopbackHTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<UInt16, Error>?

        init(_ continuation: CheckedContinuation<UInt16, Error>) {
            self.continuation = continuation
        }

        func resume(_ result: Result<UInt16, Error>) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            if let pending { pending.resume(with: result) }
        }
    }

    private let lock = NSLock()
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.swiftnvr.tests.hksv-recording-loopback-http")
    private var recorded: [Request] = []
    private var responder: (@Sendable (Request) -> Int)?

    func start(responder: @escaping @Sendable (Request) -> Int = { _ in 201 }) async throws -> UInt16 {
        lock.withLock { self.responder = responder }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let newListener = try NWListener(using: parameters)
        listener = newListener
        let queue = self.queue
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = Once(continuation)
            newListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let rawPort = newListener.port?.rawValue {
                        once.resume(.success(rawPort))
                    } else {
                        once.resume(.failure(HAPCMAFError.transportFailure("listener has no port")))
                    }
                case .failed(let error):
                    once.resume(.failure(error))
                case .cancelled:
                    once.resume(.failure(HAPCMAFError.transportFailure("listener cancelled")))
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                connection.start(queue: queue)
                self.receive(on: connection, buffer: Data())
            }
            newListener.start(queue: queue)
        }
        return port
    }

    func stop() {
        lock.lock()
        let current = listener
        listener = nil
        lock.unlock()
        current?.cancel()
    }

    func requests() -> [Request] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else {
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let data { accumulated.append(data) }
            if let request = Self.parseRequest(from: accumulated) {
                let status = self.record(request)
                let response = "HTTP/1.1 \(status) \(status == 201 ? "Created" : "OK")\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            } else if isComplete {
                connection.cancel()
            } else {
                self.receive(on: connection, buffer: accumulated)
            }
        }
    }

    private func record(_ request: Request) -> Int {
        lock.lock()
        recorded.append(request)
        let handler = responder
        lock.unlock()
        return handler?(request) ?? 201
    }

    private static func parseRequest(from data: Data) -> Request? {
        let terminator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let headerRange = data.range(of: terminator) else { return nil }
        let head = String(decoding: data[data.startIndex..<headerRange.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let requestLine = lines.removeFirst().split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = headerRange.upperBound
        guard data.endIndex - bodyStart >= contentLength else { return nil }
        let body = Data(data[bodyStart..<(bodyStart + contentLength)])
        return Request(
            method: String(requestLine[0]),
            path: String(requestLine[1]),
            headers: headers,
            body: body
        )
    }
}
