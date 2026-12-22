import CryptoKit
import Foundation

/// A parsed `WWW-Authenticate: Digest ...` challenge.
struct DigestChallenge: Sendable, Equatable {
    var realm: String
    var nonce: String
    var opaque: String?
    /// Raw qop offer, e.g. `"auth"` or `"auth,auth-int"`.
    var qop: String?
    var algorithm: String
    var stale: Bool
}

/// RTSP authentication helpers: Basic and Digest (RFC 2617 / RFC 7616).
enum RTSPAuth {
    static let supportedAlgorithms: Set<String> = ["MD5", "MD5-SESS", "SHA-256", "SHA-256-SESS"]

    /// Parses a `WWW-Authenticate` header value. Returns `nil` when it is not a supported Digest challenge.
    static func parseDigestChallenge(_ header: String) -> DigestChallenge? {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("digest ") else { return nil }
        let paramsText = String(trimmed.dropFirst("digest ".count))

        var params: [String: String] = [:]
        var index = paramsText.startIndex

        while index < paramsText.endIndex {
            while index < paramsText.endIndex, paramsText[index] == " " || paramsText[index] == "," || paramsText[index] == "\t" {
                index = paramsText.index(after: index)
            }
            guard index < paramsText.endIndex else { break }

            let keyStart = index
            while index < paramsText.endIndex, paramsText[index] != "=", paramsText[index] != "," {
                index = paramsText.index(after: index)
            }
            let key = paramsText[keyStart..<index].trimmingCharacters(in: .whitespaces).lowercased()
            guard index < paramsText.endIndex, paramsText[index] == "=" else {
                continue
            }
            index = paramsText.index(after: index)

            var value = ""
            if index < paramsText.endIndex, paramsText[index] == "\"" {
                index = paramsText.index(after: index)
                while index < paramsText.endIndex {
                    let character = paramsText[index]
                    if character == "\\", paramsText.index(after: index) < paramsText.endIndex {
                        index = paramsText.index(after: index)
                        value.append(paramsText[index])
                        index = paramsText.index(after: index)
                    } else if character == "\"" {
                        index = paramsText.index(after: index)
                        break
                    } else {
                        value.append(character)
                        index = paramsText.index(after: index)
                    }
                }
            } else {
                let valueStart = index
                while index < paramsText.endIndex, paramsText[index] != "," {
                    index = paramsText.index(after: index)
                }
                value = paramsText[valueStart..<index].trimmingCharacters(in: .whitespaces)
            }

            if !key.isEmpty { params[key] = value }
        }

        guard let realm = params["realm"], let nonce = params["nonce"] else { return nil }
        let algorithm = (params["algorithm"] ?? "MD5").uppercased()
        guard supportedAlgorithms.contains(algorithm) else { return nil }
        return DigestChallenge(
            realm: realm,
            nonce: nonce,
            opaque: params["opaque"],
            qop: params["qop"],
            algorithm: algorithm,
            stale: params["stale"]?.lowercased() == "true"
        )
    }

    /// Builds the `Authorization: Digest ...` header value for a request.
    /// Returns `nil` when the challenge uses an algorithm we cannot compute.
    static func digestAuthorization(
        challenge: DigestChallenge,
        username: String,
        password: String,
        method: String,
        uri: String,
        nonceCount: Int,
        cnonce: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    ) -> String? {
        let algorithm = challenge.algorithm.uppercased()
        guard supportedAlgorithms.contains(algorithm) else { return nil }

        let session = algorithm.hasSuffix("-SESS")
        let useSHA256 = algorithm.hasPrefix("SHA-256")

        func hash(_ text: String) -> String {
            let data = Data(text.utf8)
            if useSHA256 {
                return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }
            return Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }

        let nc = String(format: "%08x", nonceCount)
        let qopOptions = challenge.qop?
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? []
        let qop = qopOptions.contains("auth") ? "auth" : nil

        var ha1 = hash("\(username):\(challenge.realm):\(password)")
        if session {
            ha1 = hash("\(ha1):\(challenge.nonce):\(cnonce)")
        }
        let ha2 = hash("\(method):\(uri)")

        let response: String
        if let qop {
            response = hash("\(ha1):\(challenge.nonce):\(nc):\(cnonce):\(qop):\(ha2)")
        } else {
            response = hash("\(ha1):\(challenge.nonce):\(ha2)")
        }

        // Note: the optional `algorithm` parameter is deliberately omitted. RFC 2617 makes it
        // optional, and several cameras (e.g. "BC Streaming Media" / Reolink) reject an
        // Authorization header that includes `algorithm=MD5`.
        var parts = [
            "username=\"\(escape(username))\"",
            "realm=\"\(escape(challenge.realm))\"",
            "nonce=\"\(escape(challenge.nonce))\"",
            "uri=\"\(escape(uri))\"",
            "response=\"\(response)\"",
        ]
        if let qop {
            parts.append("qop=\(qop)")
            parts.append("nc=\(nc)")
            parts.append("cnonce=\"\(escape(cnonce))\"")
        } else if session {
            parts.append("cnonce=\"\(escape(cnonce))\"")
        }
        if let opaque = challenge.opaque {
            parts.append("opaque=\"\(escape(opaque))\"")
        }
        return "Digest " + parts.joined(separator: ", ")
    }

    private static func escape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
