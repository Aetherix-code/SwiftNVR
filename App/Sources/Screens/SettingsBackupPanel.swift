import AppKit
import SwiftUI
import SwiftNVRKit
import UniformTypeIdentifiers

/// Settings pane for database backups: manual export, scheduled automatic backups
/// with retention, and restoring a backup (which replaces all current data).
struct SettingsBackupPanel: View {
    @Environment(AppModel.self) private var model

    @State private var pendingRestoreURL: URL?
    @State private var pendingRestoreName: String = ""
    @State private var confirmRestore = false

    private var backupsDirectory: URL { AppPaths.backupsDirectory() }

    var body: some View {
        VStack(spacing: 12) {
            aboutCard
            manualCard
            automaticCard
            restoreCard
            statusCard
        }
        .task {
            model.refreshBackupList()
        }
        .confirmationDialog(
            "Restore \(pendingRestoreName)?",
            isPresented: $confirmRestore,
            titleVisibility: .visible
        ) {
            Button("Restore Backup", role: .destructive) {
                if let pendingRestoreURL {
                    model.restoreBackup(from: pendingRestoreURL)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This replaces all current cameras, events, zones, settings and HomeKit pairings with the backup. Live streams and the HomeKit bridge restart. A backup of the current state is saved first.")
        }
    }

    // MARK: - About

    private var aboutCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                CardHeader(
                    title: "What is backed up",
                    subtitle: "A backup is a single .swiftnvrbackup file containing the SwiftNVR database."
                )
                Text("Included: cameras (including RTSP credentials), detection events, zones & masks, all settings, and the HomeKit identity and paired controllers. Recordings and event snapshots on disk are not included — back those up separately if you need them.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.text2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Manual backup

    private var manualCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                CardHeader(title: "Manual backup", subtitle: "Save a copy of the current database anywhere you like.")
                HStack(spacing: 10) {
                    Button {
                        createManualBackup()
                    } label: {
                        Label("Create Backup…", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(ChromeButtonStyle(kind: .primary, small: true))
                    .disabled(model.backupBusy)
                    Text("Creates a consistent snapshot even while cameras are recording.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.text3)
                }
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - Automatic backups

    private var automaticCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                CardHeader(
                    title: "Automatic backups",
                    subtitle: "Stored in the Backups folder next to the database; the oldest are pruned automatically."
                ) {
                    Button {
                        revealInFinder()
                    } label: {
                        Label("Show in Finder", systemImage: "folder")
                    }
                    .buttonStyle(ChromeButtonStyle(small: true))
                }

                InlineSwitchRow(
                    label: "Automatic backups",
                    isOn: Binding(
                        get: { model.settings.backupEnabled },
                        set: { enabled in
                            model.settings.backupEnabled = enabled
                            model.saveSettings()
                            if enabled { model.createAutomaticBackupIfDue() }
                        }
                    ),
                    tint: Theme.blue,
                    showsDivider: false
                )

                if model.settings.backupEnabled {
                    HStack(spacing: 10) {
                        Text("Frequency").font(.system(size: 12.5)).foregroundStyle(Theme.text2)
                        Spacer(minLength: 8)
                        SegmentedPicker(
                            options: BackupInterval.allCases.map(\.title),
                            selection: Binding(
                                get: { BackupInterval.allCases.firstIndex(of: model.settings.backupInterval) ?? 0 },
                                set: { index in
                                    model.settings.backupInterval = BackupInterval.allCases[index]
                                    model.saveSettings()
                                }
                            )
                        )
                    }
                    .padding(.vertical, 6)
                    .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }

                    HStack(spacing: 10) {
                        Text("Keep").font(.system(size: 12.5)).foregroundStyle(Theme.text2)
                        Spacer(minLength: 8)
                        RetentionCountStepper(count: model.settingsBinding(\.backupRetentionCount))
                    }
                    .padding(.vertical, 6)
                    .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }

                    if model.automaticBackups.isEmpty {
                        Text("No automatic backups yet. The first one is created when you enable automatic backups.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Theme.text3)
                            .padding(.top, 2)
                    } else {
                        ForEach(model.automaticBackups) { info in
                            automaticBackupRow(info)
                        }
                    }
                }
            }
        }
    }

    private func automaticBackupRow(_ info: BackupInfo) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "externaldrive")
                .font(.system(size: 13))
                .foregroundStyle(Theme.text3)
            VStack(alignment: .leading, spacing: 1) {
                Text(info.manifest.createdAt, format: .dateTime.day().month().year().hour().minute())
                    .font(.system(size: 12.5, weight: .medium))
                Text("\(info.manifest.cameraCount) cameras · \(info.manifest.eventCount) events · \(formatBytes(info.fileSize)) · SwiftNVR \(info.manifest.appVersion)")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
            }
            Spacer(minLength: 8)
            Button {
                pendingRestoreURL = info.url
                pendingRestoreName = info.url.lastPathComponent
                confirmRestore = true
            } label: {
                Text("Restore")
            }
            .buttonStyle(ChromeButtonStyle(small: true))
            .disabled(model.backupBusy)
            Button {
                model.deleteAutomaticBackup(info)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 7)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    // MARK: - Restore

    private var restoreCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                CardHeader(
                    title: "Restore",
                    subtitle: "Replace all current data with a backup. The current state is backed up first, so a restore can be undone."
                )
                HStack(spacing: 10) {
                    Button {
                        chooseRestoreFile()
                    } label: {
                        Label("Restore from File…", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(ChromeButtonStyle(kind: .danger, small: true))
                    .disabled(model.backupBusy)
                    Text("Restoring restarts live streams and the HomeKit bridge.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.text3)
                }
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - Status

    @ViewBuilder
    private var statusCard: some View {
        if let backupError = model.backupError {
            Card {
                Text(backupError)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else if let backupStatus = model.backupStatus {
            Card {
                Text(backupStatus)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.text2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Actions

    private func createManualBackup() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: BackupStore.fileExtension) ?? .data]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = BackupStore.automaticFilename()
        guard panel.runModal() == .OK, var url = panel.url else { return }
        if url.pathExtension != BackupStore.fileExtension {
            url = url.deletingPathExtension().appendingPathExtension(BackupStore.fileExtension)
        }
        model.createManualBackup(to: url)
    }

    private func chooseRestoreFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: BackupStore.fileExtension) ?? .data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            _ = try BackupStore.inspect(url)
        } catch {
            model.backupError = error.localizedDescription
            return
        }
        pendingRestoreURL = url
        pendingRestoreName = url.lastPathComponent
        confirmRestore = true
    }

    private func revealInFinder() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: backupsDirectory.path) {
            try? fm.createDirectory(at: backupsDirectory, withIntermediateDirectories: true)
        }
        NSWorkspace.shared.activateFileViewerSelecting([backupsDirectory])
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private struct RetentionCountStepper: View {
    @Binding var count: Int

    private var clamped: Int { min(max(count, 1), 30) }

    var body: some View {
        HStack(spacing: 2) {
            stepButton(systemImage: "minus", enabled: clamped > 1) {
                count = max(1, clamped - 1)
            }
            Text("\(clamped) \(clamped == 1 ? "backup" : "backups")")
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(Theme.text)
                .frame(minWidth: 84)
                .multilineTextAlignment(.center)
                .contentTransition(.numericText())
            stepButton(systemImage: "plus", enabled: clamped < 30) {
                count = min(30, clamped + 1)
            }
        }
        .padding(2)
        .background(Theme.fill(0.05), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.line, lineWidth: 1))
    }

    private func stepButton(systemImage: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(enabled ? Theme.text : Theme.text3.opacity(0.5))
                .frame(width: 26, height: 24)
                .background(RoundedRectangle(cornerRadius: 7).fill(Theme.fill(enabled ? 0.07 : 0.02)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}
