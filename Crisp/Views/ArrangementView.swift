import SwiftUI
import AppKit
import ImageIO

/// Active displays as scaled, drag-to-reposition thumbnails; the main display has a thin strip ("Set as Main
/// Display" is in MainDisplayView).
struct ArrangementView: View {
    @EnvironmentObject var displayManager: DisplayManager
    @State private var draggedID: CGDirectDisplayID?
    @State private var dragOffset: CGSize = .zero
    /// Center guide of the current drag, in screen coordinates (#259).
    @State private var centerGuide: ArrangementSnap.Guide?
    @State private var dragError: String?
    @State private var hoveredID: CGDirectDisplayID?

    private let canvasHeight: CGFloat = 190
    /// Fraction of the canvas the displays fill, leaving room to drag to an edge; computeLayout and
    /// canvasScale share it.
    private let canvasFillRatio: CGFloat = 0.78

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(NSColor.underPageBackgroundColor))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.gray.opacity(0.3), lineWidth: 1)
                        )

                    thumbnails(canvasSize: geo.size)
                }
                .coordinateSpace(.named("arranger"))
            }
            .frame(height: canvasHeight)
            .onDisappear { DisplayIdentifierOverlay.hide() }

            if let err = dragError {
                Text(err)
                    .font(.caption2)
                    .foregroundColor(.red)
                    .padding(.horizontal, 4)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func thumbnails(canvasSize: CGSize) -> some View {
        let layout = computeLayout(canvasSize: canvasSize)
        ForEach(displayManager.displays) { display in
            let rect = layout[display.displayID] ?? CGRect(x: canvasSize.width / 2, y: canvasSize.height / 2, width: 60, height: 40)
            let isDragged = draggedID == display.displayID
            let identified = hoveredID == display.displayID || isDragged
            DisplayThumbnailView(display: display, isDragged: isDragged)
                .frame(width: max(rect.width, 40), height: max(rect.height, 25))
                // Attach before .position: it expands the view to fill the canvas, so a later hit test covers
                // the whole canvas.
                .contentShape(Rectangle())
                .onHover { hovering in
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.72)) {
                        if hovering { hoveredID = display.displayID } else if hoveredID == display.displayID { hoveredID = nil }
                    }
                }
                .gesture(
                    // minimumDistance 0 shows the identifier on press. Fixed "arranger" space: the
                    // thumbnail's own space would jitter.
                    DragGesture(minimumDistance: 0, coordinateSpace: .named("arranger"))
                        .onChanged { value in
                            draggedID = display.displayID
                            updateDrag(for: display, translation: value.translation, canvasSize: canvasSize)
                            DisplayIdentifierOverlay.show(for: display.displayID)
                        }
                        .onEnded { value in
                            // No real movement: just flash the identifier, don't move it.
                            let moved = abs(value.translation.width) + abs(value.translation.height)
                            if moved > 2 {
                                applyDrag(for: display, translation: value.translation, canvasSize: canvasSize)
                            }
                            draggedID = nil
                            dragOffset = .zero
                            centerGuide = nil
                            DisplayIdentifierOverlay.hide()
                        }
                )
                .position(
                    x: rect.midX + (isDragged ? dragOffset.width : 0),
                    y: rect.midY + (isDragged ? dragOffset.height : 0)
                )
                .zIndex(identified ? 2 : 0)
        }

        if let guide = centerGuide, let id = draggedID, let rect = layout[id] {
            let scale = canvasScale(canvasSize: canvasSize)
            let origin = CGDisplayBounds(id).origin
            let toCanvas = { (p: CGPoint) in
                CGPoint(x: rect.minX + (p.x - origin.x) * scale, y: rect.minY + (p.y - origin.y) * scale)
            }
            Path { path in
                path.move(to: toCanvas(guide.from))
                path.addLine(to: toCanvas(guide.to))
            }
            .stroke(Color.accentColor, lineWidth: 1)
            .allowsHitTesting(false)
            .zIndex(2.5)
        }

        // Hover/drag name callout: its own canvas layer (.position swallows an overlay lift; see
        // DisplayNameBadge.lift).
        ForEach(displayManager.displays) { display in
            let rect = layout[display.displayID] ?? CGRect(x: canvasSize.width / 2, y: canvasSize.height / 2, width: 60, height: 40)
            let isDragged = draggedID == display.displayID
            if hoveredID == display.displayID || isDragged {
                DisplayNameBadge(name: display.name, lift: false)
                    .modifier(BadgeAbove(
                        x: rect.midX + (isDragged ? dragOffset.width : 0),
                        topY: rect.minY + (isDragged ? dragOffset.height : 0)
                    ))
                    .zIndex(3)
                    .transition(.opacity)
            }
        }
    }

    private func computeLayout(canvasSize: CGSize) -> [CGDirectDisplayID: CGRect] {
        let displays = displayManager.displays
        guard !displays.isEmpty else { return [:] }

        let allBounds = displays.map { CGDisplayBounds($0.displayID) }
        let minX = allBounds.map { $0.minX }.min() ?? 0
        let minY = allBounds.map { $0.minY }.min() ?? 0
        let maxX = allBounds.map { $0.maxX }.max() ?? 1
        let maxY = allBounds.map { $0.maxY }.max() ?? 1

        let totalW = maxX - minX
        let totalH = maxY - minY
        guard totalW > 0, totalH > 0 else { return [:] }

        let padding: CGFloat = 16
        let availW = canvasSize.width - padding * 2
        let availH = canvasSize.height - padding * 2

        let scale = min(availW / totalW, availH / totalH) * canvasFillRatio
        let scaledW = totalW * scale
        let scaledH = totalH * scale
        let offsetX = padding + (availW - scaledW) / 2
        let offsetY = padding + (availH - scaledH) / 2

        var result: [CGDirectDisplayID: CGRect] = [:]
        for display in displays {
            let bounds = CGDisplayBounds(display.displayID)
            let x = offsetX + (bounds.minX - minX) * scale
            let y = offsetY + (bounds.minY - minY) * scale
            let w = bounds.width * scale
            let h = bounds.height * scale
            result[display.displayID] = CGRect(x: x, y: y, width: w, height: h)
        }
        return result
    }

    private func canvasScale(canvasSize: CGSize) -> CGFloat {
        let allBounds = displayManager.displays.map { CGDisplayBounds($0.displayID) }
        guard !allBounds.isEmpty else { return 0 }
        let minX = allBounds.map { $0.minX }.min() ?? 0
        let minY = allBounds.map { $0.minY }.min() ?? 0
        let maxX = allBounds.map { $0.maxX }.max() ?? 1
        let maxY = allBounds.map { $0.maxY }.max() ?? 1
        let totalW = maxX - minX
        let totalH = maxY - minY
        guard totalW > 0, totalH > 0 else { return 0 }
        let padding: CGFloat = 16
        return min((canvasSize.width - padding * 2) / totalW, (canvasSize.height - padding * 2) / totalH) * canvasFillRatio
    }

    private func snappedScreenRect(for display: DisplayInfo, translation: CGSize, scale: CGFloat) -> ArrangementSnap.Result {
        let proposed = CGDisplayBounds(display.displayID)
            .offsetBy(dx: translation.width / scale, dy: translation.height / scale)
        let others = displayManager.displays
            .filter { $0.displayID != display.displayID }
            .map { CGDisplayBounds($0.displayID) }
        // Resolve overlap first, then edge-snap: displays never overlap, like the native sheet.
        let resolved = resolveOverlaps(proposed, others: others)
        // Center leeway is smaller than the edge one: see docs/ui-notes.md (ArrangementView: center snap leeway).
        return ArrangementSnap.snapped(resolved, others: others, edgeThreshold: 10 / scale, centerThreshold: 4 / scale)
    }

    private func updateDrag(for display: DisplayInfo, translation: CGSize, canvasSize: CGSize) {
        let scale = canvasScale(canvasSize: canvasSize)
        guard scale > 0 else { dragOffset = translation; return }
        let bounds = CGDisplayBounds(display.displayID)
        let snap = snappedScreenRect(for: display, translation: translation, scale: scale)
        dragOffset = CGSize(width: (snap.rect.minX - bounds.minX) * scale,
                            height: (snap.rect.minY - bounds.minY) * scale)
        centerGuide = snap.centerGuide
    }

    private func applyDrag(for display: DisplayInfo, translation: CGSize, canvasSize: CGSize) {
        let scale = canvasScale(canvasSize: canvasSize)
        guard scale > 0 else { return }
        let snapped = snappedScreenRect(for: display, translation: translation, scale: scale).rect
        let newX = Int(snapped.minX.rounded())
        let newY = Int(snapped.minY.rounded())

        Task { @MainActor in
            let ok = await ArrangementService.shared.setPosition(
                x: newX, y: newY, for: display.displayID, among: displayManager.displays)
            if !ok {
                withAnimation(.easeInOut(duration: 0.2)) {
                    dragError = String(localized: "Failed to arrange displays. Please try again.")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    withAnimation { self.dragError = nil }
                }
            }
        }
    }
}

