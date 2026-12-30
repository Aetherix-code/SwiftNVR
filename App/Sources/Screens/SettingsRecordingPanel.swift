import SwiftUI
import SwiftNVRKit
import AppKit

/// Settings pane for recordings: storage location and usage, retention window and bulk delete.
struct SettingsRecordingPanel: View {
    @Environment(AppModel.self) private var model

    @State private var confirmDelete = false
    @State private var diskFreeBytes: Int64?
    @State private var diskTotalBytes: Int64?
    @State private var appUsageBytes: Int64 = 0

    private var directory: URL { model.recordingsDirectory }
    private var isCustomLocation: Bool { model.settings.recordingsDirectoryPath != nil }
    private var totalRecordedBytes: Int64 {
        model.recordings.reduce(Int64(0)) { $0 + $1.sizeBytes }
    }

    var body: some View {
        VStack(spacing: 12) {
            storageCard
            fileLengthCard
            diskLimitCard
            retentionCard
            deleteCard
        }
        .task {
            refreshDisk()
            model.refreshRecordings()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { break }
                model.refreshRecordings()
                refreshDisk()
            }
        }
    }

    // MARK: - Storage

    private var storageCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(title: "Storage", subtitle: "Where clips are saved and how much disk space they use") {
                    Button {
                        revealInFinder()
                    } label: {
                        Label("Show in Finder", systemImage: "folder")
                    }
                    .buttonStyle(ChromeButtonStyle(small: true))
                    .disabled(model.isChangingRecordingsDirectory)
                    Button {
                        chooseRecordingsFolder()
                    } label: {
                        Label("Change…", systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(ChromeButtonStyle(small: true))
                    .disabled(model.isChangingRecordingsDirectory)
                    if isCustomLocation {
                        Button {
                            Task { await model.changeRecordingsDirectory(to: nil) }
                        } label: {
                            Text("Use Default")
                        }
                        .buttonStyle(ChromeButtonStyle(small: true))
                        .disabled(model.isChangingRecordingsDirectory)
                    }
                }

                InfoRow(
                    label: "Folder",
                    value: directory.path,
                    monospaced: true,
                    truncation: .middle
                )

                if isCustomLocation && !FileManager.default.fileExists(atPath: directory.path) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                        Text("Folder not available — the drive may be unplugged. Recording resumes when it reappears.")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.text2)
                    }
                    .padding(.top, 2)
                }

                InfoRow(
                    label: "Recordings",
                    value: "\(model.recordings.count) \(model.recordings.count == 1 ? "file" : "files") · \(formatBytes(totalRecordedBytes))"
                )

                InfoRow(
                    label: "SwiftNVR data",
                    value: "\(formatBytes(appUsageBytes)) of \(model.settings.storageLimitGB) GB limit"
                ) {
                    VStack(alignment: .leading, spacing: 5) {
                        ProgressBar(fraction: appUsageFraction, height: 5)
                        Text("Recordings, snapshots and database")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.text3)
                    }
                    .padding(.top, 2)
                }

                InfoRow(label: "Disk", value: diskSummary) {
                    if let fraction = diskFraction {
                        VStack(alignment: .leading, spacing: 5) {
                            ProgressBar(fraction: fraction, height: 5)
                            Text("\(formatBytes(usedDiskBytes)) used · \(formatBytes(diskFreeBytes ?? 0)) free")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.text3)
                        }
                        .padding(.top, 2)
                    }
                }
            }
        }
    }

    private var diskSummary: String {
        guard let free = diskFreeBytes, let total = diskTotalBytes, total > 0 else {
            return "Unavailable"
        }
        return "\(formatBytes(free)) free of \(formatBytes(total))"
    }

    private var appUsageFraction: Double {
        let limitBytes = Double(max(5, model.settings.storageLimitGB)) * Double(AppPaths.bytesPerGigabyte)
        guard limitBytes > 0 else { return 0 }
        return min(max(Double(appUsageBytes) / limitBytes, 0), 1)
    }

    private var usedDiskBytes: Int64 {
        guard let free = diskFreeBytes, let total = diskTotalBytes else { return 0 }
        return max(0, total - free)
    }

    private var diskFraction: Double? {
        guard let free = diskFreeBytes, let total = diskTotalBytes, total > 0 else { return nil }
        return min(max(Double(total - free) / Double(total), 0), 1)
    }

    private func refreshDisk() {
        let dir = directory
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        guard let values = try? dir.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeTotalCapacityKey
        ]) else { return }
        if let available = values.volumeAvailableCapacityForImportantUsage {
            diskFreeBytes = available
        } else if let available = values.volumeAvailableCapacity {
            diskFreeBytes = Int64(available)
        }
        if let total = values.volumeTotalCapacity {
            diskTotalBytes = Int64(total)
        }
        appUsageBytes = AppPaths.storageUsageBytes(recordingsDirectory: directory)
    }

    // MARK: - File length

    private var fileLengthCard: some View {
        let options = [1, 5, 10, 15, 30, 60]
        let current = model.settings.recordingSegmentMinutes
        return Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(
                    title: "Recording files",
                    subtitle: "How long each MP4 file records before a new file is started. Existing files keep their current length."
                )
                HStack(spacing: 12) {
                    Text("File length")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.text2)
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        ForEach(options, id: \.self) { minutes in
                            ChipButton(title: "\(minutes) min", isOn: current == minutes) {
                                var updated = model.settings
                                updated.recordingSegmentMinutes = minutes
                                model.settings = updated
                                model.saveSettings()
                            }
                        }
                    }
                }
                .padding(.vertical, 8)
                .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
            }
        }
    }

    // MARK: - Disk limit

    private var diskLimitCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(
                    title: "Disk Limit",
                    subtitle: "When SwiftNVR's total disk usage exceeds this limit, the oldest recordings are deleted automatically"
                )
                HStack(spacing: 12) {
                    Text("Allow SwiftNVR to use")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.text2)
                    Spacer(minLength: 8)
                    StorageLimitStepper(gigabytes: model.settingsBinding(\.storageLimitGB))
                }
                .padding(.vertical, 8)
                .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
            }
        }
    }

    // MARK: - Retention

    private var retentionCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(title: "Retention", subtitle: "Recordings older than this are deleted automatically")
                HStack(spacing: 12) {
                    Text("Keep recordings for")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.text2)
                    Spacer(minLength: 8)
                    RetentionStepper(days: model.settingsBinding(\.recordingRetentionDays))
                }
                .padding(.vertical, 8)
                .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
            }
        }
    }

    // MARK: - Delete

    private var deleteCard: some View {
        let count = model.recordings.count
        let empty = count == 0
        return Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(title: "Delete", subtitle: "Removes every saved clip from all cameras")
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(count) \(count == 1 ? "recording" : "recordings") · \(formatBytes(totalRecordedBytes))")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(empty ? Theme.text3 : Theme.text)
                        Text("This cannot be undone.")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.text3)
                    }
                    Spacer(minLength: 8)
                    Button {
                        confirmDelete = true
                    } label: {
                        Label("Delete All Recordings…", systemImage: "trash")
                    }
                    .buttonStyle(ChromeButtonStyle(kind: .danger, small: true))
                    .disabled(empty)
                    .opacity(empty ? 0.45 : 1)
                }
                .padding(.vertical, 8)
                .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
            }
        }
        .confirmationDialog(
            "Delete all recordings?",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("Delete All Recordings", role: .destructive) {
                model.deleteAllRecordings()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All saved clips from every camera are removed from disk. This cannot be undone.")
        }
    }

    // MARK: - Finder

    private func chooseRecordingsFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose where SwiftNVR saves recordings"
        panel.prompt = "Select"
        if panel.runModal() == .OK, let url = panel.url {
            Task { await model.changeRecordingsDirectory(to: url) }
        }
    }

    private func revealInFinder() {
        let dir = directory
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        NSWorkspace.shared.activateFileViewerSelecting([dir])
    }
}

