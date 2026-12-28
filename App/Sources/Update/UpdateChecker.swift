import Foundation
import SwiftNVRKit

/// Result of comparing the installed version against the latest GitHub release.
enum UpdateAvailability: Sendable, Equatable {
    case upToDate
    case available(GitHubRelease)
}

enum UpdateError: LocalizedError, Sendable {
    case noReleasesPublished
    case releaseMissingVersion
    case releaseMissingDMG
    case releaseMissingChecksum
    case invalidDownloadURL
    case downloadFailed(String)
    case checksumMismatch
    case installLocationUnavailable
    case commandFailed(String, Int32)

    var errorDescription: String? {
        switch self {
        case .noReleasesPublished:
            return "No releases have been published yet."
        case .releaseMissingVersion:
            return "The latest release tag is not a version number."
        case .releaseMissingDMG:
            return "The latest release does not include a DMG download."
        case .releaseMissingChecksum:
            return "The latest release does not include a checksum file, so the download can't be verified."
        case .invalidDownloadURL:
            return "The release download URL is not a valid HTTPS URL."
        case .downloadFailed(let message):
            return "Download failed: \(message)"
        case .checksumMismatch:
            return "The downloaded file failed checksum verification and was discarded."
        case .installLocationUnavailable:
            return "SwiftNVR can't write to /Applications. Download the update manually instead."
        case .commandFailed(let command, let status):
            return "\(command) failed with exit status \(status)."
        }
    }
}

/// Checks the GitHub Releases API for a newer SwiftNVR version. Releases are
/// published from the `Aetherix-code/SwiftNVR` repository; the `releases/latest`
/// endpoint ignores drafts and prereleases.
struct UpdateChecker: Sendable {
    static let repository = "Aetherix-code/SwiftNVR"

    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func check(currentVersion: AppVersion, channel: UpdateChannel) async throws -> UpdateAvailability {
        switch channel {
        case .stable:
            return try await checkLatest(currentVersion: currentVersion)
        case .beta:
            return try await checkNewest(currentVersion: currentVersion)
        }
    }

    /// Stable channel: `releases/latest` already excludes drafts and prereleases.
    private func checkLatest(currentVersion: AppVersion) async throws -> UpdateAvailability {
        let data = try await fetch("https://api.github.com/repos/\(Self.repository)/releases/latest", currentVersion: currentVersion)
        guard let data else { return .upToDate } // 404: no stable releases yet
        let release = try GitHubRelease.decode(from: data)
        guard let latest = release.version else { throw UpdateError.releaseMissingVersion }
        return latest > currentVersion ? .available(release) : .upToDate
    }

    /// Beta channel: the releases list includes prereleases; pick the highest
    /// parseable version so beta builds see the next beta and stable builds
    /// still see the stable release when it ships.
    private func checkNewest(currentVersion: AppVersion) async throws -> UpdateAvailability {
        let data = try await fetch("https://api.github.com/repos/\(Self.repository)/releases?per_page=20", currentVersion: currentVersion)
        guard let data else { return .upToDate }
        let releases = try GitHubRelease.decodeList(from: data)
        let versioned = releases.compactMap { release -> (GitHubRelease, AppVersion)? in
            guard let version = release.version else { return nil }
            return (release, version)
        }
        guard let newest = versioned.max(by: { $0.1 < $1.1 })?.0 else {
            return .upToDate
        }
        guard let latest = newest.version else { throw UpdateError.releaseMissingVersion }
        return latest > currentVersion ? .available(newest) : .upToDate
    }

    /// Returns the response body, or nil on 404 (no releases yet — not an error
    /// worth surfacing). Throws for network failures and other HTTP statuses.
    private func fetch(_ urlString: String, currentVersion: AppVersion) async throws -> Data? {
        guard let url = URL(string: urlString) else {
            throw UpdateError.invalidDownloadURL
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("SwiftNVR/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw UpdateError.downloadFailed(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw UpdateError.downloadFailed("Unexpected response from GitHub.")
        }
        if http.statusCode == 404 { return nil }
        guard (200..<300).contains(http.statusCode) else {
            throw UpdateError.downloadFailed("GitHub returned HTTP \(http.statusCode).")
        }
        return data
    }

    /// Downloads a small release asset (the checksum file) as text.
    func downloadText(for asset: GitHubReleaseAsset) async throws -> String {
        guard let url = URL(string: asset.browserDownloadURL), url.scheme == "https" else {
            throw UpdateError.invalidDownloadURL
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("SwiftNVR", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw UpdateError.downloadFailed("Checksum download failed.")
            }
            return String(data: data, encoding: .utf8) ?? ""
        } catch let error as UpdateError {
            throw error
        } catch {
            throw UpdateError.downloadFailed(error.localizedDescription)
        }
    }
}
