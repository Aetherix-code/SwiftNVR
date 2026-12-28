import Foundation

/// One downloadable asset attached to a GitHub release.
public struct GitHubReleaseAsset: Sendable, Equatable {
    public let name: String
    public let browserDownloadURL: String
    public let size: Int

    public init(name: String, browserDownloadURL: String, size: Int) {
        self.name = name
        self.browserDownloadURL = browserDownloadURL
        self.size = size
    }
}

/// The subset of a GitHub release JSON payload the update checker needs.
public struct GitHubRelease: Sendable, Equatable {
    public let tagName: String
    public let name: String?
    public let htmlURL: String
    public let publishedAt: Date?
    public let assets: [GitHubReleaseAsset]

    public init(tagName: String, name: String?, htmlURL: String, publishedAt: Date?, assets: [GitHubReleaseAsset]) {
        self.tagName = tagName
        self.name = name
        self.htmlURL = htmlURL
        self.publishedAt = publishedAt
        self.assets = assets
    }

    /// Version parsed from the release tag (`v1.2.3` → `1.2.3`), if parseable.
    public var version: AppVersion? {
        AppVersion(parsing: tagName)
    }

    /// The `.dmg` asset for this release, if one was attached.
    public var dmgAsset: GitHubReleaseAsset? {
        assets.first { $0.name.lowercased().hasSuffix(".dmg") }
    }

    /// The checksum asset for a DMG (`<dmgName>.sha256`, preferring an exact
    /// name match, then any `.sha256` asset mentioning the DMG's base name).
    public func checksumAsset(forDMGName dmgName: String) -> GitHubReleaseAsset? {
        if let exact = assets.first(where: { $0.name == "\(dmgName).sha256" }) {
            return exact
        }
        let baseName = dmgName.hasSuffix(".dmg") ? String(dmgName.dropLast(4)) : dmgName
        return assets.first {
            $0.name.lowercased().hasSuffix(".sha256") && $0.name.contains(baseName)
        }
    }

    /// Decodes the `releases/latest` API response body.
    public static func decode(from data: Data) throws -> GitHubRelease {
        try makeRelease(from: try decodePayload(from: data))
    }

    /// Decodes the `releases` API response body (a list, newest first).
    public static func decodeList(from data: Data) throws -> [GitHubRelease] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([Payload].self, from: data).map(makeRelease(from:))
    }

    private struct Payload: Decodable {
        let tag_name: String
        let name: String?
        let html_url: String
        let published_at: Date?
        let assets: [Asset]

        struct Asset: Decodable {
            let name: String
            let browser_download_url: String
            let size: Int
        }
    }

    private static func decodePayload(from data: Data) throws -> Payload {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Payload.self, from: data)
    }

    private static func makeRelease(from payload: Payload) -> GitHubRelease {
        GitHubRelease(
            tagName: payload.tag_name,
            name: payload.name,
            htmlURL: payload.html_url,
            publishedAt: payload.published_at,
            assets: payload.assets.map {
                GitHubReleaseAsset(name: $0.name, browserDownloadURL: $0.browser_download_url, size: $0.size)
            }
        )
    }
}
