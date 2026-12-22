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
        guard let raw = arguments.first else {
            print("usage: nvr-probe <rtsp-url>")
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
            print("  Video: payload type \(info.payloadType), clock \(info.clockRate), control \(info.control ?? "-")")
            print("  Size: \(info.width.map(String.init) ?? "?")×\(info.height.map(String.init) ?? "?") · SPS/PPS in SDP: \(info.sps.count)/\(info.pps.count)")

            var depacketizer = H264Depacketizer()
            let decoder = H264Decoder()
            if !info.sps.isEmpty || !info.pps.isEmpty {
                _ = try? decoder.decode(accessUnit: info.sps + info.pps)
            }

            var packets = 0
            var accessUnits = 0
            var frames = 0
            var currentUnit: [Data] = []
            let deadline = Date().addingTimeInterval(5)

            while Date() < deadline, packets < 600, let packet = try await client.nextPacket() {
                packets += 1
                guard let result = depacketizer.push(packet) else { continue }
                currentUnit += result.nalUnits
                guard result.endOfAccessUnit else { continue }
                accessUnits += 1
                if let decoded = try? decoder.decode(accessUnit: currentUnit) {
                    frames += decoded.count
                }
                currentUnit = []
                if frames >= 3 { break }
            }

            print("  Received \(packets) RTP packets → \(accessUnits) access units → decoded \(frames) frame(s)")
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
}