// MARK: - Rows

private struct InfoRow<Content: View>: View {
    let label: String
    let value: String
    var monospaced = false
    var truncation: Text.TruncationMode = .tail
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                Text(label)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.text2)
                    .fixedSize()
                Text(value)
                    .font(.system(size: monospaced ? 11.5 : 12.5, weight: .medium, design: monospaced ? .monospaced : .default))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .truncationMode(truncation)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            content()
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

extension InfoRow where Content == EmptyView {
    init(label: String, value: String, monospaced: Bool = false, truncation: Text.TruncationMode = .tail) {
        self.init(label: label, value: value, monospaced: monospaced, truncation: truncation) { EmptyView() }
    }
}

private struct StorageLimitStepper: View {
    @Binding var gigabytes: Int
    /// Typed text, applied only on Save or Enter: applying each keystroke would pass through
    /// tiny limits ("5" on the way to "500") and delete recordings.
    @State private var draft = ""

    private let step = 5
    private let minGB = 5
    private let maxGB = 16384

    private var clamped: Int { min(max(gigabytes, minGB), maxGB) }
    private var typed: Int? { Int(draft.filter(\.isNumber)) }
    private var hasUnsavedValue: Bool { typed != nil && typed != clamped }

    var body: some View {
        HStack(spacing: 8) {
            if hasUnsavedValue {
                Button("Save") { save() }
                    .buttonStyle(ChromeButtonStyle(small: true))
            }
            HStack(spacing: 2) {
                stepButton(systemImage: "minus", enabled: clamped > minGB) {
                    set(clamped - step)
                }
                HStack(spacing: 3) {
                    TextField("", text: $draft)
                        .textFieldStyle(.plain)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 52)
                        .onSubmit { save() }
                    Text("GB")
                }
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(Theme.text)
                .frame(minWidth: 76)
                stepButton(systemImage: "plus", enabled: clamped < maxGB) {
                    set(clamped + step)
                }
            }
            .padding(2)
            .background(Theme.fill(0.05), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.line, lineWidth: 1))
        }
        .onAppear { draft = "\(clamped)" }
        .onChange(of: gigabytes) { _, _ in draft = "\(clamped)" }
    }

    private func save() {
        set(typed ?? clamped)
    }

    private func set(_ value: Int) {
        let newValue = min(max(value, minGB), maxGB)
        draft = "\(newValue)"
        if newValue != gigabytes { gigabytes = newValue }
    }

    private func stepButton(systemImage: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(enabled ? Theme.text : Theme.text3.opacity(0.5))
                .frame(width: 26, height: 24)
                .background(RoundedRectangle(cornerRadius: 7).fill(Theme.fill(enabled ? 0.07 : 0.02)))
                .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

private struct RetentionStepper: View {
    @Binding var days: Int

    private var clampedDays: Int { min(max(days, 1), 365) }

    var body: some View {
        HStack(spacing: 2) {
            stepButton(systemImage: "minus", enabled: clampedDays > 1) {
                days = min(max(clampedDays - 1, 1), 365)
            }
            Text("\(clampedDays) \(clampedDays == 1 ? "day" : "days")")
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(Theme.text)
                .frame(minWidth: 76)
                .multilineTextAlignment(.center)
                .contentTransition(.numericText())
            stepButton(systemImage: "plus", enabled: clampedDays < 365) {
                days = min(max(clampedDays + 1, 1), 365)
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
                .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

// MARK: - Helpers

private func formatBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}
