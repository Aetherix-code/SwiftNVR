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

    func check(currentVersion: AppVersion) async throws -> UpdateAvailability {
        guard let url = URL(string: "https://api.github.com/repos/\(Self.repository)/releases/latest") else {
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
        // No releases yet: nothing to update to, and not an error worth surfacing.
        if http.statusCode == 404 { return .upToDate }
        guard (200..<300).contains(http.statusCode) else {
            throw UpdateError.downloadFailed("GitHub returned HTTP \(http.statusCode).")
        }
        let release = try GitHubRelease.decode(from: data)
        guard let latest = release.version else { throw UpdateError.releaseMissingVersion }
        return latest > currentVersion ? .available(release) : .upToDate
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
