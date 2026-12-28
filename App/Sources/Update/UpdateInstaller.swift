import AppKit
import CryptoKit
import Foundation
import SwiftNVRKit

/// Downloads a release DMG, verifies its SHA-256 checksum, stages the new app
/// from the mounted DMG, then hands off to a detached shell script that swaps
/// the installed app once this process exits and relaunches it.
actor UpdateInstaller {
    private let checker: UpdateChecker
    private let fileManager: FileManager

    init(checker: UpdateChecker = UpdateChecker(), fileManager: FileManager = .default) {
        self.checker = checker
        self.fileManager = fileManager
    }

    /// Downloads, verifies and installs `release`, then terminates the app.
    /// Returns only by throwing; on success the swap helper takes over.
    func install(release: GitHubRelease, progress: @escaping @MainActor (Double) -> Void) async throws {
        guard let dmg = release.dmgAsset else { throw UpdateError.releaseMissingDMG }
        guard let checksumAsset = release.checksumAsset(forDMGName: dmg.name) else {
            throw UpdateError.releaseMissingChecksum
        }
        let destination = try installDestination()
        let workDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("SwiftNVR-Updates", isDirectory: true)
            .appendingPathComponent(release.tagName, isDirectory: true)
        try? fileManager.removeItem(at: workDirectory)
        try fileManager.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        // No defer cleanup: on success the swap script removes the work directory
        // once it has replaced the app; on failure a stale directory is harmless
        // and is cleared by the next install attempt for the same version.

        let dmgURL = workDirectory.appendingPathComponent(dmg.name)
        try await download(dmg, to: dmgURL, progress: progress)
        try await verifyChecksum(dmgURL, checksumAsset: checksumAsset)

        let stagedApp = workDirectory.appendingPathComponent("SwiftNVR.app")
        try stageApp(fromDMG: dmgURL, to: stagedApp)
        try scheduleSwap(stagedApp: stagedApp, destination: destination)
        await NSApplication.shared.terminate(nil)
    }

    /// Where the new app goes: the current bundle when running from
    /// `/Applications`, otherwise `/Applications` when writable.
    private func installDestination() throws -> URL {
        let current = Bundle.main.bundleURL
        if current.path.hasPrefix("/Applications/") {
            return current
        }
        let applications = URL(fileURLWithPath: "/Applications", isDirectory: true)
        guard fileManager.isWritableFile(atPath: applications.path) else {
            throw UpdateError.installLocationUnavailable
        }
        return applications.appendingPathComponent("SwiftNVR.app")
    }

    private func download(_ asset: GitHubReleaseAsset, to destination: URL, progress: @escaping @MainActor (Double) -> Void) async throws {
        guard let url = URL(string: asset.browserDownloadURL), url.scheme == "https" else {
            throw UpdateError.invalidDownloadURL
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 120
        request.setValue("SwiftNVR", forHTTPHeaderField: "User-Agent")
        let delegate = UpdateDownloadDelegate(destination: destination, progress: progress)
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            delegate.continuation = continuation
            session.downloadTask(with: request).resume()
        }
    }

    private func verifyChecksum(_ dmgURL: URL, checksumAsset: GitHubReleaseAsset) async throws {
        let text = try await checker.downloadText(for: checksumAsset)
        guard let expected = text.split(whereSeparator: \.isWhitespace).first,
              expected.count == 64,
              expected.allSatisfy({ $0.isHexDigit }) else {
            throw UpdateError.downloadFailed("The checksum file is malformed.")
        }
        let actual = try Self.sha256Hex(of: dmgURL)
        guard actual.lowercased() == expected.lowercased() else {
            throw UpdateError.checksumMismatch
        }
    }

    private static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Mounts the DMG, copies `SwiftNVR.app` out of it with `ditto`, then detaches.
    private func stageApp(fromDMG dmgURL: URL, to stagedApp: URL) throws {
        let mountPoint = dmgURL.deletingLastPathComponent()
            .appendingPathComponent("mount", isDirectory: true)
        try fileManager.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        do {
            try runProcess("/usr/bin/hdiutil", ["attach", "-nobrowse", "-quiet", "-mountpoint", mountPoint.path, dmgURL.path])
            let entries = try fileManager.contentsOfDirectory(at: mountPoint, includingPropertiesForKeys: nil)
            guard let app = entries.first(where: { $0.lastPathComponent == "SwiftNVR.app" }) else {
                throw UpdateError.downloadFailed("The DMG does not contain SwiftNVR.app.")
            }
            try runProcess("/usr/bin/ditto", [app.path, stagedApp.path])
        } catch {
            try? runProcess("/usr/bin/hdiutil", ["detach", "-quiet", mountPoint.path])
            throw error
        }
        try runProcess("/usr/bin/hdiutil", ["detach", "-quiet", mountPoint.path])
    }

    /// Writes and launches a detached script that waits for this process to exit,
    /// replaces the installed app with the staged one, strips the download
    /// quarantine flag, cleans up, and relaunches.
    private func scheduleSwap(stagedApp: URL, destination: URL) throws {
        let workDirectory = stagedApp.deletingLastPathComponent()
        let scriptURL = workDirectory.appendingPathComponent("update.sh")
        let script = """
        #!/bin/sh
        STAGED=\(Self.shellQuoted(stagedApp.path))
        DEST=\(Self.shellQuoted(destination.path))
        PID=\(getpid())
        while kill -0 "$PID" 2>/dev/null; do sleep 0.2; done
        sleep 0.5
        rm -rf "$DEST"
        ditto "$STAGED" "$DEST"
        xattr -cr "$DEST" 2>/dev/null || true
        rm -rf "$(dirname "$STAGED")"
        open "$DEST"
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "nohup \(Self.shellQuoted(scriptURL.path)) >/dev/null 2>&1 &"]
        try process.run()
    }

    private func runProcess(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateError.commandFailed(executable, process.terminationStatus)
        }
    }

    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Bridges `URLSessionDownloadDelegate` callbacks to a continuation and progress handler.
private final class UpdateDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let destination: URL
    let progress: @MainActor (Double) -> Void
    var continuation: CheckedContinuation<Void, Error>?

    init(destination: URL, progress: @escaping @MainActor (Double) -> Void) {
        self.destination = destination
        self.progress = progress
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        Task { @MainActor [progress] in progress(min(max(fraction, 0), 1)) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            continuation?.resume()
        } catch {
            continuation?.resume(throwing: UpdateError.downloadFailed(error.localizedDescription))
        }
        continuation = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, continuation != nil {
            continuation?.resume(throwing: UpdateError.downloadFailed(error.localizedDescription))
            continuation = nil
        }
    }
}
