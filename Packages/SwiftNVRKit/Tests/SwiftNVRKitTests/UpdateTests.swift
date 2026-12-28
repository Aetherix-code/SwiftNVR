import Foundation
import Testing

@testable import SwiftNVRKit

@Suite("App version comparison")
struct AppVersionTests {
    @Test("parses plain, v-prefixed and prerelease tags")
    func parsing() {
        #expect(AppVersion(parsing: "1.2.3")?.components == [1, 2, 3])
        #expect(AppVersion(parsing: "v1.2.3")?.components == [1, 2, 3])
        #expect(AppVersion(parsing: " 1.2 ")?.components == [1, 2])
        #expect(AppVersion(parsing: "1.2.3-beta.1")?.prerelease == "beta.1")
        #expect(AppVersion(parsing: "") == nil)
        #expect(AppVersion(parsing: "1.x") == nil)
        #expect(AppVersion(parsing: "1..2") == nil)
        #expect(AppVersion(parsing: "1.2.3-") == nil)
    }

    @Test("orders by numeric components, treating missing components as zero")
    func numericOrdering() {
        #expect(AppVersion(parsing: "1.0.0")! < AppVersion(parsing: "1.0.1")!)
        #expect(AppVersion(parsing: "1.0")! == AppVersion(parsing: "1.0.0")!)
        #expect(AppVersion(parsing: "1.10.0")! > AppVersion(parsing: "1.9.9")!)
        #expect(AppVersion(parsing: "2.0.0")! > AppVersion(parsing: "1.99.99")!)
    }

    @Test("releases outrank prereleases and prereleases compare per semver")
    func prereleaseOrdering() {
        #expect(AppVersion(parsing: "1.0.0-beta.1")! < AppVersion(parsing: "1.0.0")!)
        #expect(AppVersion(parsing: "1.0.0-alpha")! < AppVersion(parsing: "1.0.0-alpha.1")!)
        #expect(AppVersion(parsing: "1.0.0-alpha.1")! < AppVersion(parsing: "1.0.0-alpha.beta")!)
        #expect(AppVersion(parsing: "1.0.0-beta.2")! < AppVersion(parsing: "1.0.0-beta.11")!)
    }
}

@Suite("GitHub release parsing")
struct GitHubReleaseTests {
    private let sample = Data("""
    {
      "tag_name": "v1.1.0",
      "name": "SwiftNVR 1.1.0",
      "html_url": "https://github.com/Aetherix-code/SwiftNVR/releases/tag/v1.1.0",
      "published_at": "2027-01-05T10:30:00Z",
      "assets": [
        { "name": "SwiftNVR-1.1.0.dmg", "browser_download_url": "https://github.com/Aetherix-code/SwiftNVR/releases/download/v1.1.0/SwiftNVR-1.1.0.dmg", "size": 4000000 },
        { "name": "SwiftNVR-1.1.0.dmg.sha256", "browser_download_url": "https://github.com/Aetherix-code/SwiftNVR/releases/download/v1.1.0/SwiftNVR-1.1.0.dmg.sha256", "size": 90 }
      ]
    }
    """.utf8)

    @Test("decodes the releases/latest payload and finds DMG and checksum assets")
    func decodeSample() throws {
        let release = try GitHubRelease.decode(from: sample)
        #expect(release.tagName == "v1.1.0")
        #expect(release.version == AppVersion(parsing: "1.1.0"))
        #expect(release.dmgAsset?.name == "SwiftNVR-1.1.0.dmg")
        #expect(release.checksumAsset(forDMGName: "SwiftNVR-1.1.0.dmg")?.name == "SwiftNVR-1.1.0.dmg.sha256")
        #expect(release.checksumAsset(forDMGName: "Other.dmg") == nil)
    }

    @Test("releases list decodes multiple entries including prerelease tags")
    func decodeList() throws {
        let releases = try GitHubRelease.decodeList(from: Data("""
        [
          { "tag_name": "v1.0.0-beta.2", "html_url": "https://example.com/beta2", "assets": [] },
          { "tag_name": "v0.9.0", "html_url": "https://example.com/0.9", "assets": [] }
        ]
        """.utf8))
        #expect(releases.map(\.tagName) == ["v1.0.0-beta.2", "v0.9.0"])
        #expect(releases.first?.version?.description == "1.0.0-beta.2")
        let firstVersion = try #require(releases.first?.version)
        let lastVersion = try #require(releases.last?.version)
        #expect(firstVersion > lastVersion)
    }

    @Test("missing DMG or checksum assets report nil instead of crashing")
    func missingAssets() throws {
        let release = try GitHubRelease.decode(from: Data("""
        { "tag_name": "v1.0.0", "html_url": "https://example.com", "assets": [] }
        """.utf8))
        #expect(release.dmgAsset == nil)
        #expect(release.checksumAsset(forDMGName: "SwiftNVR-1.0.0.dmg") == nil)
    }
}
