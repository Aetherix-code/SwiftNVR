import Foundation

/// RTSP URL templates for common IP-camera brands. Paths are for the main stream and,
/// where the brand exposes one, a lower-resolution substream suitable for detection.
public struct CameraBrandPreset: Identifiable, Sendable, Hashable {
    public let id: String
    public let name: String
    public let defaultPort: Int
    public let mainPath: String
    public let subPath: String?
    public let notes: String

    public init(
        id: String,
        name: String,
        defaultPort: Int = 554,
        mainPath: String,
        subPath: String? = nil,
        notes: String
    ) {
        self.id = id
        self.name = name
        self.defaultPort = defaultPort
        self.mainPath = mainPath
        self.subPath = subPath
        self.notes = notes
    }

    public static let reolink = CameraBrandPreset(
        id: "reolink",
        name: "Reolink",
        mainPath: "/Preview_01_main",
        subPath: "/Preview_01_sub",
        notes: "Main stream + 640×480 substream."
    )

    public static let hikvision = CameraBrandPreset(
        id: "hikvision",
        name: "Hikvision",
        mainPath: "/Streaming/Channels/101",
        subPath: "/Streaming/Channels/102",
        notes: "Channel 1 main (101) and substream (102). Older firmware may use /h264/ch1/main/av_stream."
    )

    public static let dahua = CameraBrandPreset(
        id: "dahua",
        name: "Dahua / Amcrest",
        mainPath: "/cam/realmonitor?channel=1&subtype=0",
        subPath: "/cam/realmonitor?channel=1&subtype=1",
        notes: "Channel 1 main (subtype=0) and substream (subtype=1)."
    )

    public static let axis = CameraBrandPreset(
        id: "axis",
        name: "Axis",
        mainPath: "/axis-media/media.amp",
        subPath: "/axis-media/media.amp?resolution=640x480",
        notes: "VAPIX media stream; the substream requests 640×480."
    )

    public static let uniview = CameraBrandPreset(
        id: "uniview",
        name: "Uniview (UNV)",
        mainPath: "/media/video1",
        subPath: "/media/video2",
        notes: "Main stream (/media/video1) and substream (/media/video2)."
    )

    public static let tapo = CameraBrandPreset(
        id: "tapo",
        name: "TP-Link Tapo",
        mainPath: "/stream1",
        subPath: "/stream2",
        notes: "Main (/stream1) and substream (/stream2). Needs a Camera Account created in the Tapo app. Wired Tapo cameras also expose ONVIF Profile S on port 2020 (dual-lens telephoto uses /stream6 and /stream7)."
    )

    public static let all: [CameraBrandPreset] = [
        .reolink, .hikvision, .dahua, .axis, .uniview, .tapo,
    ]

    public static func preset(id: String) -> CameraBrandPreset? {
        all.first { $0.id == id }
    }

    /// Builds an RTSP URL for this brand. Credentials are percent-encoded.
    public func rtspURL(
        host: String,
        username: String,
        password: String,
        port: Int? = nil,
        useSubstream: Bool = false
    ) -> String {
        let rawHost = Self.cleanedHost(host)
        let effectivePort = port ?? defaultPort
        var url = "rtsp://"
        if !username.isEmpty {
            url += Self.encodeUserInfo(username)
            if !password.isEmpty {
                url += ":" + Self.encodeUserInfo(password)
            }
            url += "@"
        }
        url += rawHost
        if effectivePort != 554 {
            url += ":\(effectivePort)"
        }
        url += useSubstream ? (subPath ?? mainPath) : mainPath
        return url
    }

    public static func cleanedHost(_ input: String) -> String {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let schemeRange = value.range(of: "rtsp://") ?? value.range(of: "rtsps://") {
            value = String(value[schemeRange.upperBound...])
        }
        if let slash = value.firstIndex(of: "/") {
            value = String(value[..<slash])
        }
        if let at = value.lastIndex(of: "@") {
            value = String(value[value.index(after: at)...])
        }
        // Drop credentials/port if any remain when a full URL was pasted.
        if let colon = value.lastIndex(of: ":"), value.filter({ $0 == ":" }).count == 1 {
            let portPart = value[value.index(after: colon)...]
            if Int(portPart) != nil {
                value = String(value[..<colon])
            }
        }
        return value
    }

    private static func encodeUserInfo(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// Best-effort brand guess from a discovered camera's name, hardware/model, ONVIF scopes
    /// or endpoint. Many ONVIF cameras only expose a generic name ("IPC") in their scopes, but
    /// put a recognizable hardware model there (e.g. Reolink CX810/P334/E1Zoom, Tapo C222).
    public static func guessBrand(from text: String) -> CameraBrandPreset? {
        let lower = text.lowercased()
        if lower.contains("reolink") || lower.contains("rlc-") || lower.contains("rlk") ||
            lower.contains("trackmix") || lower.contains("argus") || lower.contains("e1zoom") ||
            lower.contains("e1 pro") || lower.contains("e1 outdoor") || lower.contains("e1 outdoor") ||
            lower.contains("videodoorbell") || lower.contains("doorbell") ||
            lower.contains("cxm1") || lower.contains("cx410") || lower.contains("cx810") ||
            lower.contains("p334") || lower.contains("p434") || lower.contains("b400") ||
            lower.contains("b500") || lower.contains("b800") || lower.contains("d400") ||
            lower.contains("d500") || lower.contains("d800") || lower.contains("duo") {
            return .reolink
        }
        if lower.contains("tapo") || lower.contains("tp-link") || lower.contains("tplink") ||
            Self.matches(lower, pattern: #"\bc[2-5][0-9]{2}[a-z]*\b"#) {
            return .tapo
        }
        if lower.contains("hikvision") || lower.contains("hik") ||
            Self.matches(lower, pattern: #"\b(i)?ds-[0-9]"#) || lower.contains("ids-") {
            return .hikvision
        }
        if lower.contains("dahua") || lower.contains("amcrest") ||
            lower.contains("ipc-h") || lower.contains("dh-ipc") || lower.contains("dh-") ||
            Self.matches(lower, pattern: #"\bip[2458]m[a-z0-9]*\b"#) {
            return .dahua
        }
        if lower.contains("uniview") || lower.contains("unv") ||
            Self.matches(lower, pattern: #"\bipc[2368][0-9]{3}"#) {
            return .uniview
        }
        if lower.contains("axis") {
            return .axis
        }
        return nil
    }

    private static func matches(_ text: String, pattern: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return false }
        let range = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }
}
