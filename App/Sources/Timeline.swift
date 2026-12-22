import SwiftUI

struct TimelineSegment: Identifiable {
    enum Kind { case person, animal, face, text, motion }
    let id = UUID()
    let start: Double  // minutes from midnight
    let end: Double
    let kind: Kind
}

struct TimelineData {
    var segments: [TimelineSegment]
    var playhead: Double?
    var playheadLabel: String?
}

/// Placeholder timeline content for M0/M1; real segment index comes with the recorder.
enum TimelineFixtures {
    static func m(_ hour: Double, _ minute: Double) -> Double { hour * 60 + minute }

    static func main() -> TimelineData {
        make(
            people: [
                (m(7, 15), m(7, 17)), (m(12, 20), m(12, 21)), (m(15, 44), m(15, 46)), (m(17, 20), m(17, 22)),
                (m(18, 38), m(18, 43)), (m(18, 42), m(18, 49)), (m(19, 10), m(19, 12)), (m(21, 30), m(21, 33)),
            ],
            animals: [(m(11, 40), m(11, 42)), (m(17, 52), m(17, 54))],
            faces: [(m(9, 5), m(9, 7)), (m(13, 10), m(13, 12)), (m(17, 20), m(17, 23))],
            text: [(m(16, 5), m(16, 6))],
            motion: [
                (m(2, 10), m(2, 14)), (m(6, 40), m(6, 42)), (m(7, 15), m(7, 17)), (m(9, 5), m(9, 7)),
                (m(11, 40), m(11, 42)), (m(12, 20), m(12, 21)), (m(13, 10), m(13, 12)), (m(15, 44), m(15, 46)),
                (m(16, 5), m(16, 6)), (m(17, 20), m(17, 23)), (m(17, 52), m(17, 54)), (m(18, 5), m(18, 7)),
                (m(18, 38), m(18, 49)), (m(19, 10), m(19, 12)), (m(21, 30), m(21, 33)),
            ],
            playhead: m(18, 42.1),
            playheadLabel: "18:42"
        )
    }

    static func history(for cameraIndex: Int) -> TimelineData {
        let playhead = m(18, 42.1)
        switch cameraIndex {
        case 0:
            var data = main()
            data.playhead = nil
            data.playheadLabel = nil
            return data
        case 1:
            return make(
                people: [(m(7, 50), m(7, 52)), (m(12, 5), m(12, 7)), (m(17, 20), m(17, 22)), (m(18, 38), m(18, 43))],
                animals: [],
                faces: [(m(9, 5), m(9, 7)), (m(13, 10), m(13, 12))],
                text: [],
                motion: [(m(7, 50), m(7, 52)), (m(9, 5), m(9, 7)), (m(12, 5), m(12, 7)), (m(13, 10), m(13, 12)), (m(17, 20), m(17, 22)), (m(18, 38), m(18, 43))],
                playhead: playhead
            )
        case 2:
            return make(
                people: [],
                animals: [(m(17, 52), m(17, 54))],
                faces: [],
                text: [],
                motion: [(m(3, 20), m(3, 23)), (m(11, 12), m(11, 14)), (m(17, 52), m(17, 54))],
                playhead: playhead
            )
        case 3:
            return make(
                people: [],
                animals: [],
                faces: [],
                text: [(m(16, 5), m(16, 6))],
                motion: [(m(8, 30), m(8, 32)), (m(16, 5), m(16, 6))],
                playhead: playhead
            )
        case 4:
            return make(
                people: [(m(15, 44), m(15, 46))],
                animals: [],
                faces: [],
                text: [],
                motion: [(m(15, 44), m(15, 46))],
                playhead: playhead
            )
        default:
            return make(
                people: [],
                animals: [],
                faces: [],
                text: [],
                motion: [(m(7, 5), m(7, 8)), (m(18, 0), m(18, 3)), (m(18, 41), m(18, 42))],
                playhead: playhead
            )
        }
    }

    private static func make(
        people: [(Double, Double)],
        animals: [(Double, Double)],
        faces: [(Double, Double)],
        text: [(Double, Double)],
        motion: [(Double, Double)],
        playhead: Double?,
        playheadLabel: String? = nil
    ) -> TimelineData {
        var segments: [TimelineSegment] = []
        for (start, end) in people { segments.append(TimelineSegment(start: start, end: end, kind: .person)) }
        for (start, end) in animals { segments.append(TimelineSegment(start: start, end: end, kind: .animal)) }
        for (start, end) in faces { segments.append(TimelineSegment(start: start, end: end, kind: .face)) }
        for (start, end) in text { segments.append(TimelineSegment(start: start, end: end, kind: .text)) }
        for (start, end) in motion { segments.append(TimelineSegment(start: start, end: end, kind: .motion)) }
        return TimelineData(segments: segments, playhead: playhead, playheadLabel: playheadLabel)
    }
}

struct TimelineTrackView: View {
    let data: TimelineData
    var height: CGFloat = 46
    var showsPlayhead = true

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.028))
                RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.04), lineWidth: 1)
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color(hex: 0x6E91BE).opacity(0.17))
                    .frame(width: max(0, width - 2), height: 10)
                    .offset(x: 1, y: 8)

                ForEach(data.segments) { segment in
                    segmentShape(segment)
                        .frame(width: max(1.5, (segment.end - segment.start) / 1440 * width), height: segment.kind == .motion ? 6 : 10)
                        .offset(x: segment.start / 1440 * width, y: segment.kind == .motion ? 26 : 8)
                }

                if showsPlayhead, let playhead = data.playhead {
                    ZStack(alignment: .topLeading) {
                        Rectangle().fill(.white).frame(width: 1.5, height: geo.size.height - 2)
                        if let label = data.playheadLabel {
                            Text(label)
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Color(hex: 0x080A0E))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(.white, in: RoundedRectangle(cornerRadius: 4))
                                .offset(x: 5, y: 5)
                                .fixedSize()
                        }
                    }
                    .offset(x: playhead / 1440 * width - 0.75, y: 1)
                }
            }
            .frame(width: width, height: geo.size.height)
        }
        .frame(height: height)
    }

    private func segmentShape(_ segment: TimelineSegment) -> some View {
        let color: Color
        switch segment.kind {
        case .person: color = Theme.amber
        case .animal: color = Theme.green
        case .face: color = Theme.purple
        case .text: color = Theme.blue
        case .motion: color = Color(hex: 0xA0B4D2).opacity(0.42)
        }
        return RoundedRectangle(cornerRadius: segment.kind == .motion ? 2 : 3).fill(color)
    }
}

struct TimelineTicksRow: View {
    let labels: [String]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(labels.enumerated()), id: \.offset) { index, label in
                Text(label)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.text3)
                if index < labels.count - 1 {
                    Spacer(minLength: 0)
                }
            }
        }
    }
}

struct MiniLegend: View {
    let color: Color
    let title: String

    var body: some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
            Text(title).font(.system(size: 11)).foregroundStyle(Theme.text3)
        }
    }
}
