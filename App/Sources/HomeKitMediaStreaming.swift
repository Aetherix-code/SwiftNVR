import CoreMedia
import Foundation
import OSLog
import SwiftNVRKit

private let liveMediaLog = Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "HomeKitLiveMedia")

/// Thread-safe fan-out from the camera pipelines' encoded video/audio taps to all currently
/// active HomeKit legacy RTP stream sessions for each camera (multiple CameraRTPStreamManagement
/// slots may be streaming concurrently).
///
/// The taps run synchronously on the RTSP reader task, so this router only takes a short lock,
/// caches H.264 parameter sets and enqueues into the active streams' bounded working queues;
/// scaling/encoding (for transcoded live view) and packetization/SRTP happen off the reader task.
final class HomeKitMediaRouter: @unchecked Sendable {
    private let lock = NSLock()
    private var sinks: [String: [String: HomeKitCameraStreamSink]] = [:]
    private var pumps: [String: HomeKitFrameDeliveryPump] = [:]
    private var sps: [String: Data] = [:]
    private var pps: [String: Data] = [:]
    private var gopCaches: [String: HAPLiveGOPCache] = [:]

    /// Installs, replaces or removes the stream sink identified by `id` (the HAP stream slot) for
    /// one camera. Multiple slots for the same camera stream concurrently.
    func setSink(_ sink: HomeKitCameraStreamSink?, id: String, for cameraID: String) {
        lock.lock()
        if let sink {
            sinks[cameraID, default: [:]][id] = sink
        } else if var cameraSinks = sinks[cameraID] {
            cameraSinks.removeValue(forKey: id)
            if cameraSinks.isEmpty {
                sinks.removeValue(forKey: cameraID)
            } else {
                sinks[cameraID] = cameraSinks
            }
        }
        lock.unlock()
    }

    /// Installs a pass-through sink and replays the camera's current GOP to it, atomically so
    /// no live frame can get ahead of the replay. Returns the number of frames replayed.
    func setPassThroughSink(_ sink: HomeKitCameraStreamSink, id: String, for cameraID: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        sinks[cameraID, default: [:]][id] = sink
        let replay = gopCaches[cameraID]?.replayFrames(now: ProcessInfo.processInfo.systemUptime) ?? []
        sink.replayVideo(replay)
        return replay.count
    }

    func cachedParameterSets(for cameraID: String) -> HAPLegacyH264ParameterSets? {
        lock.lock()
        defer { lock.unlock() }
        guard let sps = sps[cameraID], let pps = pps[cameraID] else { return nil }
        return HAPLegacyH264ParameterSets(sps: sps, pps: pps)
    }

    func removeAll() {
        lock.lock()
        let active = sinks.values.flatMap { $0.values }
        let activePumps = Array(pumps.values)
        sinks.removeAll()
        pumps.removeAll()
        sps.removeAll()
        pps.removeAll()
        gopCaches.removeAll()
        lock.unlock()
        for pump in activePumps { pump.stop() }
        for sink in active { sink.stop() }
    }

    func handleVideo(cameraID: String, frame: EncodedVideoFrame) {
        lock.lock()
        // Parameter sets are normally emitted once at stream start and on keyframes; avoid
        // scanning every access unit for SPS/PPS once they are cached.
        if frame.isKeyframe || sps[cameraID] == nil || pps[cameraID] == nil {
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
        }
        gopCaches[cameraID, default: HAPLiveGOPCache()].append(
            HAPLegacyVideoAccessUnit(
                nalUnits: frame.nalUnits,
                timestamp: frame.timestamp,
                isKeyframe: frame.isKeyframe
            ),
            now: ProcessInfo.processInfo.systemUptime
        )
        let currentSinks = sinks[cameraID].map { Array($0.values) } ?? []
        lock.unlock()
        for sink in currentSinks {
            sink.pushVideo(frame)
        }
    }

