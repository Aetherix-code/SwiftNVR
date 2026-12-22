import Darwin
import Foundation
import Network

/// A camera found on the local network via Bonjour (RTSP/ONVIF service advertisements) or
/// ONVIF WS-Discovery.
public struct DiscoveredCamera: Identifiable, Sendable, Hashable {
    public let id: String
    public let name: String
    public let host: String
    public let port: Int?
    /// Human-readable discovery source ("ONVIF", "Bonjour RTSP", "Bonjour ONVIF").
    public let source: String
    /// Extra info such as ONVIF XAddrs.
    public let details: String?
    /// Brand preset guessed from the camera's name/model, if any.
    public let suggestedBrandID: String?

    public init(
        id: String,
        name: String,
        host: String,
        port: Int? = nil,
        source: String,
        details: String? = nil,
        suggestedBrandID: String? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.source = source
        self.details = details
        self.suggestedBrandID = suggestedBrandID
    }
}

/// Apple-framework-only local network discovery for IP cameras:
/// - ONVIF WS-Discovery over UDP multicast (239.255.255.250:3702) using POSIX sockets.
/// - Bonjour browsing for `_rtsp._tcp` and `_onvif._tcp` services using Network.framework.
public enum CameraDiscovery {
    public static func discover(timeout: TimeInterval = 2.5) async -> [DiscoveredCamera] {
        async let bonjour = discoverBonjour(timeout: timeout)
        async let onvif = runONVIFDiscovery(timeout: timeout)
        let combined = await bonjour + onvif

        // Deduplicate by host (prefer ONVIF entries, which usually carry the model name).
        var byHost: [String: DiscoveredCamera] = [:]
        for camera in combined {
            if let existing = byHost[camera.host] {
                let existingIsONVIF = existing.source.contains("ONVIF")
                let newIsONVIF = camera.source.contains("ONVIF")
                if newIsONVIF && !existingIsONVIF {
                    byHost[camera.host] = DiscoveredCamera(
                        id: camera.id,
                        name: camera.name,
                        host: camera.host,
                        port: camera.port ?? existing.port,
                        source: camera.source,
                        details: camera.details ?? existing.details,
                        suggestedBrandID: camera.suggestedBrandID ?? existing.suggestedBrandID
                    )
                }
            } else {
                byHost[camera.host] = camera
            }
        }
        return byHost.values.sorted { $0.host.localizedStandardCompare($1.host) == .orderedAscending }
    }

    // MARK: - ONVIF WS-Discovery (UDP multicast)

