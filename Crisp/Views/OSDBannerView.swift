import SwiftUI

/// State behind one OSD banner (name, glyph pair, level 0...1), mutated by OSDBannerService on each key
/// press.
@available(macOS 26.0, *)
@MainActor
final class OSDBannerModel: ObservableObject {
    @Published var title = ""
    @Published var image: OSDImage = .brightness
    @Published var level = 0.0
    /// Set for a banner that reports a state in words (the HiDPI shortcut, #369): title over this line, no
    /// track.
    @Published var detail: String?
    @Published var textSymbol = "display"
    /// Whether the pointer is on the capsule: the system HUD then grows a knob and a close badge and stays
    /// up.
    @Published var hovering = false
    /// Counts the glyph's bounces on macOS 27.2, see OSDSegmentedLevel.bounces.
    @Published var bounce = 0
    /// Takes a level the pointer set on the track (0...1), set by OSDBannerService.
    var slide: ((Double) -> Void)?
    var dismiss: (() -> Void)?
}

/// The banner OSDBannerService draws on macOS 26, styled like the system brightness/volume capsule; sizes
/// tuned against a screenshot of the native one.
@available(macOS 26.0, *)
struct OSDBannerView: View {
    /// Visible capsule size, measured from the settled native HUD (see OSDBannerService.cornerRadius).
    static var size: CGSize {
        OSDBannerService.drawsSegmentedCapsule ? CGSize(width: 308, height: 66) : CGSize(width: 292, height: 64)
    }

    @ObservedObject var model: OSDBannerModel

    var body: some View {
        if let detail = model.detail {
            OSDTextBannerView(title: model.title, detail: detail, symbol: model.textSymbol)
        } else if OSDBannerService.drawsSegmentedCapsule {
            OSDSegmentedBannerView(model: model)
        } else {
            labelledBody
        }
    }

    private var labelledBody: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(model.title)
                // Fitted at 2x against the native label; glyphs below stay at 13.
                // Measured: see docs/osd-notes.md (Label size and position).
                .font(.system(size: 12.25))
                // Explicit white at 85 percent: .primary reads too thin next to the HUD's label.
                .foregroundStyle(.white)
                .lineLimit(1)
                // 16 pt (the line box at 13 pt), so the track and glyphs land on the HUD's rows.
                .frame(height: 16)
                // Baseline where the HUD's sits; macOS 27 carries its label one row higher.
                .offset(y: OSDBannerService.drawsMacOS27Capsule ? -0.75 : 0.25)
            HStack(spacing: 4) {
                Image(systemName: leadingSymbol)
                    .font(.system(size: 13))
                    .foregroundStyle(.white)
                track
                Image(systemName: trailingSymbol)
                    .font(.system(size: 13))
                    .foregroundStyle(.white)
                    // Mute keeps the slot so the track doesn't grow 27 pt.
                    .opacity(model.image == .mute ? 0 : 1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var track: some View {
        // Two states, as the HUD has: a plain line at rest, or with the pointer on the capsule the panel
        // rows' control (growing knob, glass). Not that control at rest: AppKit draws it live only in a key
        // window, and the panel can't hold key outside a hover.
        // Measured: see docs/osd-notes.md (Track (inactive vs. key window)).
        Group {
            if model.hovering {
                Slider(value: Binding(get: { model.level },
                                      set: { level in
                                          model.level = level
                                          model.slide?(level)
                                      }),
                       in: 0...1)
                    .controlSize(.small)
                    .tint(.white)
                    // Draws the live slider on macOS 27, where the panel is not made key; 26 ignores it and
                    // needs the key window.
                    .environment(\.controlActiveState, .key)
            } else {
                restingTrack
            }
        }
        .frame(height: 16)
        .offset(y: -1)
    }

    /// The line with no pointer: groove, fill to the step, dots; no knob, like the HUD at rest.
    private var restingTrack: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.07)).frame(height: 4)
                Capsule().fill(.white).frame(width: fillWidth(geo.size.width), height: 4)
                ticks
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    /// The fill ends on the tick for the level, except at the top, where it runs to the track's end.
    /// Measured: see docs/osd-notes.md (Track (inactive vs. key window)).
    /// Muted, the system draws no fill at all, not the first tick's stub.
    private func fillWidth(_ width: CGFloat) -> CGFloat {
        if model.image == .mute { return 0 }
        return model.level >= 1 ? width : Self.tickInset + (width - 2 * Self.tickInset) * model.level
    }

    /// Distance of the tick dots' centres from each track end.
    /// Measured: see docs/osd-notes.md (Track (inactive vs. key window)).
    private static let tickInset: CGFloat = 4.5

    /// The 16 steps the keys move between: 2 pt dots, 6 pt below the track's centre line. The pointer takes
    /// them away with the whole resting track, as on the HUD.
    private var ticks: some View {
        HStack(spacing: 0) {
            ForEach(0..<17) { tick in
                // Measured: see docs/osd-notes.md (Track (inactive vs. key window)).
                Circle().fill(.white.opacity(OSDBannerService.drawsMacOS27Capsule ? 0.19 : 0.11))
                    .frame(width: 2, height: 2)
                if tick < 16 { Spacer(minLength: 0) }
            }
        }
        .padding(.horizontal, Self.tickInset - 1)
        .offset(y: 6)
    }

    /// Eject never reaches this path (BrightnessKeyService sends only brightness, volume, mute); it takes the
    /// brightness glyphs.
    private var leadingSymbol: String {
        switch model.image {
        case .volume: return "speaker.fill"
        case .mute: return "speaker.slash.fill"
        case .brightness, .eject: return "sun.min.fill"
        }
    }

    private var trailingSymbol: String {
        switch model.image {
        case .volume, .mute: return "speaker.wave.3.fill"
        case .brightness, .eject: return "sun.max.fill"
        }
    }
}

/// A banner that says what changed instead of a level: display glyph, bold state, a line under it (HiDPI
/// shortcut, #369). The glyph sits where the level banner's does on macOS 27.2.
@available(macOS 26.0, *)
struct OSDTextBannerView: View {
    let title: String
    let detail: String
    let symbol: String

    var body: some View {
        // Laid out at the capsule's final size and scaled with it, so the text shrinks with the capsule on
        // exit.
        GeometryReader { geometry in
            row
                .frame(width: OSDBannerView.size.width, height: OSDBannerView.size.height)
                .scaleEffect(geometry.size.width / OSDBannerView.size.width)
                .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }

    private var row: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .medium))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                Text(verbatim: detail)
                    .font(.system(size: 12))
                    .opacity(0.7)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .foregroundStyle(.white)
        .padding(.leading, 16.25)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}