    /// Delivers a decoded camera frame to the active live streams (when they transcode) and the
    /// HKSV recording pipeline. Frames are handled in order on a per-camera serial pump; frames
    /// targeting the same output size (for example HKSV + a live stream) are scaled once and
    /// shared across consumers.
    func handleDecodedVideo(
        cameraID: String,
        pixelBuffer: CVPixelBuffer,
        timestamp: CMTime,
        hksv: HKSVRecordingPipeline?
    ) {
        lock.lock()
        // Pass-through streams consume encoded video via handleVideo and need no decoded frames;
        // only include sinks that actually transcode so a pass-through-only session does not
        // wake the frame pump for every camera frame.
        let liveSinks: [HomeKitLiveSink]
        if let cameraSinks = sinks[cameraID] {
            liveSinks = cameraSinks.values.compactMap { sink -> HomeKitLiveSink? in
                guard let target = sink.videoTargetSize else { return nil }
                return HomeKitLiveSink(sink: sink, target: target)
            }
        } else {
            liveSinks = []
        }
        guard !liveSinks.isEmpty || hksv != nil else {
            lock.unlock()
            return
        }
        let pump: HomeKitFrameDeliveryPump
        if let existing = pumps[cameraID] {
            pump = existing
        } else {
            let created = HomeKitFrameDeliveryPump(cameraID: cameraID)
            pumps[cameraID] = created
            pump = created
        }
        lock.unlock()
        pump.enqueue(pixelBuffer: pixelBuffer, timestamp: timestamp, hksv: hksv, sinks: liveSinks)
    }

    /// True while any live HomeKit stream for the camera is active and may consume PCM audio.
    func hasAudioConsumers(cameraID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !(sinks[cameraID]?.isEmpty ?? true)
    }

    func handleAudio(cameraID: String, tap: AudioTapChunk) {
        lock.lock()
        guard let cameraSinks = sinks[cameraID] else {
            lock.unlock()
            return
        }
        let currentSinks = Array(cameraSinks.values)
        lock.unlock()
        for sink in currentSinks {
            sink.pushAudio(tap)
        }
    }
}

/// One active live sink and the output size it needs from the shared decoded-frame pump.
/// `target` is nil for pass-through streams (they consume encoded video via `pushVideo`).
struct HomeKitLiveSink {
    let sink: HomeKitCameraStreamSink
    let target: (width: Int, height: Int)?
}

/// Per-camera serial delivery of decoded frames to HKSV recording and live transcoding.
///
/// Keeping delivery on one serial queue preserves frame order for the recording pipeline and
/// lets consumers that target the same dimensions share one scaled NV12 frame.
final class HomeKitFrameDeliveryPump: @unchecked Sendable {
    private struct Job {
        let pixelBuffer: CVPixelBuffer
        let timestamp: CMTime
        let hksv: HKSVRecordingPipeline?
        let sinks: [HomeKitLiveSink]
    }

    private struct GateKey: Hashable {
        let pipeline: ObjectIdentifier
        let width: Int
        let height: Int
        let framesPerSecond: Double
    }

    private let queue: DispatchQueue
    private let lock = NSLock()
    private var jobs: [Job] = []
    private var scheduled = false
    private var stopped = false
    private var scalers: [String: HKSVFrameScaler] = [:]
    /// Per-target frame-rate gate owned by the serial pump (no locking needed). Dropped frames
    /// are rejected before the expensive scale step. The recording pipeline applies its own
    /// identical gate, so frames accepted here pass through there unchanged.
    private var hksvGates: [GateKey: FrameRateGate] = [:]
    private let maximumJobs = 8

    init(cameraID: String) {
        self.queue = DispatchQueue(label: "com.swiftnvr.hk-frame.\(cameraID)", qos: .userInitiated)
    }

