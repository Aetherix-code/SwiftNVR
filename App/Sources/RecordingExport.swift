import AVFoundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SwiftNVRKit

enum RecordingExportError: LocalizedError {
    case sessionUnavailable
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .sessionUnavailable: "Could not create the video export."
        case .failed(let message): "Could not export the recording: \(message)"
        }
    }
}

/// Exports stitched recording compositions as a single MP4 (H.264/AAC).
enum RecordingExporter {
    /// Exports the composition to `url`, reporting fractional progress on the main actor.
    /// Cancelling the calling task cancels the export and removes the partial output file.
    @MainActor
    static func export(
        composition: AVMutableComposition,
        to url: URL,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws {
        try? FileManager.default.removeItem(at: url)
        guard let session = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetHighestQuality
        ) else {
            throw RecordingExportError.sessionUnavailable
        }
        let monitor = Task { @MainActor in
            for await state in session.states(updateInterval: 0.2) {
                guard !Task.isCancelled else { break }
                if case .exporting(let exportProgress) = state {
                    progress(exportProgress.fractionCompleted)
                }
            }
        }
        do {
            try await session.export(to: url, as: .mp4)
            monitor.cancel()
            progress(1)
        } catch {
            monitor.cancel()
            try? FileManager.default.removeItem(at: url)
            if error is CancellationError { throw error }
            throw RecordingExportError.failed(error.localizedDescription)
        }
    }

    /// Suggested file name, e.g. "Front Door 2026-12-27 10-00-00 to 11-00-00.mp4".
    static func defaultFilename(
        cameraName: String,
        start: Date,
        end: Date,
        calendar: Calendar = .current
    ) -> String {
        let cleaned = cameraName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let name = cleaned.isEmpty ? "Camera" : cleaned
        let dayFormatter = DateFormatter()
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.dateFormat = "yyyy-MM-dd"
        let clockFormatter = DateFormatter()
        clockFormatter.locale = Locale(identifier: "en_US_POSIX")
        clockFormatter.dateFormat = "HH-mm-ss"
        if calendar.isDate(start, inSameDayAs: end) {
            return "\(name) \(dayFormatter.string(from: start)) \(clockFormatter.string(from: start)) to \(clockFormatter.string(from: end)).mp4"
        }
        return "\(name) \(dayFormatter.string(from: start)) \(clockFormatter.string(from: start)) to \(dayFormatter.string(from: end)) \(clockFormatter.string(from: end)).mp4"
    }
}

