import Foundation
import SwiftNVRKit

/// Command-line probe for IP cameras: checks RTSP authentication, SDP, H.264 decoding and
/// reports what SwiftNVR will be able to do with the stream.
///
///     swift run nvr-probe rtsp://user:pass@192.168.1.50/stream1
@main
struct NVRProbe {
    static func main() async {
        var arguments = Array(CommandLine.arguments.dropFirst())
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
        if let index = arguments.firstIndex(of: "--talkback") {
            arguments.remove(at: index)
            guard let raw = arguments.first, let url = try? RTSPURL(raw) else {
                print("usage: nvr-probe --talkback <rtsp-url>")
                exit(2)
            }
            print("Opening ONVIF backchannel to \(url.host)…")
            let session = ONVIFBackchannelSession(url: url)
            do {
                let config = try await session.start()
                print("✓ Backchannel opened: codec \(config.codec.rawValue), payload type \(config.payloadType), \(config.sampleRate) Hz, transport \(config.usesTCP ? "TCP" : "UDP")")
                let silence = Data(repeating: 0xFF, count: 160)
                for _ in 0..<25 {
                    session.send(payload: silence)
                    try? await Task.sleep(for: .milliseconds(20))
                }
                print("✓ Sent 500 ms of μ-law silence")
                await session.stop()
                print("✓ Backchannel closed")
            } catch {
                print("✗ Talkback failed: \(error.localizedDescription)")
                exit(1)
            }
            return
        }
        var trustPolicy: RTSPTLSTrustPolicy = .system
        if let index = arguments.firstIndex(of: "--insecure") {
            trustPolicy = .allowUntrusted
            arguments.remove(at: index)
        }
        guard let raw = arguments.first else {
            print("usage: nvr-probe [--insecure] <rtsp-url> | nvr-probe --talkback <rtsp-url> | nvr-probe --discover")
            exit(2)
        }

        let url: RTSPURL
        do {
            url = try RTSPURL(raw)
        } catch {
            print("Invalid URL: \(Self.redact(error.localizedDescription))")
            exit(2)
        }

        let credentials = url.username.map { "\($0):•••@" } ?? ""
        let scheme = url.isTLS ? "rtsps" : "rtsp"
        let displayPath = Self.redactPath(url.path)
        print("Probing \(scheme)://\(credentials)\(url.host):\(url.port)\(displayPath)")

        let client = RTSPClient(url: url, tlsTrustPolicy: trustPolicy)
        do {
            let info = try await client.start()
            print("✓ RTSP handshake succeeded — authentication accepted")
            print("  Video: payload type \(info.payloadType), clock \(info.clockRate), control \(info.control.map(Self.redact) ?? "-")")
            print("  Size: \(info.width.map(String.init) ?? "?")×\(info.height.map(String.init) ?? "?") · SPS/PPS in SDP: \(info.sps.count)/\(info.pps.count)")
            if let audio = info.audio {
                print("  Audio: AAC payload type \(audio.payloadType), \(audio.clockRate) Hz, \(audio.channels) ch, control \(audio.control.map(Self.redact) ?? "-"), config \(audio.config?.count ?? 0) byte(s)")
            } else {
                print("  Audio: none in SDP (or audio SETUP was rejected)")
            }

            var depacketizer = H264Depacketizer()
            let decoder = H264Decoder()
            if !info.sps.isEmpty || !info.pps.isEmpty {
                _ = try? decoder.decode(accessUnit: info.sps + info.pps)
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
                guard let result = depacketizer.push(media.payload) else { continue }
                currentUnit += result.nalUnits
                guard result.endOfAccessUnit else { continue }
                accessUnits += 1
                if let decoded = try? decoder.decode(accessUnit: currentUnit) {
                    frames += decoded.count
                }
                currentUnit = []
                if frames >= 3 && (info.audio == nil || audioFrames >= 3) { break }
            }

            print("  Received \(packets) video RTP packets → \(accessUnits) access units → decoded \(frames) frame(s)")
            if info.audio != nil {
                print("  Received \(audioPackets) audio RTP packets → \(audioFrames) AAC frame(s) → \(pcmSamples) PCM samples")
            }
            if let dimensions = decoder.dimensions {
                print("  Decoded video: \(dimensions.width)×\(dimensions.height) H.264")
            }
            if frames == 0 {
                print("✗ No H.264 frames were decoded — SwiftNVR cannot use this stream yet (H.265 is not supported; try the H.264 substream).")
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

    private static func redactPath(_ path: String) -> String {
        path.contains("?") ? String(path.prefix(while: { $0 != "?" })) + "?•••" : path
    }

    private static func redact(_ text: String) -> String {
        var sanitized = text
        if let userInfoRange = sanitized.range(of: #"://[^/@\s]+@"#, options: .regularExpression) {
            sanitized.replaceSubrange(userInfoRange, with: "://•••@")
        }
        if let queryRange = sanitized.range(of: #"\?[^\s]+"#, options: .regularExpression) {
            sanitized.replaceSubrange(queryRange, with: "?•••")
        }
        return sanitized
    }
}