// MARK: - Snap Logic

/// Pushes `rect` out of overlapping displays, iterating against multiple neighbors (capped to avoid
/// oscillation).
func resolveOverlaps(_ rect: CGRect, others: [CGRect]) -> CGRect {
    var r = rect
    for _ in 0..<32 {
        guard let o = others.first(where: { overlapExtents($0, r) != nil }) else { break }
        r = snapToDominantSide(r, of: o)
    }
    return r
}

/// Places `r` flush against the side of `o` the drag pulls toward.
private func snapToDominantSide(_ r: CGRect, of o: CGRect) -> CGRect {
    var out = r
    let dx = r.midX - o.midX
    let dy = r.midY - o.midY
    // Prefers side-by-side; stacks vertically only when the drag is clearly more vertical and the pull is
    // real.
    // Measured: see docs/ui-notes.md (ArrangementView: verticalPullFloor bias)
    let verticalPullFloor = min(r.height, o.height) * 0.5
    if abs(dy) > abs(dx) * 1.8 && abs(dy) > verticalPullFloor {
        out.origin.y = dy >= 0 ? o.maxY : o.minY - r.height
    } else {
        out.origin.x = dx >= 0 ? o.maxX : o.minX - r.width
    }
    return out
}

/// Positive overlap size, or nil when rects only touch or are disjoint.
private func overlapExtents(_ a: CGRect, _ b: CGRect) -> (x: CGFloat, y: CGFloat)? {
    let ox = min(a.maxX, b.maxX) - max(a.minX, b.minX)
    let oy = min(a.maxY, b.maxY) - max(a.minY, b.minY)
    return (ox > 0 && oy > 0) ? (ox, oy) : nil
}

