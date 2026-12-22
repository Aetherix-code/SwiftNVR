import AVFoundation
import Foundation
import SwiftNVRKit

/// Plays decoded live audio for one camera through AVAudioEngine / AVAudioPlayerNode.
/// All engine work runs on a private serial queue so the UI and video pipeline are never blocked.
final class LiveAudioPlayer: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let queue = DispatchQueue(label: "app.swiftnvr.live-audio")

    private var format: AVAudioFormat?
    private var muted: Bool
    private var volume: Float

    init(muted: Bool, volume: Float) {
        self.muted = muted
        self.volume = volume
    }

    func enqueue(_ chunk: AudioChunk) {
        guard !chunk.isEmpty else { return }
        queue.async { [weak self] in
            self?.handleEnqueue(chunk)
        }
    }

    private func handleEnqueue(_ chunk: AudioChunk) {
        let chunkFormat: AVAudioFormat
        if let format {
            guard format.sampleRate == chunk.sampleRate,
                  Int(format.channelCount) == chunk.channelCount else { return }
            chunkFormat = format
        } else {
            guard let created = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: chunk.sampleRate,
                channels: AVAudioChannelCount(chunk.channelCount),
                interleaved: false
            ) else { return }
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: created)
            format = created
            chunkFormat = created
        }

        let frameCount = chunk.frameCount
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: chunkFormat,
            frameCapacity: AVAudioFrameCount(frameCount)
        ) else { return }
        buffer.frameLength = AVAudioFrameCount(frameCount)

        if let destinations = buffer.floatChannelData {
            let byteCount = frameCount * MemoryLayout<Float>.size
            for channel in 0..<min(chunk.channelCount, Int(chunkFormat.channelCount)) {
                chunk.channels[channel].withUnsafeBytes { raw in
                    guard raw.count >= byteCount,
                          let source = raw.bindMemory(to: Float.self).baseAddress else { return }
                    destinations[channel].update(from: source, count: frameCount)
                }
            }
        }

        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                return
            }
        }
        player.volume = muted ? 0 : volume
        if !player.isPlaying { player.play() }
        player.scheduleBuffer(buffer, completionHandler: nil)
    }

    func setMuted(_ muted: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.muted = muted
            self.player.volume = muted ? 0 : self.volume
        }
    }

    func setVolume(_ volume: Float) {
        queue.async { [weak self] in
            guard let self else { return }
            self.volume = volume
            if !self.muted {
                self.player.volume = volume
            }
        }
    }

    /// Drops buffered audio (e.g. when leaving the camera view) and pauses playback.
    func reset() {
        queue.async { [weak self] in
            guard let self else { return }
            self.player.stop()
            if self.engine.isRunning {
                self.engine.pause()
            }
        }
    }
}
