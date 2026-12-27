import CoreMedia
import Foundation
import SwiftNVRKit

/// Thread-safe fan-out from the camera pipelines' encoded video/audio taps to the currently
/// active HomeKit legacy RTP stream session for each camera.
///
/// The taps run synchronously on the RTSP reader task, so this router only takes a short lock,
/// caches H.264 parameter sets and enqueues the sample into the active stream's bounded
/// `AsyncStream`; packetization/SRTP happens on the streamer actor.
final class HomeKitMediaRouter: @unchecked Sendable {
    private let lock = NSLock()
    private var sinks: [String: HomeKitCameraStreamSink] = [:]
    private var sps: [String: Data] = [:]
    private var pps: [String: Data] = [:]

    func setSink(_ sink: HomeKitCameraStreamSink?, for cameraID: String) {
        lock.lock()
        if let sink {
            sinks[cameraID] = sink
        } else {
            sinks.removeValue(forKey: cameraID)
        }
        lock.unlock()
    }

    func cachedParameterSets(for cameraID: String) -> HAPLegacyH264ParameterSets? {
        lock.lock()
        defer { lock.unlock() }
        guard let sps = sps[cameraID], let pps = pps[cameraID] else { return nil }
        return HAPLegacyH264ParameterSets(sps: sps, pps: pps)
    }

    func removeAll() {
        lock.lock()
        let active = Array(sinks.values)
        sinks.removeAll()
        sps.removeAll()
        pps.removeAll()
        lock.unlock()
        for sink in active { sink.stop() }
    }

    func handleVideo(cameraID: String, frame: EncodedVideoFrame) {
        lock.lock()
        var updatedSPS: Data?
        var updatedPPS: Data?
        for nal in frame.nalUnits {
            guard let first = nal.first else { continue }
            switch first & 0x1F {
            case 7: updatedSPS = nal
            case 8: updatedPPS = nal
            default: break
            }
        }
        if let updatedSPS { sps[cameraID] = updatedSPS }
        if let updatedPPS { pps[cameraID] = updatedPPS }
        let sink = sinks[cameraID]
        lock.unlock()
        sink?.pushVideo(frame)
    }

    func handleAudio(cameraID: String, tap: AudioTapChunk) {
        lock.lock()
        let sink = sinks[cameraID]
        lock.unlock()
        sink?.pushAudio(tap)
    }
}

/// One active legacy RTP stream: an `AsyncStream` feeding `HAPLegacyStreamer.run`, plus the
/// optional Opus encoder converting the pipeline's decoded PCM chunks into 20 ms Opus frames.
final class HomeKitCameraStreamSink: @unchecked Sendable {
    private let streamer: HAPLegacyStreamer
    private let audioEncoder: HAPAudioEncoder?
    private let continuation: AsyncStream<HAPLegacyMediaSample>.Continuation
    private let runTask: Task<Void, Never>
    private let lock = NSLock()
    private var stopped = false

    init(streamer: HAPLegacyStreamer, audioEncoder: HAPAudioEncoder?) {
        self.streamer = streamer
        self.audioEncoder = audioEncoder
        let (stream, continuation) = AsyncStream.makeStream(
            of: HAPLegacyMediaSample.self,
            bufferingPolicy: .bufferingNewest(180)
        )
        self.continuation = continuation
        let streamer = streamer
        self.runTask = Task {
            await streamer.run(stream)
        }
    }

    deinit {
        stop()
    }

    func pushVideo(_ frame: EncodedVideoFrame) {
        continuation.yield(.video(HAPLegacyVideoAccessUnit(
            nalUnits: frame.nalUnits,
            timestamp: frame.timestamp,
            isKeyframe: frame.isKeyframe
        )))
    }

    func pushAudio(_ tap: AudioTapChunk) {
        guard let audioEncoder, let frames = try? audioEncoder.encode(tap.chunk, timestamp: tap.timestamp) else { return }
        for frame in frames where frame.codec == .opus && !frame.data.isEmpty {
            continuation.yield(.audio(HAPLegacyAudioFrame(opusFrame: frame.data, timestamp: frame.timestamp)))
        }
    }

    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        lock.unlock()
        continuation.finish()
        runTask.cancel()
        Task { await streamer.stop() }
    }
}
