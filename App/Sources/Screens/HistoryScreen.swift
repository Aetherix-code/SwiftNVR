import SwiftUI
import SwiftNVRKit

private enum HistoryRange: String, CaseIterable, Identifiable {
    case today = "Today"
    case week = "7 days"
    case month = "30 days"
    case all = "All"

    var id: String { rawValue }
}

private enum HistoryReviewFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case unreviewed = "Unreviewed"
    case reviewed = "Reviewed"

    var id: String { rawValue }
}

private struct HistoryDayGroup: Identifiable {
    let id: Date
    let title: String
    let events: [DetectionEvent]
}

struct HistoryScreen: View {
    @Environment(AppModel.self) private var model

    @State private var range: HistoryRange = .all
    @State private var selectedDay: Date?
    @State private var cameraID: String?
    @State private var objectClass: ObjectClass?
    @State private var reviewFilter: HistoryReviewFilter = .all

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM"
        return formatter
    }()

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM yyyy"
        return formatter
    }()

    // MARK: - Filtering

    private var dayBinding: Binding<Date> {
        Binding(
            get: { selectedDay ?? Date() },
            set: { newDate in
                selectedDay = Calendar.current.startOfDay(for: newDate)
            }
        )
    }

    private var hasActiveFilters: Bool {
        selectedDay != nil || range != .all || cameraID != nil || objectClass != nil || reviewFilter != .all
    }

    private func matchesDate(_ date: Date) -> Bool {
        let calendar = Calendar.current
        if let selectedDay {
            return calendar.isDate(date, inSameDayAs: selectedDay)
        }
        switch range {
        case .today:
            return calendar.isDateInToday(date)
        case .week:
            guard let start = calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: Date())) else { return true }
            return date >= start
        case .month:
            guard let start = calendar.date(byAdding: .day, value: -29, to: calendar.startOfDay(for: Date())) else { return true }
            return date >= start
        case .all:
            return true
        }
    }

    private var filteredEvents: [DetectionEvent] {
        model.events.filter { event in
            guard matchesDate(event.startedAt) else { return false }
            if let cameraID, event.cameraID != cameraID { return false }
            if let objectClass, event.objectClass != objectClass { return false }
            switch reviewFilter {
            case .all: break
            case .unreviewed: if event.reviewed { return false }
            case .reviewed: if !event.reviewed { return false }
            }
            return true
        }
    }

    private var filteredClips: [CameraRecording] {
        model.recordings.filter { clip in
            guard matchesDate(clip.startedAt) else { return false }
            if let cameraID, clip.cameraID != cameraID { return false }
            return true
        }
    }

    private var dayGroups: [HistoryDayGroup] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: filteredEvents) { calendar.startOfDay(for: $0.startedAt) }
        return grouped.keys.sorted(by: >).map { day in
            HistoryDayGroup(
                id: day,
                title: dayTitle(day, calendar: calendar),
                events: grouped[day, default: []].sorted { $0.startedAt > $1.startedAt }
            )
        }
    }

    private func dayTitle(_ day: Date, calendar: Calendar) -> String {
        if calendar.isDateInToday(day) { return "Today · \(Self.dateFormatter.string(from: day))" }
        if calendar.isDateInYesterday(day) { return "Yesterday · \(Self.dateFormatter.string(from: day))" }
        return Self.dayFormatter.string(from: day)
    }

    private var subtitle: String {
        if let selectedDay {
            return "Events on \(Self.dayFormatter.string(from: selectedDay))"
        }
        switch range {
        case .today: return "Today, \(Self.dateFormatter.string(from: Date()))"
        case .week: return "Last 7 days"
        case .month: return "Last 30 days"
        case .all: return "All recorded events"
        }
    }

    // MARK: - Body

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader(title: "History", subtitle: subtitle) {
                ClassLegend()
            }

            if model.cameras.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 24, weight: .regular))
                        .foregroundStyle(Theme.text3)
                    Text("No cameras yet")
                        .font(.system(size: 13, weight: .medium))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.bottom, 60)
            } else {
                VStack(spacing: 12) {
                    filterCard
                    statsRow
                    resultsCard
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 18)
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
    }

    // MARK: - Filter card

    private var filterCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Filters").font(.system(size: 12.5, weight: .semibold))
                Spacer(minLength: 8)
                if hasActiveFilters {
                    Button("Clear Filters") {
                        clearFilters()
                    }
                    .buttonStyle(ChromeButtonStyle(kind: .ghost, small: true))
                }
            }

            filterRow("Date") {
                HStack(spacing: 6) {
                    ForEach(HistoryRange.allCases) { option in
                        ChipButton(title: option.rawValue, isOn: selectedDay == nil && range == option) {
                            selectedDay = nil
                            range = option
                        }
                    }
                    Rectangle().fill(Theme.line).frame(width: 1, height: 18).padding(.horizontal, 3)
                    HStack(spacing: 5) {
                        Image(systemName: "calendar")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.text3)
                        DatePicker("", selection: dayBinding, displayedComponents: .date)
                            .labelsHidden()
                            .datePickerStyle(.field)
                            .controlSize(.small)
                        if selectedDay != nil {
                            Button {
                                selectedDay = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Theme.text3)
                            }
                            .buttonStyle(.plain)
                            .help("Clear selected day")
                        }
                    }
                    Spacer(minLength: 0)
                }
            }

            filterRow("Camera") {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ChipButton(title: "All cameras", isOn: cameraID == nil) {
                            cameraID = nil
                        }
                        ForEach(model.cameras) { camera in
                            ChipButton(title: camera.name, isOn: cameraID == camera.id) {
                                cameraID = cameraID == camera.id ? nil : camera.id
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }

            filterRow("Detection") {
                HStack(spacing: 6) {
                    ChipButton(title: "All", isOn: objectClass == nil) {
                        objectClass = nil
                    }
                    ForEach(ObjectClass.allCases, id: \.self) { object in
                        ChipButton(title: object.title, isOn: objectClass == object) {
                            objectClass = objectClass == object ? nil : object
                        }
                    }
                    Spacer(minLength: 12)
                    Text("Review")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Theme.text3)
                    ForEach(HistoryReviewFilter.allCases) { option in
                        ChipButton(title: option.rawValue, isOn: reviewFilter == option) {
                            reviewFilter = option
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line, lineWidth: 1))
    }

    private func filterRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Theme.text3)
                .frame(width: 60, alignment: .leading)
            content()
        }
    }

    private func clearFilters() {
        range = .all
        selectedDay = nil
        cameraID = nil
        objectClass = nil
        reviewFilter = .all
    }

    // MARK: - Stats

    private var statsRow: some View {
        HStack(spacing: 12) {
            HistoryStatCard(
                label: "Events",
                value: "\(filteredEvents.count)",
                note: filteredEvents.count == model.events.count
                    ? "All recorded events"
                    : "of \(model.events.count) total"
            )
            HistoryStatCard(
                label: "Clips",
                value: "\(filteredClips.count)",
                note: formatBytes(filteredClips.reduce(Int64(0)) { $0 + $1.sizeBytes })
            )
            HistoryStatCard(
                label: "Cameras",
                value: "\(matchingCameraCount)",
                note: "\(model.liveCameraCount) live now"
            )
            HistoryStatCard(
                label: "Detection",
                value: model.detectionLatencyMs.map { String(format: "%.0f ms", $0) } ?? "—",
                note: "Average Apple Vision time per frame"
            )
        }
    }

    private var matchingCameraCount: Int {
        if cameraID != nil { return 1 }
        if objectClass == nil && reviewFilter == .all {
            return model.cameras.count
        }
        let ids = Set(filteredEvents.map(\.cameraID))
        return model.cameras.filter { ids.contains($0.id) }.count
    }

    // MARK: - Results

    private var resultsCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Events").font(.system(size: 13.5, weight: .semibold)).tracking(-0.1)
                Text("\(filteredEvents.count) matching")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.text3)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)

            if dayGroups.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 22, weight: .regular))
                        .foregroundStyle(Theme.text3)
                    Text(model.events.isEmpty ? "No events yet" : "No events match these filters.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.text3)
                    if hasActiveFilters && !model.events.isEmpty {
                        Button("Clear Filters") {
                            clearFilters()
                        }
                        .buttonStyle(ChromeButtonStyle(small: true))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        ForEach(dayGroups) { group in
                            Section {
                                ForEach(group.events) { event in
                                    HistoryEventRow(event: event) {
                                        model.selectedEventID = event.id
                                        model.route = .inbox
                                    }
                                }
                            } header: {
                                HStack(spacing: 8) {
                                    Text(group.title)
                                        .font(.system(size: 11.5, weight: .semibold))
                                    Text("\(group.events.count) event\(group.events.count == 1 ? "" : "s")")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(Theme.text3)
                                    Spacer(minLength: 0)
                                }
                                .padding(.vertical, 6)
                                .padding(.horizontal, 14)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Theme.card)
                                .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
                            }
                        }
                    }
                    .padding(.bottom, 10)
                }
                .scrollIndicators(.hidden)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line, lineWidth: 1))
    }
}

