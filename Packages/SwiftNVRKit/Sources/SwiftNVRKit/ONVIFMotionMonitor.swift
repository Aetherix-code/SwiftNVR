import CryptoKit
import Foundation

/// Connection state of a camera's ONVIF motion trigger, shown in the camera editor.
public enum ONVIFTriggerState: Sendable, Equatable {
    case connecting
    case connected
    case unavailable(String)
}

public enum ONVIFError: LocalizedError, Sendable {
    case invalidResponse
    case eventServiceNotFound
    case http(Int)
    case soapFault(String)

    public var errorDescription: String? {
        switch self {
        case .invalidResponse: "The camera returned an invalid ONVIF response."
        case .eventServiceNotFound: "This camera does not expose an ONVIF event service."
        case .http(let status): "ONVIF request failed (HTTP \(status))."
        case .soapFault(let reason):
            reason.isEmpty ? "The camera rejected the ONVIF request." : "ONVIF request failed: \(reason)."
        }
    }
}

/// Subscribes to a camera's ONVIF PullPoint event service and reports motion start/stop.
/// Uses only Foundation + CryptoKit: SOAP with WS-Security UsernameToken (PasswordDigest),
/// HTTP Digest authentication for subscription requests, and WS-Addressing headers for
/// PullMessages. Apple ONVIF cameras (e.g. Hikvision) expose their motion detector through
/// `RuleEngine/CellMotionDetector/Motion` and `VideoSource/MotionAlarm`.
public final class ONVIFMotionMonitor: @unchecked Sendable {
    private let host: String
    private let port: Int?
    private var subscribedPort: Int?
    private let username: String
    private let password: String
    private let onState: @Sendable (ONVIFTriggerState) -> Void
    private let onMotion: @Sendable (Bool) -> Void
    /// Called on the rising edge of a doorbell/visitor event (Reolink `Visitor` topic).
    private let onDoorbell: (@Sendable () -> Void)?
    private let session: URLSession
    private let lock = NSLock()
    private var stopped = false

