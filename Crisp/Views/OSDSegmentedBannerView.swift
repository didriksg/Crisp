import SwiftUI

/// Banner content on macOS 27.2+, where the system HUD dropped the label and end glyphs for one glyph and a
/// 16-segment bar.
/// Measured: see docs/osd-notes.md (macOS 27.2 capsule shape and content).
@available(macOS 26.0, *)
struct OSDSegmentedBannerView: View {
    @ObservedObject var model: OSDBannerModel

    private static let glyphLeading: CGFloat = 16.25
    private static let barLeading: CGFloat = 62.5
    /// Suns are centred; speakers align on their leading edge so the speaker stays put as waves come and go.
    private static let sunCentre: CGFloat = 36.25
    private static let rowOffset: CGFloat = -0.25
    private static let emptyLift = 28.0 / 255

    /// Drawn at the capsule's final size and scaled with it, as the system's content shrinks on exit; laid
    /// out at each size, the fixed bar slides into the right end.
    var body: some View {
        GeometryReader { geometry in
            row
                .frame(width: OSDBannerView.size.width, height: OSDBannerView.size.height)
                .scaleEffect(geometry.size.width / OSDBannerView.size.width)
                .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }

    private var row: some View {
        HStack(spacing: 0) {
            // Glyphs differ in size, so a level change inside an animation slid the new one in from the old
            // one's place; the system swaps in place. The bounce is its own effect and still runs.
            glyph
                .transaction { $0.animation = nil }
                .frame(width: Self.barLeading, alignment: .leading)
            bar
                .frame(width: OSDSegmentedLevel.barLength)
            Spacer(minLength: 0)
        }
        .offset(y: Self.rowOffset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var kind: OSDSegmentedLevel.Kind { model.image.segmentedKind }

    @ViewBuilder private var glyph: some View {
        let image = Image(systemName: OSDSegmentedLevel.symbolName(kind, level: model.level))
            .font(.system(size: 25.5, weight: .medium))
            .foregroundStyle(.white)
            .symbolEffect(.bounce, value: model.bounce)
        if kind == .brightness {
            image
                .frame(width: 2 * (Self.sunCentre - Self.glyphLeading))
                .padding(.leading, Self.glyphLeading)
        } else {
            image.padding(.leading, Self.glyphLeading)
        }
    }

    /// The pointer turns the segments into the live slider, as on 27.0.
    @ViewBuilder private var bar: some View {
        if model.hovering {
            Slider(value: Binding(get: { model.level },
                                  set: { level in
                                      // A drag to an end bounces the glyph, as a key press does.
                                      if OSDSegmentedLevel.bounces(wasUp: true, from: kind, model.level, to: kind, level) {
                                          model.bounce += 1
                                      }
                                      model.level = level
                                      model.slide?(level)
                                  }),
                   in: 0...1)
                .controlSize(.small)
                .tint(.white)
                .environment(\.controlActiveState, .key)
        } else {
            ZStack(alignment: .leading) {
                SegmentsShape()
                    .fill(.white.opacity(Self.emptyLift))
                    .blendMode(.plusLighter)
                SegmentsShape()
                    .fill(.white)
                    .mask(alignment: .leading) {
                        Rectangle().frame(width: kind == .mute ? 0 : OSDSegmentedLevel.fillLength(level: model.level))
                    }
            }
            .frame(height: 4)
        }
    }
}

extension OSDImage {
    var segmentedKind: OSDSegmentedLevel.Kind {
        switch self {
        case .volume: return .volume
        case .mute: return .mute
        case .brightness, .eject: return .brightness
        }
    }
}

private struct SegmentsShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let radius = rect.height / 2
        let count = OSDSegmentedLevel.segmentCount
        for index in 0..<count {
            let segment = CGRect(x: rect.minX + OSDSegmentedLevel.segmentStart(index), y: rect.minY,
                                 width: OSDSegmentedLevel.segmentWidth, height: rect.height)
            let leading = index == 0 ? radius : 0
            let trailing = index == count - 1 ? radius : 0
            path.addRoundedRect(in: segment, cornerRadii: RectangleCornerRadii(
                topLeading: leading, bottomLeading: leading, bottomTrailing: trailing, topTrailing: trailing))
        }
        return path
    }
}