// MARK: - Event row

struct HistoryEventRow: View {
    @Environment(AppModel.self) private var model
    let event: DetectionEvent
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(event.objectClass.timelineColor)
                    .frame(width: 3, height: 38)

                EventThumbnail(event: event)
                    .frame(width: 74, height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.line, lineWidth: 1))

                VStack(alignment: .leading, spacing: 3) {
                    Text(event.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                    Text(metaText)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text3)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if event.reviewed {
                    Label("Reviewed", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.blue2)
                        .labelStyle(.titleAndIcon)
                } else {
                    Tag(text: "Unreviewed", kind: .calm)
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.text3)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
            .background(hovering ? Color.white.opacity(0.035) : Color.clear)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    private var metaText: String {
        var parts = [event.cameraName, model.timeText(for: event.startedAt), model.durationText(for: event), event.confidenceText]
        if event.zone != "—" { parts.insert("Zone: \(event.zone)", at: 2) }
        return parts.joined(separator: " · ")
    }
}

struct HistoryStatCard: View {
    let label: String
    let value: String
    let note: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Eyebrow(text: label)
            Text(value).font(.system(size: 17, weight: .semibold, design: .monospaced)).tracking(-0.2)
            Text(note).font(.system(size: 11.5)).foregroundStyle(Theme.text3)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line, lineWidth: 1))
    }
}

private func formatBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}