    private static func runONVIFDiscovery(timeout: TimeInterval) async -> [DiscoveredCamera] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: onvifWSDiscovery(timeout: timeout))
            }
        }
    }

    private static func onvifWSDiscovery(timeout: TimeInterval) -> [DiscoveredCamera] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }

        var yes: Int32 = 1
        let intSize = socklen_t(MemoryLayout<Int32>.size)
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, intSize)
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, intSize)
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, intSize)

        var bindAddress = sockaddr_in()
        bindAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddress.sin_family = sa_family_t(AF_INET)
        bindAddress.sin_port = in_port_t(3702).bigEndian
        bindAddress.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindStatus = withUnsafePointer(to: &bindAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bindStatus != 0 {
            // Fall back to an ephemeral port; most cameras reply to the UDP source port.
            bindAddress.sin_port = 0
            _ = withUnsafePointer(to: &bindAddress) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        var membership = ip_mreq(
            imr_multiaddr: in_addr(s_addr: inet_addr("239.255.255.250")),
            imr_interface: in_addr(s_addr: INADDR_ANY)
        )
        setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &membership, socklen_t(MemoryLayout<ip_mreq>.size))

        var receiveTimeout = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &receiveTimeout, socklen_t(MemoryLayout<timeval>.size))

        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = in_port_t(3702).bigEndian
        target.sin_addr = in_addr(s_addr: inet_addr("239.255.255.250"))

        let probe = Data(wsDiscoveryProbe.utf8)
        let deadline = Date().addingTimeInterval(timeout)
        var nextSend = Date.distantPast
        var discovered: [String: DiscoveredCamera] = [:]

        while Date() < deadline {
            if Date() >= nextSend {
                _ = probe.withUnsafeBytes { raw in
                    withUnsafePointer(to: &target) { pointer in
                        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(fd, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
                nextSend = Date().addingTimeInterval(0.8)
            }

            var buffer = [UInt8](repeating: 0, count: 65_535)
            var sender = sockaddr_in()
            var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &sender) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buffer, buffer.count, 0, $0, &senderLength)
                }
            }
            guard count > 0 else { continue }
            let data = Data(buffer[0..<count])
            let fallbackHost = String(cString: inet_ntoa(sender.sin_addr))
            for camera in parseWSDiscoveryResponse(data, fallbackHost: fallbackHost) {
                discovered[camera.host] = camera
            }
        }
        return Array(discovered.values)
    }

    private static let wsDiscoveryProbe = """
    <?xml version="1.0" encoding="UTF-8"?>
    <e:Envelope xmlns:e="http://www.w3.org/2003/05/soap-envelope" xmlns:w="http://schemas.xmlsoap.org/ws/2004/08/addressing" xmlns:d="http://schemas.xmlsoap.org/ws/2005/04/discovery" xmlns:dn="http://www.onvif.org/ver10/network/wsdl">
      <e:Header>
        <w:MessageID>uuid:\(UUID().uuidString)</w:MessageID>
        <w:To e:mustUnderstand="true">urn:schemas-xmlsoap-org:ws:2005:04:discovery</w:To>
        <w:Action e:mustUnderstand="true">http://schemas.xmlsoap.org/ws/2005/04/discovery/Probe</w:Action>
      </e:Header>
      <e:Body>
        <d:Probe>
          <d:Types>dn:NetworkVideoTransmitter</d:Types>
        </d:Probe>
      </e:Body>
    </e:Envelope>
    """

    private static func parseWSDiscoveryResponse(_ data: Data, fallbackHost: String) -> [DiscoveredCamera] {
        let text = String(decoding: data, as: UTF8.self)
        guard text.contains("ProbeMatch") || text.contains("XAddrs") else { return [] }

        let xaddrs = firstRegexGroup(in: text, pattern: "<(?:[A-Za-z0-9]+:)?XAddrs>([^<]+)</")
        let scopes = firstRegexGroup(in: text, pattern: "<(?:[A-Za-z0-9]+:)?Scopes>([^<]+)</")
        guard let xaddrs else { return [] }

        let endpoints = xaddrs.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let firstURL = endpoints.first(where: { $0.lowercased().hasPrefix("http") }) else { return [] }
        guard let components = URLComponents(string: firstURL), let host = components.host, !host.isEmpty else {
            return []
        }

        var scopeNames: [String] = []
        var hardware: String?
        if let scopes {
            for scope in scopes.split(whereSeparator: { $0.isWhitespace }).map(String.init) {
                let lower = scope.lowercased()
                guard let last = scope.split(separator: "/").last else { continue }
                let value = String(last).removingPercentEncoding ?? String(last)
                if lower.contains("/name/") {
                    scopeNames.append(value)
                } else if lower.contains("/hardware/") {
                    hardware = value
                }
            }
        }

        // Prefer a specific model/hardware value over generic ONVIF names like "IPC"/"IPC-BO".
        let genericNames: Set<String> = ["ipc", "ipc-bo", "camera", "network camera", "onvif", ""]
        let specificName = scopeNames.first { !genericNames.contains($0.lowercased()) }
        let model = hardware ?? specificName ?? scopeNames.first ?? "ONVIF Camera"
        let guessText = ([model, scopeNames.joined(separator: " "), scopes ?? "", firstURL].joined(separator: " "))
        let brand = CameraBrandPreset.guessBrand(from: guessText)

        let displayName: String
        if let brand {
            if model.lowercased().contains(brand.name.lowercased()) || model.lowercased().contains("reolink") || model.lowercased().contains("tapo") {
                displayName = model
            } else {
                displayName = "\(brand.name) \(model)"
            }
        } else {
            displayName = model
        }

        return [DiscoveredCamera(
            id: "onvif-\(host)",
            name: displayName,
            host: host,
            port: nil,
            source: "ONVIF",
            details: firstURL,
            suggestedBrandID: brand?.id
        )]
    }

    private static func firstRegexGroup(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges > 1,
              let resultRange = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[resultRange]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Bonjour (Network.framework)

    private final class DiscoveryStore: @unchecked Sendable {
        private let lock = NSLock()
        private var resolving: Set<String> = []
        private var items: [String: DiscoveredCamera] = [:]

        func beginResolving(_ key: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if resolving.contains(key) { return false }
            resolving.insert(key)
            return true
        }

        func add(_ camera: DiscoveredCamera) {
            lock.lock()
            items[camera.host] = camera
            lock.unlock()
        }

        func snapshot() -> [DiscoveredCamera] {
            lock.lock()
            defer { lock.unlock() }
            return Array(items.values)
        }
    }

    private static func discoverBonjour(timeout: TimeInterval) async -> [DiscoveredCamera] {
        async let rtsp = browseBonjour(type: "_rtsp._tcp", source: "Bonjour RTSP", timeout: timeout)
        async let onvif = browseBonjour(type: "_onvif._tcp", source: "Bonjour ONVIF", timeout: timeout)
        return await rtsp + onvif
    }

    private static func browseBonjour(type: String, source: String, timeout: TimeInterval) async -> [DiscoveredCamera] {
        let store = DiscoveryStore()
        let queue = DispatchQueue(label: "app.swiftnvr.discovery.bonjour")
        let browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: .tcp)

        browser.browseResultsChangedHandler = { results, _ in
            for result in results {
                let serviceName: String
                if case .service(let name, _, _, _) = result.endpoint {
                    serviceName = name
                } else {
                    continue
                }
                guard store.beginResolving(serviceName) else { continue }
                let connection = NWConnection(to: result.endpoint, using: .tcp)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint {
                            let hostString = "\(host)"
                            let cleaned = hostString.split(separator: "%").first.map(String.init) ?? hostString
                            let brand = CameraBrandPreset.guessBrand(from: "\(serviceName) \(cleaned)")
                            store.add(DiscoveredCamera(
                                id: "bonjour-\(cleaned)",
                                name: serviceName,
                                host: cleaned,
                                port: Int(port.rawValue),
                                source: source,
                                details: type,
                                suggestedBrandID: brand?.id
                            ))
                        }
                        connection.cancel()
                    case .failed, .cancelled:
                        connection.cancel()
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
            }
        }
        browser.start(queue: queue)
        try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
        browser.cancel()
        return store.snapshot()
    }
}