    func enqueue(
        pixelBuffer: CVPixelBuffer,
        timestamp: CMTime,
        hksv: HKSVRecordingPipeline?,
        sinks: [HomeKitLiveSink]
    ) {
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        if jobs.count >= maximumJobs {
            jobs.removeFirst()
        }
        jobs.append(Job(
            pixelBuffer: pixelBuffer,
            timestamp: timestamp,
            hksv: hksv,
            sinks: sinks
        ))
        let shouldSchedule = !scheduled
        if shouldSchedule { scheduled = true }
        lock.unlock()
        guard shouldSchedule else { return }
        queue.async { [weak self] in
            self?.drain()
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        jobs.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    private func drain() {
        while true {
            lock.lock()
            if stopped || jobs.isEmpty {
                scheduled = false
                lock.unlock()
                return
            }
            let job = jobs.removeFirst()
            lock.unlock()
            process(job)
        }
    }

    private func process(_ job: Job) {
        var preparedBuffers: [String: CVPixelBuffer] = [:]
        func buffer(width: Int, height: Int, mode: HKSVFrameScalingMode) -> CVPixelBuffer? {
            let key = "\(width)x\(height)-\(mode.rawValue)"
            if let cached = preparedBuffers[key] { return cached }
            let result: CVPixelBuffer?
            if CVPixelBufferGetWidth(job.pixelBuffer) == width,
               CVPixelBufferGetHeight(job.pixelBuffer) == height {
                result = job.pixelBuffer
            } else {
                result = scale(job.pixelBuffer, width: width, height: height, mode: mode)
            }
            if let result { preparedBuffers[key] = result }
            return result
        }

        if let hksv = job.hksv {
            let configuration = hksv.configuration
            let gateKey = GateKey(
                pipeline: ObjectIdentifier(hksv),
                width: configuration.videoWidth,
                height: configuration.videoHeight,
                framesPerSecond: configuration.framesPerSecond
            )
            var gate = hksvGates[gateKey] ?? FrameRateGate()
            let accepted = gate.shouldAccept(job.timestamp, framesPerSecond: configuration.framesPerSecond)
            hksvGates[gateKey] = gate
            if accepted {
                let output = buffer(
                    width: configuration.videoWidth,
                    height: configuration.videoHeight,
                    mode: configuration.scalingMode
                ) ?? job.pixelBuffer
                hksv.feed(pixelBuffer: output, timestamp: job.timestamp)
            }
        }
        for live in job.sinks {
            guard let target = live.target else { continue }
            let output = buffer(width: target.width, height: target.height, mode: .letterbox) ?? job.pixelBuffer
            live.sink.pushDecodedVideo(pixelBuffer: output, timestamp: job.timestamp)
        }
    }

    private func scale(_ pixelBuffer: CVPixelBuffer, width: Int, height: Int, mode: HKSVFrameScalingMode) -> CVPixelBuffer? {
        let key = "\(width)x\(height)-\(mode.rawValue)"
        let scaler: HKSVFrameScaler
        if let existing = scalers[key] {
            scaler = existing
        } else {
            guard let created = try? HKSVFrameScaler(
                configuration: HKSVFrameScalerConfiguration(width: width, height: height, mode: mode)
            ) else { return nil }
            scalers[key] = created
            scaler = created
        }
        return try? scaler.scale(pixelBuffer)
    }
}

/// One active legacy RTP stream: an `AsyncStream` feeding `HAPLegacyStreamer.run`, the optional
/// Opus encoder converting the pipeline's decoded PCM chunks into 20 ms Opus frames, and the
/// optional live H.264 transcoder that scales/re-encodes decoded frames to the controller's
/// selected live resolution.
final class HomeKitCameraStreamSink: @unchecked Sendable {
    private let streamer: HAPLegacyStreamer
    private let audioEncoder: HAPAudioEncoder?
    private let videoTranscoder: HAPLegacyVideoTranscoder?
    private let talkback: ONVIFTalkbackBridge?
    private let pacer: HAPLegacyMediaPacer
    private let runTask: Task<Void, Never>
    private let lock = NSLock()
    private let audioLock = NSLock()
    private var stopped = false
    private var opusRepacketizer: HAPOpusPacketRepacketizer?
    private var repacketizerTimestamps: [CMTime?] = []

    /// Target pixel size of the active transcode session (nil for pass-through streams).
    var videoTargetSize: (width: Int, height: Int)? {
        guard let configuration = videoTranscoder?.configuration else { return nil }
        return (configuration.width, configuration.height)
    }

    var videoStatistics: HAPLegacyVideoTranscoderStatistics? {
        videoTranscoder?.currentStatistics()
    }

    init(
        streamer: HAPLegacyStreamer,
        audioEncoder: HAPAudioEncoder?,
        videoTranscoder: HAPLegacyVideoTranscoder? = nil,
        audioPacketTime: UInt8? = nil,
        talkback: ONVIFTalkbackBridge? = nil
    ) {
        self.streamer = streamer
        self.audioEncoder = audioEncoder
        self.videoTranscoder = videoTranscoder
        self.talkback = talkback
        if let audioEncoder, audioEncoder.codec == .opus, audioPacketTime == 30 {
            self.opusRepacketizer = HAPOpusPacketRepacketizer(framesPerPacket: 3)
        }
        // Leave room for brief decode/encode bursts while pacing both tracks on the same clock.
        let pacer = HAPLegacyMediaPacer(playoutDelay: 0.12)
        self.pacer = pacer
        let streamer = streamer
        let startedAt = ContinuousClock.now
        self.runTask = Task {
            var sentVideo = false
            var sentAudio = false
            for await sample in pacer.samples {
                if Task.isCancelled { break }
                switch sample {
                case .video(let accessUnit):
                    let packets = await streamer.sendVideo(accessUnit)
                    if !sentVideo, packets > 0 {
                        sentVideo = true
                        liveMediaLog.notice("First video sent after \(String(describing: ContinuousClock.now - startedAt), privacy: .public) keyframe=\(accessUnit.isKeyframe, privacy: .public)")
                    }
                case .audio(let audioFrame):
                    let packets = await streamer.sendAudio(audioFrame)
                    if !sentAudio, packets > 0 {
                        sentAudio = true
                        liveMediaLog.notice("First audio sent after \(String(describing: ContinuousClock.now - startedAt), privacy: .public)")
                    }
                }
            }
            await streamer.stop()
        }
    }

    deinit {
        stop()
    }

    /// Pass-through path: sends the camera's own H.264 access units unchanged.
    func pushVideo(_ frame: EncodedVideoFrame) {
        guard videoTranscoder == nil else { return }
        pacer.enqueue(.video(HAPLegacyVideoAccessUnit(
            nalUnits: frame.nalUnits,
            timestamp: frame.timestamp,
            isKeyframe: frame.isKeyframe
        )))
    }

    func replayVideo(_ frames: [HAPLegacyVideoAccessUnit]) {
        guard videoTranscoder == nil, !frames.isEmpty else { return }
        pacer.enqueueBacklog(frames)
    }

    /// Transcode path: scales/re-encodes the decoded frame to the controller's selected live
    /// video configuration and sends the resulting access units.
    func pushDecodedVideo(pixelBuffer: CVPixelBuffer, timestamp: CMTime) {
        guard let videoTranscoder else { return }
        videoTranscoder.enqueue(pixelBuffer: pixelBuffer, timestamp: timestamp) { [weak self] frame in
            self?.pacer.enqueue(.video(HAPLegacyVideoAccessUnit(
                nalUnits: frame.nalUnits,
                timestamp: frame.presentationTimestamp,
                isKeyframe: frame.isSyncSample
            )))
        }
    }

    func pushAudio(_ tap: AudioTapChunk) {
        audioLock.lock()
        defer { audioLock.unlock() }
        guard let audioEncoder, let frames = try? audioEncoder.encode(tap.chunk, timestamp: tap.timestamp) else { return }
        for frame in frames where frame.codec == .opus && !frame.data.isEmpty {
            if var repacketizer = opusRepacketizer {
                repacketizerTimestamps.append(frame.timestamp)
                let combined = repacketizer.push(frame.data)
                opusRepacketizer = repacketizer
                if let combined {
                    // The combined 30 ms Opus packet is presented at the timestamp of its first
                    // 10 ms frame, matching the RTP timestamp the streamer will derive from it.
                    let first = repacketizerTimestamps.removeFirst()
                    repacketizerTimestamps.removeFirst(min(2, repacketizerTimestamps.count))
                    pacer.enqueue(.audio(HAPLegacyAudioFrame(opusFrame: combined, timestamp: first)))
                }
            } else {
                pacer.enqueue(.audio(HAPLegacyAudioFrame(opusFrame: frame.data, timestamp: frame.timestamp)))
            }
        }
    }

    /// Applies a live reconfigure command without restarting the RTP/audio session.
    func reconfigure(video: HAPLegacySelectedVideoParameters?) {
        guard let video else { return }
        videoTranscoder?.reconfigure(selected: video)
    }

    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        lock.unlock()
        audioLock.lock()
        opusRepacketizer = nil
        repacketizerTimestamps.removeAll()
        audioLock.unlock()
        videoTranscoder?.stop()
        pacer.stop()
        runTask.cancel()
        let talkback = talkback
        Task {
            await talkback?.stop()
            await streamer.stop()
            let stats = await streamer.currentStatistics()
            liveMediaLog.notice("Live RTP stats videoFrames=\(stats.videoAccessUnitsSent, privacy: .public) keyframes=\(stats.videoKeyframesSent, privacy: .public) audioPackets=\(stats.audioPacketsSent, privacy: .public) videoGapsOver100ms=\(stats.videoGapsOver100ms, privacy: .public) audioGapsOver100ms=\(stats.audioGapsOver100ms, privacy: .public) rtcpDatagrams=\(stats.rtcpDatagramsReceived, privacy: .public) rtcpRejected=\(stats.rtcpDatagramsRejected, privacy: .public) protectionFailures=\(stats.protectionFailures, privacy: .public) talkbackPackets=\(stats.talkbackPacketsReceived, privacy: .public)")
        }
    }
}