    public init(
        host: String,
        port: Int? = nil,
        username: String,
        password: String,
        onState: @escaping @Sendable (ONVIFTriggerState) -> Void,
        onMotion: @escaping @Sendable (Bool) -> Void,
        onDoorbell: (@Sendable () -> Void)? = nil
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.onState = onState
        self.onMotion = onMotion
        self.onDoorbell = onDoorbell
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 35
        configuration.timeoutIntervalForResource = 120
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        self.session = URLSession(configuration: configuration)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public convenience init(
        connection: ONVIFConnection,
        onState: @escaping @Sendable (ONVIFTriggerState) -> Void,
        onMotion: @escaping @Sendable (Bool) -> Void,
        onDoorbell: (@Sendable () -> Void)? = nil
    ) {
        self.init(
            host: connection.host,
            port: connection.port,
            username: connection.username,
            password: connection.password,
            onState: onState,
            onMotion: onMotion,
            onDoorbell: onDoorbell
        )
    }

    /// Port of the event subscription, once one was opened.
    public var connectedPort: Int? {
        lock.lock()
        defer { lock.unlock() }
        return subscribedPort
    }

    private func setConnectedPort(_ port: Int?) {
        lock.lock()
        subscribedPort = port
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    /// Runs until cancelled/stopped or until the ONVIF service is unavailable. After a
    /// subscription was established, transient pull failures retry on the same subscription;
    /// only a non-transient fault or prolonged outage recreates it.
    public func run() async {
        var lastSubscription: URL?
        var everConnected = false
        var refreshFailures = 0
        var immediateRefreshes = 0
        outer: while !Task.isCancelled && !isStopped {
            do {
                let subscription = try await openSubscription()
                lastSubscription = subscription
                setConnectedPort(subscription.port ?? 80)
                everConnected = true
                refreshFailures = 0
                onState(.connected)

                let outcome = await pullLoop(subscriptionURL: subscription)
                switch outcome {
                case .stopped:
                    break outer
                case .refresh(let hadSuccessfulPull):
                    if hadSuccessfulPull {
                        immediateRefreshes = 0
                    } else {
                        immediateRefreshes += 1
                    }
                }
                await unsubscribe(subscriptionURL: subscription)
                lastSubscription = nil
                if immediateRefreshes >= 3 {
                    onState(.unavailable("The camera's ONVIF event service stopped responding."))
                    break outer
                }
                if !Task.isCancelled && !isStopped {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            } catch {
                if Task.isCancelled || isStopped { break }
                refreshFailures += 1
                if !everConnected {
                    onState(.unavailable(Self.describe(error)))
                    return
                }
                if refreshFailures >= 3 {
                    onState(.unavailable(Self.describe(error)))
                    break
                }
                onState(.connecting)
                try? await Task.sleep(for: .seconds(5))
            }
        }
        // Best-effort cleanup so a stopped monitor does not hold one of Tapo's few
        // subscription slots until it expires. Runs detached because the monitor's own
        // task is usually cancelled at this point.
        if let lastSubscription {
            let monitor = self
            await Task.detached { await monitor.unsubscribe(subscriptionURL: lastSubscription) }.value
        }
    }

    private enum PullLoopOutcome {
        case stopped
        case refresh(hadSuccessfulPull: Bool)
    }

    private func pullLoop(subscriptionURL: URL) async -> PullLoopOutcome {
        var lastMotion: Bool?
        var lastTrueReport = Date.distantPast
        var activeMotionSources: Set<String> = []
        var lastVisitor: Bool?
        var lastDoorbellReport = Date.distantPast
        var lastPullSuccess = Date()
        var hadSuccessfulPull = false
        var renewDue = Date().addingTimeInterval(Self.renewInterval)
        while !Task.isCancelled && !isStopped {
            if Date() >= renewDue {
                do {
                    try await renew(subscriptionURL: subscriptionURL)
                    renewDue = Date().addingTimeInterval(Self.renewInterval)
                } catch {
                    if Task.isCancelled || isStopped { return .stopped }
                    if !Self.isTransient(error) { return .refresh(hadSuccessfulPull: hadSuccessfulPull) }
                    // Keep pulling the existing subscription; retry renewal shortly.
                    renewDue = Date().addingTimeInterval(2)
                }
            }
            let started = Date()
            do {
                let data = try await pullMessages(subscriptionURL: subscriptionURL)
                lastPullSuccess = Date()
                hadSuccessfulPull = true
                let parsed = ONVIFSOAPParser.parseNotificationStates(from: data)
                for change in parsed.motion {
                    // Cameras report several independent sources (motion, person, vehicle, …);
                    // motion lasts while any of them is active.
                    if change.active {
                        activeMotionSources.insert(change.source)
                    } else {
                        activeMotionSources.remove(change.source)
                    }
                    if change.active {
                        // Tapo streams repeated IsMotion=true notifications while motion
                        // continues. Periodically refresh the caller's liveness timer
                        // without flooding it with one callback per duplicate event.
                        let now = Date()
                        if lastMotion != true || now.timeIntervalSince(lastTrueReport) >= 15 {
                            lastMotion = true
                            lastTrueReport = now
                            onMotion(true)
                        }
                    } else if activeMotionSources.isEmpty, lastMotion != false {
                        lastMotion = false
                        onMotion(false)
                    }
                }
                for state in parsed.visitor {
                    if state {
                        // Reolink reports doorbell presses as MyRuleDetector/Visitor State=true
                        // followed by State=false (there is no separate button topic). Ring once
                        // per press: a repeated true within the debounce window is ignored.
                        let now = Date()
                        if lastVisitor != true || now.timeIntervalSince(lastDoorbellReport) >= 8 {
                            lastVisitor = true
                            lastDoorbellReport = now
                            onDoorbell?()
                        }
                    } else {
                        lastVisitor = false
                    }
                }
                // Some cameras answer an empty PullMessages immediately; avoid a tight loop.
                if parsed.motion.isEmpty, parsed.visitor.isEmpty, Date().timeIntervalSince(started) < 0.5 {
                    try? await Task.sleep(for: .milliseconds(300))
                }
            } catch {
                if Task.isCancelled || isStopped { return .stopped }
                if !Self.isTransient(error) { return .refresh(hadSuccessfulPull: hadSuccessfulPull) }
                // Many Tapo (and flaky Wi-Fi) cameras accept and then immediately drop
                // PullMessages connections without an HTTP response. Keep the existing
                // subscription and retry quickly: recreating it discards queued events
                // and can exhaust the camera's small subscription limit.
                if Date().timeIntervalSince(lastPullSuccess) >= Self.offlineGrace {
                    return .refresh(hadSuccessfulPull: hadSuccessfulPull)
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        return .stopped
    }

    private static let subscriptionLifetime: TimeInterval = 600
    private static let renewInterval: TimeInterval = 480
    private static let offlineGrace: TimeInterval = 120

    private static func isTransient(_ error: Error) -> Bool {
        if let onvif = error as? ONVIFError {
            switch onvif {
            case .http(let status):
                return status >= 500 || status == 408 || status == 429
            case .invalidResponse, .eventServiceNotFound, .soapFault:
                return false
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled, .badURL, .unsupportedURL:
                return false
            default:
                return true
            }
        }
        return !(error is CancellationError)
    }

    // MARK: - ONVIF requests

    private func openSubscription() async throws -> URL {
        let candidates = await eventServiceCandidates()
        guard !candidates.isEmpty else { throw ONVIFError.eventServiceNotFound }
        var lastError: Error = ONVIFError.eventServiceNotFound
        for url in candidates {
            do {
                let data = try await postSOAP(
                    url: url,
                    body: "<tev:CreatePullPointSubscription><tev:InitialTerminationTime>PT\(Int(Self.subscriptionLifetime))S</tev:InitialTerminationTime></tev:CreatePullPointSubscription>",
                    timeout: 6
                )
                let text = String(decoding: data, as: UTF8.self)
                if let address = ONVIFSOAPParser.subscriptionAddress(in: text),
                   let url = URL(string: address) {
                    return url
                }
                lastError = ONVIFError.invalidResponse
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func eventServiceCandidates() async -> [URL] {
        var urls: [URL] = []
        let authorities = port.map { ["\(host):\($0)"] }
            // TP-Link Tapo exposes ONVIF (Profile S) on port 2020.
            ?? [host, "\(host):8000", "\(host):2020"]
        for authority in authorities {
            guard let url = URL(string: "http://\(authority)/onvif/device_service"),
                  let data = try? await postSOAP(
                      url: url,
                      body: "<tds:GetServices><tds:IncludeCapability>false</tds:IncludeCapability></tds:GetServices>",
                      timeout: 4
                  ) else { continue }
            let text = String(decoding: data, as: UTF8.self)
            if let xaddr = ONVIFSOAPParser.eventServiceXAddr(in: text),
               let serviceURL = URL(string: xaddr),
               !urls.contains(serviceURL) {
                urls.append(serviceURL)
            }
        }
        let fallbacks = authorities.flatMap { authority in
            ["http://\(authority)/onvif/event_service"]
                + (authority.hasSuffix(":2020") || port != nil ? ["http://\(authority)/onvif/service"] : [])
        }
        for fallback in fallbacks {
            if let url = URL(string: fallback), !urls.contains(url) {
                urls.append(url)
            }
        }
        return urls
    }

    private func pullMessages(subscriptionURL: URL) async throws -> Data {
        let escapedTo = Self.escapeXML(subscriptionURL.absoluteString)
        let header = """
        <wsa:To>\(escapedTo)</wsa:To>\
        <wsa:Action>http://www.onvif.org/ver10/events/wsdl/PullPointSubscription/PullMessagesRequest</wsa:Action>\
        <wsa:MessageID>uuid:\(UUID().uuidString)</wsa:MessageID>
        """
        return try await postSOAP(
            url: subscriptionURL,
            body: "<tev:PullMessages><tev:Timeout>PT10S</tev:Timeout><tev:MessageLimit>100</tev:MessageLimit></tev:PullMessages>",
            header: header,
            timeout: 35
        )
    }

    private func renew(subscriptionURL: URL) async throws {
        let escapedTo = Self.escapeXML(subscriptionURL.absoluteString)
        let header = """
        <wsa:To>\(escapedTo)</wsa:To>\
        <wsa:Action>http://docs.oasis-open.org/wsn/bw-2/SubscriptionManager/RenewRequest</wsa:Action>\
        <wsa:MessageID>uuid:\(UUID().uuidString)</wsa:MessageID>
        """
        _ = try await postSOAP(
            url: subscriptionURL,
            body: "<wsnt:Renew><wsnt:TerminationTime>PT\(Int(Self.subscriptionLifetime))S</wsnt:TerminationTime></wsnt:Renew>",
            header: header,
            timeout: 6
        )
    }

    private func unsubscribe(subscriptionURL: URL) async {
        let escapedTo = Self.escapeXML(subscriptionURL.absoluteString)
        let header = """
        <wsa:To>\(escapedTo)</wsa:To>\
        <wsa:Action>http://docs.oasis-open.org/wsn/bw-2/SubscriptionManager/UnsubscribeRequest</wsa:Action>\
        <wsa:MessageID>uuid:\(UUID().uuidString)</wsa:MessageID>
        """
        _ = try? await postSOAP(
            url: subscriptionURL,
            body: "<wsnt:Unsubscribe/>",
            header: header,
            timeout: 3
        )
    }

    /// Sends a SOAP request with WS-Security UsernameToken. Retries once with HTTP Digest
    /// credentials when the subscription manager challenges with 401 (Hikvision does this).
    private func postSOAP(url: URL, body: String, header: String = "", timeout: TimeInterval) async throws -> Data {
        var authorization: String?
        for attempt in 0..<2 {
            var request = URLRequest(url: url, timeoutInterval: timeout)
            request.httpMethod = "POST"
            request.setValue("application/soap+xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.setValue("SwiftNVR", forHTTPHeaderField: "User-Agent")
            if let authorization {
                request.setValue(authorization, forHTTPHeaderField: "Authorization")
            }
            request.httpBody = Data(makeEnvelope(body: body, header: header).utf8)

            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw ONVIFError.invalidResponse }
            if http.statusCode == 401, attempt == 0 {
                let challenge = (http.allHeaderFields.first { ($0.key as? String)?.lowercased() == "www-authenticate" }?.value as? String) ?? ""
                if challenge.lowercased().contains("digest"),
                   let digest = digestAuthorization(challenge: challenge, method: "POST", url: url) {
                    authorization = digest
                    continue
                }
            }
            guard (200..<300).contains(http.statusCode) else { throw ONVIFError.http(http.statusCode) }
            if ONVIFSOAPParser.isFault(in: data) {
                throw ONVIFError.soapFault(ONVIFSOAPParser.faultReason(in: data))
            }
            return data
        }
        throw ONVIFError.http(401)
    }

    private func makeEnvelope(body: String, header: String) -> String {
        let nonce = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let created = Self.timestamp(Date())
        var digestInput = Data()
        digestInput.append(nonce)
        digestInput.append(contentsOf: created.utf8)
        digestInput.append(contentsOf: password.utf8)
        let digest = Data(Insecure.SHA1.hash(data: digestInput)).base64EncodedString()
        let nonceBase64 = nonce.base64EncodedString()
        let user = Self.escapeXML(username)
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope" \
        xmlns:tds="http://www.onvif.org/ver10/device/wsdl" \
        xmlns:tev="http://www.onvif.org/ver10/events/wsdl" \
        xmlns:tns1="http://www.onvif.org/ver10/topics" \
        xmlns:tt="http://www.onvif.org/ver10/schema" \
        xmlns:wsnt="http://docs.oasis-open.org/wsn/b-2" \
        xmlns:wsa="http://www.w3.org/2005/08/addressing" \
        xmlns:wsse="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-secext-1.0.xsd" \
        xmlns:wsu="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-utility-1.0.xsd">\
        <s:Header>\
        <wsse:Security s:mustUnderstand="1"><wsse:UsernameToken>\
        <wsse:Username>\(user)</wsse:Username>\
        <wsse:Password Type="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-username-token-profile-1.0#PasswordDigest">\(digest)</wsse:Password>\
        <wsse:Nonce EncodingType="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-soap-message-security-1.0#Base64Binary">\(nonceBase64)</wsse:Nonce>\
        <wsu:Created>\(created)</wsu:Created>\
        </wsse:UsernameToken></wsse:Security>\(header)</s:Header>\
        <s:Body>\(body)</s:Body></s:Envelope>
        """
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        return formatter.string(from: date)
    }

    private func digestAuthorization(challenge: String, method: String, url: URL) -> String? {
        var fields: [String: String] = [:]
        let regex = try? NSRegularExpression(pattern: "([A-Za-z0-9_-]+)=(?:\"([^\"]*)\"|([^,\\s]+))")
        let ns = challenge as NSString
        if let regex {
            for match in regex.matches(in: challenge, range: NSRange(location: 0, length: ns.length)) {
                let key = ns.substring(with: match.range(at: 1)).lowercased()
                let valueRange = match.range(at: 2).location != NSNotFound ? match.range(at: 2) : match.range(at: 3)
                guard valueRange.location != NSNotFound else { continue }
                fields[key] = ns.substring(with: valueRange)
            }
        }
        guard let realm = fields["realm"], let nonce = fields["nonce"] else { return nil }
        let qopOptions = (fields["qop"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let qop = qopOptions.contains("auth") ? "auth" : qopOptions.first
        let algorithm = (fields["algorithm"] ?? "MD5").uppercased()
        let hash: (String) -> String = algorithm.contains("SHA-256")
            ? { Self.hex(SHA256.hash(data: Data($0.utf8))) }
            : { Self.hex(Insecure.MD5.hash(data: Data($0.utf8))) }

        var uri = url.path.isEmpty ? "/" : url.path
        if let query = url.query { uri += "?" + query }
        let nc = "00000001"
        let cnonce = Self.hex(Data((0..<8).map { _ in UInt8.random(in: 0...255) }))
        let ha1 = hash("\(username):\(realm):\(password)")
        let ha2 = hash("\(method):\(uri)")
        let response: String
        if let qop {
            response = hash("\(ha1):\(nonce):\(nc):\(cnonce):\(qop):\(ha2)")
        } else {
            response = hash("\(ha1):\(nonce):\(ha2)")
        }

        var parts = [
            "username=\"\(username)\"",
            "realm=\"\(realm)\"",
            "nonce=\"\(nonce)\"",
            "uri=\"\(uri)\"",
            "response=\"\(response)\""
        ]
        if let qop {
            parts.append("qop=\(qop)")
            parts.append("nc=\(nc)")
            parts.append("cnonce=\"\(cnonce)\"")
        }
        if let opaque = fields["opaque"] {
            parts.append("opaque=\"\(opaque)\"")
        }
        if fields["algorithm"] != nil {
            parts.append("algorithm=\(algorithm)")
        }
        return "Digest " + parts.joined(separator: ", ")
    }

    private static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func escapeXML(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func describe(_ error: Error) -> String {
        if let onvif = error as? ONVIFError {
            return onvif.localizedDescription
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorCannotConnectToHost, NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost:
                return "No ONVIF service responded on this camera."
            default:
                break
            }
        }
        return error.localizedDescription
    }
}

// MARK: - XML helpers

enum ONVIFSOAPParser {
    static func eventServiceXAddr(in xml: String) -> String? {
        guard let serviceRegex = try? NSRegularExpression(
            pattern: "<(?:[A-Za-z0-9_]+:)?Service>([\\s\\S]*?)</(?:[A-Za-z0-9_]+:)?Service>",
            options: [.caseInsensitive]
        ) else { return nil }
        let ns = xml as NSString
        for match in serviceRegex.matches(in: xml, range: NSRange(location: 0, length: ns.length)) {
            let block = ns.substring(with: match.range(at: 1))
            guard let namespace = firstCapture(pattern: "<(?:[A-Za-z0-9_]+:)?Namespace>([^<]+)<", in: block)?.lowercased(),
                  namespace.contains("onvif.org/ver10/events/wsdl") || namespace.contains("onvif.org/ver20/events/wsdl") else { continue }
            if let xaddr = firstCapture(pattern: "<(?:[A-Za-z0-9_]+:)?XAddr>([^<]+)<", in: block) {
                return decodeEntities(xaddr)
            }
        }
        return nil
    }

    static func subscriptionAddress(in xml: String) -> String? {
        let candidate = firstCapture(
            pattern: "<(?:[A-Za-z0-9_]+:)?SubscriptionReference[^>]*>[\\s\\S]*?<(?:[A-Za-z0-9_]+:)?Address[^>]*>([^<]+)<",
            in: xml
        ) ?? firstCapture(pattern: "<(?:[A-Za-z0-9_]+:)?Address[^>]*>([^<]+)<", in: xml)
        return candidate.map { decodeEntities($0) }
    }

    static func isFault(in data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8) else { return false }
        return (try? NSRegularExpression(pattern: "<(?:[A-Za-z0-9_-]+:)?Fault[\\s>]", options: [.caseInsensitive]))
            .map { $0.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil } ?? false
    }

    static func faultReason(in data: Data) -> String {
        guard let text = String(data: data, encoding: .utf8) else { return "" }
        guard let reason = firstCapture(
            pattern: "<(?:[A-Za-z0-9_-]+:)?Text[^>]*>([^<]*)</(?:[A-Za-z0-9_-]+:)?Text>",
            in: text
        ) else { return "" }
        return decodeEntities(reason)
    }

    /// One motion or detection source (the notification topic) turning on or off.
    struct MotionChange: Equatable {
        var source: String
        var active: Bool
    }

    /// Motion and doorbell states parsed from one PullMessages response, in order.
    struct NotificationStates {
        var motion: [MotionChange] = []
        var visitor: [Bool] = []
    }

    /// All recognized event states from ONVIF PullMessages notifications, in order.
    static func parseNotificationStates(from data: Data) -> NotificationStates {
        let delegate = NotificationParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return NotificationStates(motion: delegate.states, visitor: delegate.visitorStates)
    }

    /// Motion states from ONVIF PullMessages notifications, in order. Only motion and
    /// camera-side detection (Reolink person, vehicle, …) topics are considered; both `IsMotion` (CellMotionDetector/Motion) and `State`
    /// (VideoSource/MotionAlarm) boolean items are understood.
    static func parseMotionStates(from data: Data) -> [Bool] {
        parseNotificationStates(from: data).motion.map(\.active)
    }

    /// Doorbell/visitor states from ONVIF PullMessages notifications, in order. Reolink
    /// doorbells report button presses as `RuleEngine/MyRuleDetector/Visitor` with a boolean
    /// `State`.
    static func parseVisitorStates(from data: Data) -> [Bool] {
        parseNotificationStates(from: data).visitor
    }

    private static func firstCapture(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1, match.range(at: 1).location != NSNotFound else { return nil }
        return ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeEntities(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
    }
}

private final class NotificationParser: NSObject, XMLParserDelegate {
    struct Notification {
        var topic = ""
        var items: [String: String] = [:]
    }

    /// Reolink's AI detections, which it does not always accompany with a motion event.
    private static let detectionTopics = [
        "peopledetect", "facedetect", "vehicledetect", "dogcatdetect", "myruledetector/package",
    ]

    var states: [ONVIFSOAPParser.MotionChange] = []
    var visitorStates: [Bool] = []
    private var current: Notification?
    private var elementStack: [String] = []
    private var topicText = ""

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
        elementStack.append(local)
        if local == "NotificationMessage" {
            current = Notification()
        } else if local == "Topic" {
            topicText = ""
        } else if local == "SimpleItem", let name = attributeDict["Name"], let value = attributeDict["Value"] {
            current?.items[name] = value
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if elementStack.last == "Topic" {
            topicText += string
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
        if local == "Topic" {
            current?.topic = topicText.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if local == "NotificationMessage" {
            if let current {
                let topic = current.topic.lowercased()
                if topic.contains("motion") || Self.detectionTopics.contains(where: topic.contains) {
                    let raw = current.items["IsMotion"] ?? current.items["State"]
                        ?? current.items.values.first(where: { Self.parseBool($0) != nil })
                    if let raw, let value = Self.parseBool(raw) {
                        states.append(ONVIFSOAPParser.MotionChange(source: topic, active: value))
                    }
                } else if topic.contains("visitor") || topic.contains("doorbell") {
                    let raw = current.items["State"]
                        ?? current.items.values.first(where: { Self.parseBool($0) != nil })
                    if let raw, let value = Self.parseBool(raw) {
                        visitorStates.append(value)
                    }
                }
            }
            current = nil
        }
        if !elementStack.isEmpty { elementStack.removeLast() }
    }

    private static func parseBool(_ string: String) -> Bool? {
        switch string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "1", "on", "yes": true
        case "false", "0", "off", "no": false
        default: nil
        }
    }
}