/// Sheet for exporting a camera's recorded clips inside a user-chosen time window as one
/// stitched MP4. Shows the total recorded duration in the window and validates the range.
struct RecordingExportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let camera: Camera
    /// Playhead time when opened from playback; nil when opened from the live view.
    let playbackDate: Date?

    private enum Preset: String, Identifiable {
        case aroundPlayhead, lastHour, last6Hours, last24Hours, today
        var id: String { rawValue }

        var title: String {
            switch self {
            case .aroundPlayhead: "Around playhead"
            case .lastHour: "Last hour"
            case .last6Hours: "Last 6 hours"
            case .last24Hours: "Last 24 hours"
            case .today: "Today"
            }
        }
    }

    private struct PlanRequest: Equatable {
        let start: Date
        let end: Date
        let clips: [CameraRecording]
    }

    private struct PlannedRange: Equatable {
        let start: Date
        let end: Date
    }

    @State private var start: Date
    @State private var end: Date
    @State private var preset: Preset?
    @State private var plan: RecordingWindowPlan = .empty
    /// The range `plan` was computed for; nil until the first check completes.
    @State private var plannedRange: PlannedRange?
    @State private var isExporting = false
    @State private var exportProgress: Double = 0
    @State private var exportError: String?
    @State private var exportNotice: String?
    @State private var savedURL: URL?
    @State private var exportTask: Task<Void, Never>?

    init(camera: Camera, playbackDate: Date?) {
        self.camera = camera
        self.playbackDate = playbackDate
        let initial = Self.defaultWindow(playbackDate: playbackDate, now: Date())
        _start = State(initialValue: initial.start)
        _end = State(initialValue: initial.end)
        _preset = State(initialValue: initial.preset)
    }

    var body: some View {
        ZStack {
            Theme.window.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                Rectangle().fill(Theme.line).frame(height: 1)

                ScrollView {
                    VStack(spacing: 12) {
                        rangeCard
                        summaryCard
                        if let exportError {
                            errorBanner(exportError)
                        }
                        if let exportNotice, exportError == nil {
                            noticeBanner(exportNotice)
                        }
                        if let savedURL, exportError == nil {
                            savedBanner(savedURL)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                }
                .scrollIndicators(.hidden)

                Rectangle().fill(Theme.line).frame(height: 1)
                footer
            }
        }
        .frame(width: 560, height: 580)
        .preferredColorScheme(model.preferredColorScheme)
        .interactiveDismissDisabled(isExporting)
        .onAppear {
            model.refreshRecordings()
        }
        .onDisappear {
            exportTask?.cancel()
        }
        .task(id: planRequest) {
            await refreshPlan(for: planRequest)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Export Recording").font(.system(size: 15, weight: .semibold)).tracking(-0.2)
                Text("\(camera.name) · Stitch recorded clips into one MP4")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(ChromeButtonStyle(kind: .ghost, small: true, iconOnly: true))
            .disabled(isExporting)
            .opacity(isExporting ? 0.4 : 1)
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    // MARK: - Time range

    private var rangeCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                CardHeader(
                    title: "Time range",
                    subtitle: "Recordings overlapping this window are trimmed to the exact start and end."
                )

                HStack(spacing: 6) {
                    ForEach(availablePresets) { option in
                        ChipButton(title: option.title, isOn: preset == option) {
                            applyPreset(option)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .disabled(isExporting)
                .opacity(isExporting ? 0.5 : 1)

                VStack(spacing: 0) {
                    rangeRow("Start", systemImage: "play.circle", date: startBinding)
                    Rectangle().fill(Theme.line).frame(height: 1)
                    rangeRow("End", systemImage: "stop.circle", date: endBinding)
                }
                .padding(.horizontal, 10)
                .background(Theme.fill(0.025), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.line, lineWidth: 1))
            }
        }
    }

    private func rangeRow(_ title: String, systemImage: String, date: Binding<Date>) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 11))
                .foregroundStyle(Theme.text3)
                .frame(width: 14)
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.text2)
            Spacer(minLength: 8)
            DateTimeField(date: date, isEnabled: !isExporting)
                .accessibilityLabel(title)
        }
        .padding(.vertical, 6)
    }

    private var availablePresets: [Preset] {
        playbackDate == nil
            ? [.lastHour, .last6Hours, .last24Hours, .today]
            : [.aroundPlayhead, .lastHour, .last6Hours, .last24Hours, .today]
    }

    private var startBinding: Binding<Date> {
        Binding(
            get: { start },
            set: { newValue in
                guard newValue != start else { return }
                start = newValue
                rangeEdited()
            }
        )
    }

    private var endBinding: Binding<Date> {
        Binding(
            get: { end },
            set: { newValue in
                guard newValue != end else { return }
                end = newValue
                rangeEdited()
            }
        )
    }

    private func rangeEdited() {
        preset = nil
        exportError = nil
        exportNotice = nil
        savedURL = nil
    }

    private func applyPreset(_ option: Preset) {
        let window = Self.window(for: option, playbackDate: playbackDate, now: Date())
        start = window.start
        end = window.end
        preset = option
        exportError = nil
        exportNotice = nil
        savedURL = nil
    }

    // MARK: - Summary / validation

    @ViewBuilder
    private var summaryCard: some View {
        Card {
            if !rangeIsValid {
                statusRow(
                    icon: "exclamationmark.triangle.fill",
                    tint: Theme.amber,
                    title: "End must be after start",
                    message: "Choose an end date and time later than the start. Start is \(RecordingTime.full(for: start)) and end is \(RecordingTime.full(for: end))."
                )
            } else if isChecking {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking recordings in this range…")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.text2)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 40, alignment: .leading)
            } else if plan.duration <= 0.05 {
                statusRow(
                    icon: "video.slash",
                    tint: Theme.amber,
                    title: "No recordings in this range",
                    message: "\(camera.name) has no recorded clips between \(RecordingTime.full(for: start)) and \(RecordingTime.full(for: end)). Try a wider range or another day."
                )
            } else {
                readySummary
            }
        }
    }

    private var readySummary: some View {
        let windowDuration = end.timeIntervalSince(start)
        let clips = plan.clipCount
        let gaps = plan.gapCount
        let coverage = windowDuration > 0 ? Int((min(plan.duration / windowDuration, 1) * 100).rounded()) : 0
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Recordings in window").font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 8)
                Tag(text: "\(clips) \(clips == 1 ? "clip" : "clips")", kind: .blue)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(CameraViewerModel.durationString(plan.duration))
                    .font(.system(size: 26, weight: .semibold, design: .monospaced))
                    .tracking(-0.5)
                    .foregroundStyle(Theme.text)
                Text("total duration")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.text3)
                Spacer(minLength: 8)
                Text("\(coverage)% of \(CameraViewerModel.durationString(windowDuration)) window")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(1)
            }
            Text(summaryDetail(gaps: gaps))
                .font(.system(size: 11))
                .foregroundStyle(Theme.text3)
        }
    }

    private func summaryDetail(gaps: Int) -> String {
        let base = "Continuous MP4 from \(RecordingTime.full(for: start)) to \(RecordingTime.full(for: end))."
        if gaps > 0 {
            return base + " \(gaps) \(gaps == 1 ? "gap is" : "gaps are") skipped."
        }
        return base
    }

    private func statusRow(icon: String, tint: Color, title: String, message: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Theme.text)
                Text(message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.text2)
                    .lineSpacing(1)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: - Feedback banners

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11))
                .padding(.top, 1)
            Text(message)
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .foregroundStyle(Theme.red)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Theme.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.red.opacity(0.3), lineWidth: 1))
    }

    private func noticeBanner(_ message: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "info.circle.fill").font(.system(size: 11))
            Text(message).font(.system(size: 12))
            Spacer(minLength: 0)
        }
        .foregroundStyle(Theme.text2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Theme.fill(0.04), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.line, lineWidth: 1))
    }

    private func savedBanner(_ url: URL) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Theme.green)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text("Export complete").font(.system(size: 12, weight: .semibold))
                Text(url.path)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Theme.text2)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } label: {
                Label("Reveal", systemImage: "folder")
            }
            .buttonStyle(ChromeButtonStyle(small: true))
        }
        .padding(10)
        .background(Theme.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.green.opacity(0.3), lineWidth: 1))
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 8) {
            if isExporting {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(exportProgress > 0 ? "Exporting… \(Int((exportProgress * 100).rounded()))%" : "Preparing export…")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Theme.text2)
                            .monospacedDigit()
                        Spacer(minLength: 0)
                    }
                    ProgressBar(fraction: exportProgress, height: 5)
                }
                .frame(width: 260)
                Spacer(minLength: 8)
                Button("Cancel") {
                    cancelExport()
                }
                .buttonStyle(ChromeButtonStyle(kind: .ghost))
            } else {
                Text(footerHint)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    dismiss()
                } label: {
                    Text(savedURL != nil ? "Close" : "Cancel")
                }
                .buttonStyle(ChromeButtonStyle(kind: .ghost))

                Button {
                    beginExport()
                } label: {
                    Label("Export…", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(ChromeButtonStyle(kind: .primary))
                .disabled(!canExport)
                .opacity(canExport ? 1 : 0.45)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var footerHint: String {
        if !rangeIsValid { return "End must be after start" }
        if isChecking { return "Checking recordings…" }
        if plan.duration <= 0.05 { return "No recordings in range" }
        return "\(CameraViewerModel.durationString(plan.duration)) will be exported as one MP4"
    }

    // MARK: - Planning

    private var planRequest: PlanRequest {
        PlanRequest(start: start, end: end, clips: model.recordings(forCamera: camera.id))
    }

    private var rangeIsValid: Bool { end > start }

    /// True while no plan matching the current start/end is available yet. Background refreshes
    /// for the same range (e.g. an active recording growing) keep showing the previous summary
    /// instead of flashing a spinner every few seconds.
    private var isChecking: Bool {
        guard rangeIsValid else { return false }
        return plannedRange != PlannedRange(start: start, end: end)
    }

    private var canExport: Bool {
        rangeIsValid && !isChecking && plan.duration > 0.05 && !isExporting
    }

    private func refreshPlan(for request: PlanRequest) async {
        let range = PlannedRange(start: request.start, end: request.end)
        guard request.end > request.start else {
            plan = .empty
            plannedRange = range
            return
        }
        let newPlan = await RecordingWindowBuilder.plan(clips: request.clips, start: request.start, end: request.end)
        guard !Task.isCancelled else { return }
        plan = newPlan
        plannedRange = range
    }

    // MARK: - Export

    private func beginExport() {
        guard !isExporting else { return }
        // Commit any in-progress date/time text edit before reading the chosen range.
        NSApp.keyWindow?.makeFirstResponder(nil)
        guard rangeIsValid else { return }
        let request = planRequest
        let rangeStart = start
        let rangeEnd = end

        exportError = nil
        exportNotice = nil
        savedURL = nil
        exportProgress = 0
        isExporting = true
        exportTask = Task { @MainActor in
            await prepareAndExport(request: request, rangeStart: rangeStart, rangeEnd: rangeEnd)
            isExporting = false
            exportTask = nil
        }
    }

    /// Re-plans against the current clips so the export matches the committed range, then asks
    /// for a destination and runs the export.
    private func prepareAndExport(request: PlanRequest, rangeStart: Date, rangeEnd: Date) async {
        let plan = await RecordingWindowBuilder.plan(clips: request.clips, start: request.start, end: request.end)
        if Task.isCancelled {
            exportNotice = "Export cancelled."
            return
        }
        guard plan.duration > 0.05 else {
            exportError = "No playable recordings were found in the selected range."
            return
        }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.canCreateDirectories = true
        panel.title = "Export Recording"
        panel.nameFieldStringValue = RecordingExporter.defaultFilename(
            cameraName: camera.name,
            start: rangeStart,
            end: rangeEnd
        )
        guard panel.runModal() == .OK, let url = panel.url else { return }

        await runExport(plan: plan, to: url)
    }

    private func runExport(plan: RecordingWindowPlan, to url: URL) async {
        guard let built = await RecordingWindowBuilder.build(plan: plan) else {
            if Task.isCancelled {
                exportNotice = "Export cancelled."
            } else {
                exportError = "No playable recordings were found in the selected range."
            }
            return
        }
        if Task.isCancelled {
            exportNotice = "Export cancelled."
            return
        }
        do {
            try await RecordingExporter.export(composition: built.composition, to: url) { fraction in
                exportProgress = min(max(fraction, 0), 1)
            }
            savedURL = url
        } catch is CancellationError {
            exportNotice = "Export cancelled."
        } catch {
            let nsError = error as NSError
            if Task.isCancelled || (nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError) {
                exportNotice = "Export cancelled."
            } else {
                exportError = error.localizedDescription
            }
        }
    }

    private func cancelExport() {
        exportTask?.cancel()
    }

    // MARK: - Defaults

    private static func wholeSecond(_ date: Date) -> Date {
        Date(timeIntervalSince1970: floor(date.timeIntervalSince1970))
    }

    private static func defaultWindow(playbackDate: Date?, now: Date) -> (start: Date, end: Date, preset: Preset) {
        let now = wholeSecond(now)
        if let playbackDate {
            let center = wholeSecond(playbackDate)
            let from = center.addingTimeInterval(-1800)
            var to = center.addingTimeInterval(1800)
            if to > now { to = max(now, from.addingTimeInterval(60)) }
            return (from, to, .aroundPlayhead)
        }
        return (now.addingTimeInterval(-3600), now, .lastHour)
    }

    private static func window(for preset: Preset, playbackDate: Date?, now: Date) -> (start: Date, end: Date) {
        let now = wholeSecond(now)
        switch preset {
        case .aroundPlayhead:
            let center = wholeSecond(playbackDate ?? now)
            var from = center.addingTimeInterval(-1800)
            var to = center.addingTimeInterval(1800)
            if to > now { to = max(now, from.addingTimeInterval(60)) }
            if to <= from {
                from = now.addingTimeInterval(-3600)
                to = now
            }
            return (from, to)
        case .lastHour:
            return (now.addingTimeInterval(-3600), now)
        case .last6Hours:
            return (now.addingTimeInterval(-6 * 3600), now)
        case .last24Hours:
            return (now.addingTimeInterval(-24 * 3600), now)
        case .today:
            let dayStart = Calendar.current.startOfDay(for: now)
            return (dayStart, now > dayStart ? now : dayStart.addingTimeInterval(1))
        }
    }
}

/// Native macOS date + time field with seconds precision (NSDatePicker text field & stepper),
/// matching the compact field pickers used elsewhere in the app.
struct DateTimeField: NSViewRepresentable {
    @Binding var date: Date
    var isEnabled = true

    @MainActor
    final class Coordinator: NSObject {
        var parent: DateTimeField

        init(_ parent: DateTimeField) {
            self.parent = parent
        }

        @objc func dateChanged(_ sender: NSDatePicker) {
            parent.date = sender.dateValue
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSDatePicker {
        let picker = NSDatePicker()
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = [.yearMonthDay, .hourMinuteSecond]
        picker.datePickerMode = .single
        picker.controlSize = .small
        picker.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        picker.isBordered = true
        picker.isBezeled = true
        picker.drawsBackground = true
        picker.calendar = .current
        picker.locale = .current
        picker.timeZone = .current
        picker.target = context.coordinator
        picker.action = #selector(Coordinator.dateChanged(_:))
        picker.dateValue = date
        picker.isEnabled = isEnabled
        picker.setContentHuggingPriority(.required, for: .horizontal)
        picker.setContentCompressionResistancePriority(.required, for: .horizontal)
        return picker
    }

    func updateNSView(_ picker: NSDatePicker, context: Context) {
        context.coordinator.parent = self
        if picker.dateValue != date {
            picker.dateValue = date
        }
        if picker.isEnabled != isEnabled {
            picker.isEnabled = isEnabled
        }
    }
}