// MARK: - Display Name Badge

/// The dark name callout the native Arrange Displays sheet floats above a hovered display.
struct DisplayNameBadge: View {
    let name: String
    /// Optional second line (the preset preview shows resolution · brightness); nil in the arranger.
    var detail: String? = nil
    /// True (preset preview) lifts the callout above its anchor by its height. False (arranger) places it in
    /// canvas space: .position on a draggable thumbnail swallows an overlay lift.
    var lift: Bool = true
    @State private var height: CGFloat = 0

    private let fill = Color(white: 0.22)

    private var callout: some View {
        VStack(spacing: 0) {
            VStack(spacing: 1) {
                Text(name)
                    .font(.caption)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(fill)
            )
            BadgeTail()
                .fill(fill)
                .frame(width: 12, height: 6)
        }
        .fixedSize()
        .shadow(color: .black.opacity(0.3), radius: 2.5, y: 1)
    }

    var body: some View {
        Group {
            if lift {
                callout
                    .background(GeometryReader { g in
                        Color.clear.preference(key: BadgeHeightKey.self, value: g.size.height)
                    })
                    .onPreferenceChange(BadgeHeightKey.self) { if $0 > 0 { height = $0 } }
                    .offset(y: -height)   // lift fully above; tail meets the anchor's top edge
            } else {
                callout
            }
        }
        .allowsHitTesting(false)
    }
}

private struct BadgeHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// Places a callout so its tail tip lands on (x, topY), measuring its height (seeded so the first frame is
/// placed).
private struct BadgeAbove: ViewModifier {
    let x: CGFloat
    let topY: CGFloat
    @State private var height: CGFloat = 28

