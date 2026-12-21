import AppKit
import SwiftUI

/// A slider over whole-number stops that pulls the knob onto a stop near the pointer
/// and lands on the nearest stop on release. The pull happens in the action, which AppKit
/// sends before it draws the knob: snapping through a SwiftUI binding made the knob flip
/// between the pointer and the stop on every mouse event, as SwiftUI moved it after the draw.
struct MagneticSlider: NSViewRepresentable {
    @Binding var value: Double
    let maxValue: Double
    /// What VoiceOver reads: the control's name and the stop in words (the bare value is a stop index).
    let label: String
    let valueText: String
    let onRelease: () -> Void

    func makeNSView(context: Context) -> NSSlider {
        let slider = NSSlider()
        slider.controlSize = .small
        slider.minValue = 0
        slider.maxValue = maxValue
        slider.doubleValue = value
        slider.isContinuous = true
        slider.target = context.coordinator
        slider.action = #selector(Coordinator.changed(_:))
        return slider
    }

    func updateNSView(_ slider: NSSlider, context: Context) {
        context.coordinator.parent = self
        slider.maxValue = maxValue
        if slider.doubleValue != value { slider.doubleValue = value }
        slider.setAccessibilityLabel(label)
        slider.setAccessibilityValueDescription(valueText)
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor
    final class Coordinator: NSObject {
        var parent: MagneticSlider
        init(parent: MagneticSlider) { self.parent = parent }

        @objc func changed(_ slider: NSSlider) {
            // A drag lands on mouse-up. A step from the keyboard or an assistive client has no mouse-up, so
            // it lands at once.
            let event = NSApp.currentEvent?.type
            let dragging = event == .leftMouseDown || event == .leftMouseDragged
            let raw = slider.doubleValue
            slider.doubleValue = dragging ? SliderMagnet.value(raw, pull: 0.4) : raw.rounded()
            parent.value = slider.doubleValue
            if !dragging { parent.onRelease() }
        }
    }
}
