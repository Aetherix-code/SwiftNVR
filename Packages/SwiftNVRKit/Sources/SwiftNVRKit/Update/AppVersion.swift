import Foundation

/// A dotted-numeric version such as `1.2.3`, optionally with a prerelease suffix
/// (`1.2.3-beta.1`). Accepts an optional leading `v` when parsing release tags.
public struct AppVersion: Sendable, Comparable, CustomStringConvertible {
    /// Numeric components, e.g. `[1, 2, 3]`. Missing trailing components compare as 0.
    public let components: [UInt64]
    /// Raw prerelease suffix after `-` (for example `beta.1`), or nil for a release.
    public let prerelease: String?

    public init(components: [UInt64], prerelease: String? = nil) {
        self.components = components
        self.prerelease = prerelease
    }

    /// Parses `1.2.3`, `v1.2.3`, `1.2` or `1.2.3-beta.1`. Returns nil for anything else.
    public init?(parsing text: String) {
        var rest = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.hasPrefix("v") || rest.hasPrefix("V") {
            rest = String(rest.dropFirst())
        }
        guard !rest.isEmpty else { return nil }
        var prerelease: String? = nil
        if let dash = rest.firstIndex(of: "-") {
            prerelease = String(rest[rest.index(after: dash)...])
            rest = String(rest[..<dash])
            guard !prerelease!.isEmpty else { return nil }
        }
        let parts = rest.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 4 else { return nil }
        var components: [UInt64] = []
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isNumber), let value = UInt64(part) else { return nil }
            components.append(value)
        }
        self.components = components
        self.prerelease = prerelease
    }

    public var description: String {
        var text = components.map(String.init).joined(separator: ".")
        if let prerelease {
            text += "-\(prerelease)"
        }
        return text
    }

    /// `1.0` and `1.0.0` are the same version.
    public static func == (lhs: AppVersion, rhs: AppVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for index in 0..<count {
            let l = index < lhs.components.count ? lhs.components[index] : 0
            let r = index < rhs.components.count ? rhs.components[index] : 0
            if l != r { return false }
        }
        return lhs.prerelease == rhs.prerelease
    }

    public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for index in 0..<count {
            let l = index < lhs.components.count ? lhs.components[index] : 0
            let r = index < rhs.components.count ? rhs.components[index] : 0
            if l != r { return l < r }
        }
        // Same numeric version: a release outranks any of its prereleases.
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil), (nil, _):
            return false
        case (_, nil):
            return true
        case let (l?, r?):
            return comparePrerelease(l, r) < 0
        }
    }

    /// Semver-style prerelease comparison: dot-separated identifiers; numeric
    /// identifiers compare numerically and rank below alphanumeric ones; a shorter
    /// list ranks below a longer one when it is a prefix of the other.
    private static func comparePrerelease(_ lhs: String, _ rhs: String) -> Int {
        let lParts = lhs.split(separator: ".", omittingEmptySubsequences: false)
        let rParts = rhs.split(separator: ".", omittingEmptySubsequences: false)
        for (l, r) in zip(lParts, rParts) {
            if l == r { continue }
            let lNumeric = l.allSatisfy(\.isNumber), rNumeric = r.allSatisfy(\.isNumber)
            if lNumeric, rNumeric {
                return UInt64(l)! < UInt64(r)! ? -1 : 1
            }
            if lNumeric { return -1 }
            if rNumeric { return 1 }
            return l < r ? -1 : 1
        }
        if lParts.count == rParts.count { return 0 }
        return lParts.count < rParts.count ? -1 : 1
    }
}