    func body(content: Content) -> some View {
        content
            .background(GeometryReader { g in
                Color.clear.preference(key: BadgeHeightKey.self, value: g.size.height)
            })
            .onPreferenceChange(BadgeHeightKey.self) { if $0 > 0 { height = $0 } }
            .position(x: x, y: topY - height / 2)
    }
}

private struct BadgeTail: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.midX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.closeSubpath()
        return p
    }
}

// MARK: - Display Thumbnail

struct DisplayThumbnailView: View {
    let display: DisplayInfo
    let isDragged: Bool

    @State private var wallpaper: NSImage?

    var body: some View {
        // Color.clear adopts the parent's frame, so the aspect-fill wallpaper clips to it instead of bleeding
        // into the neighbor.
        Color.clear
        .overlay {
            if let wallpaper {
                Image(nsImage: wallpaper)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle().fill(fallbackFill)
            }
        }
        .overlay(alignment: .top) {
            if display.isMain {
                Rectangle()
                    .fill(.white.opacity(0.8))
                    .frame(height: 2.5)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(
                    isDragged ? Color.accentColor : Color.white.opacity(0.5),
                    lineWidth: isDragged ? 1.5 : 1
                )
        )
        // No scale-up on drag (native doesn't, and it read as overlap); a deeper shadow gives the lifted cue.
        .shadow(color: .black.opacity(isDragged ? 0.28 : 0.18),
                radius: isDragged ? 5 : 3, x: 0, y: isDragged ? 2 : 1)
        .animation(.spring(response: 0.2, dampingFraction: 0.8), value: isDragged)
        .task(id: display.displayID) {
            wallpaper = await DesktopWallpaper.image(for: display.displayID)
        }
    }

    private var fallbackFill: AnyShapeStyle {
        display.isBuiltin
        ? AnyShapeStyle(LinearGradient(
            colors: [.blue.opacity(0.75), .purple.opacity(0.65)],
            startPoint: .topLeading, endPoint: .bottomTrailing))
        : AnyShapeStyle(Color(NSColor.controlBackgroundColor))
    }
}

// MARK: - Desktop Wallpaper

/// Downsampled wallpaper thumbnail per display, cached for the session (a wallpaper change needs a relaunch).
@MainActor
enum DesktopWallpaper {
    private static var cache: [CGDirectDisplayID: NSImage] = [:]

    static func image(for displayID: CGDirectDisplayID, maxPixel: Int = 400) async -> NSImage? {
        if let cached = cache[displayID] { return cached }
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[key] as? NSNumber)?.uint32Value == displayID
        }), let url = NSWorkspace.shared.desktopImageURL(for: screen) else {
            return nil
        }
        let image = await Task.detached(priority: .userInitiated) {
            downsample(url: url, maxPixel: maxPixel)
        }.value
        if let image { cache[displayID] = image }
        return image
    }

    nonisolated private static func downsample(url: URL, maxPixel: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}

// MARK: - Physical Display Identifier

/// Red border around the physical display a thumbnail maps to, like the native sheet; one click-through
/// overlay window is reused.
@MainActor
enum DisplayIdentifierOverlay {
    private static var window: NSWindow?
    private static var shownID: CGDirectDisplayID?

    static func show(for displayID: CGDirectDisplayID) {
        guard shownID != displayID else { return }
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[key] as? NSNumber)?.uint32Value == displayID
        }) else { hide(); return }
        shownID = displayID
        let w = window ?? makeWindow()
        window = w
        w.setFrame(screen.frame, display: true)
        w.orderFrontRegardless()
    }

    /// Hides only if `displayID` is the one framed, so a hover-exit can't clear a border another thumbnail
    /// just raised.
    static func hide(for displayID: CGDirectDisplayID) {
        if shownID == displayID { hide() }
    }

    static func hide() {
        shownID = nil
        window?.orderOut(nil)
    }

    private static func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: .zero, styleMask: .borderless,
                         backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.level = .screenSaver
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        let border = NSView()
        border.wantsLayer = true
        border.layer?.borderColor = NSColor.systemRed.cgColor
        border.layer?.borderWidth = 7
        border.layer?.cornerRadius = 10
        border.autoresizingMask = [.width, .height]
        w.contentView = border
        return w
    }
}
