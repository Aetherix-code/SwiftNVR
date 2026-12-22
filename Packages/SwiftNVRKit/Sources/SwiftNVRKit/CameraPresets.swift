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
        notes: "Main (/stream1) and substream (/stream2). Usually needs a camera/viewer account."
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

    /// Best-effort brand guess from a discovered camera's name/model.
    public static func guessBrand(from text: String) -> CameraBrandPreset? {
        let lower = text.lowercased()
        if lower.contains("reolink") { return .reolink }
        if lower.contains("hikvision") || lower.contains("hik") { return .hikvision }
        if lower.contains("dahua") || lower.contains("amcrest") { return .dahua }
        if lower.contains("axis") { return .axis }
        if lower.contains("uniview") || lower.contains("unv") { return .uniview }
        if lower.contains("tapo") || lower.contains("tp-link") || lower.contains("tplink") { return .tapo }
        return nil
    }
}
