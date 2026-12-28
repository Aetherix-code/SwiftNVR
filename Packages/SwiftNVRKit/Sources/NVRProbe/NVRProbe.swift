import Foundation
import SwiftNVRKit

/// Command-line probe for IP cameras: checks RTSP authentication, SDP, H.264 decoding and
/// reports what SwiftNVR will be able to do with the stream.
///
///     swift run nvr-probe rtsp://user:pass@192.168.1.50/stream1
@main
struct NVRProbe {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "--discover" {
            print("Searching the local network for cameras (ONVIF WS-Discovery + Bonjour)…")
            let found = await CameraDiscovery.discover(timeout: 3.0)
            if found.isEmpty {
                print("No cameras found. Check that the Mac and cameras are on the same network, or enter the URL manually.")
            }
            for camera in found {
                let port = camera.port.map { ":\($0)" } ?? ""
                print("• \(camera.name) — \(camera.host)\(port) [\(camera.source)]\(camera.suggestedBrandID.map { " preset: \($0)" } ?? "")")
                if let details = camera.details, !details.isEmpty {
                    print("    \(details)")
                }
            }
            return
        }
        guard let raw = arguments.first else {
            print("usage: nvr-probe <rtsp-url> | nvr-probe --discover")
            exit(2)
        }

        let url: RTSPURL
        do {
            url = try RTSPURL(raw)
        } catch {
            print("Invalid URL: \(error.localizedDescription)")
            exit(2)
        }

        let credentials = url.username.map { "\($0):•••@" } ?? ""
        print("Probing rtsp://\(credentials)\(url.host):\(url.port)\(url.path)")

        let client = RTSPClient(url: url)
        do {
            let info = try await client.start()
            print("✓ RTSP handshake succeeded — authentication accepted")
            print("  Video: \(info.codec.displayName) payload type \(info.payloadType), clock \(info.clockRate), control \(info.control ?? "-")")
            if info.codec == .h265 {
                print("  Size: \(info.width.map(String.init) ?? "?")×\(info.height.map(String.init) ?? "?") · VPS/SPS/PPS in SDP: \(info.vps.count)/\(info.sps.count)/\(info.pps.count)")
            } else {
                print("  Size: \(info.width.map(String.init) ?? "?")×\(info.height.map(String.init) ?? "?") · SPS/PPS in SDP: \(info.sps.count)/\(info.pps.count)")
            }
            if let audio = info.audio {
                print("  Audio: AAC payload type \(audio.payloadType), \(audio.clockRate) Hz, \(audio.channels) ch, control \(audio.control ?? "-"), config \(audio.config?.count ?? 0) byte(s)")
            } else {
                print("  Audio: none in SDP (or audio SETUP was rejected)")
            }

            var h264Depacketizer = info.codec == .h264 ? H264Depacketizer() : nil
            var h265Depacketizer = info.codec == .h265 ? H265Depacketizer(payloadType: UInt8(info.payloadType)) : nil
            let h264Decoder = info.codec == .h264 ? H264Decoder() : nil
            let h265Decoder = info.codec == .h265 ? H265Decoder() : nil
            let parameterSets = info.vps + info.sps + info.pps
            if !parameterSets.isEmpty {
                if let h264Decoder {
                    _ = try? h264Decoder.decode(accessUnit: parameterSets)
                } else if let h265Decoder {
                    _ = try? h265Decoder.decode(accessUnit: parameterSets)
                }
            }
            var audioDepacketizer = info.audio.map {
                AACDepacketizer(payloadType: $0.payloadType, sizeLength: $0.sizeLength, indexLength: $0.indexLength, indexDeltaLength: $0.indexDeltaLength)
            }
            let audioDecoder = info.audio.flatMap {
                AACDecoder(sampleRate: $0.clockRate, channels: $0.channels, config: $0.config)
            }

            var packets = 0
            var accessUnits = 0
            var frames = 0
            var audioPackets = 0
            var audioFrames = 0
            var pcmSamples = 0
            var currentUnit: [Data] = []
            let deadline = Date().addingTimeInterval(5)

            while Date() < deadline, packets < 600, let media = try await client.nextMediaPacket() {
                if media.channel == 2 {
                    audioPackets += 1
                    if let result = audioDepacketizer?.push(media.payload), let audioDecoder {
                        for frame in result.frames {
                            if let chunk = audioDecoder.decode(frame) {
                                audioFrames += 1
                                pcmSamples += chunk.frameCount
                            }
                        }
                    }
                    continue
                }
                packets += 1
                let depacketized: (nalUnits: [Data], endOfAccessUnit: Bool)?
                switch info.codec {
                case .h264:
                    depacketized = h264Depacketizer?.push(media.payload).map { ($0.nalUnits, $0.endOfAccessUnit) }
                case .h265:
                    depacketized = h265Depacketizer?.push(media.payload).map { ($0.nalUnits, $0.endOfAccessUnit) }
                }
                guard let result = depacketized else { continue }
                currentUnit += result.nalUnits
                guard result.endOfAccessUnit else { continue }
                accessUnits += 1
                if let h264Decoder, let decoded = try? h264Decoder.decode(accessUnit: currentUnit) {
                    frames += decoded.count
                } else if let h265Decoder, let decoded = try? h265Decoder.decode(accessUnit: currentUnit) {
                    frames += decoded.count
                }
                currentUnit = []
                if frames >= 3 && (info.audio == nil || audioFrames >= 3) { break }
            }

            print("  Received \(packets) video RTP packets → \(accessUnits) access units → decoded \(frames) frame(s)")
            if info.audio != nil {
                print("  Received \(audioPackets) audio RTP packets → \(audioFrames) AAC frame(s) → \(pcmSamples) PCM samples")
            }
            if let dimensions = h264Decoder?.dimensions ?? h265Decoder?.dimensions {
                print("  Decoded video: \(dimensions.width)×\(dimensions.height) \(info.codec.displayName)")
            }
            if frames == 0 {
                print("✗ No \(info.codec.displayName) frames were decoded — check the stream profile or credentials.")
                client.stop()
                exit(1)
            }
            print("✓ Stream is usable by SwiftNVR")
        } catch {
            print("✗ \(error.localizedDescription)")
            client.stop()
            exit(1)
        }
        client.stop()
    }
}
