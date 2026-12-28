import Foundation

/// Which GitHub releases the update checker considers.
///
/// `.stable` only sees published, non-prerelease releases (via
/// `releases/latest`). `.beta` also sees prereleases, so beta builds can be
/// offered the next beta. Apps whose installed version is itself a
/// prerelease default to `.beta` so they keep receiving beta updates.
public enum UpdateChannel: String, Sendable, Equatable, CaseIterable, CustomStringConvertible {
    case stable
    case beta

    public var title: String {
        switch self {
        case .stable: "Stable"
        case .beta: "Beta"
        }
    }

    public var description: String {
        switch self {
        case .stable: "Only published releases"
        case .beta: "Includes pre-release beta builds"
        }
    }
}
