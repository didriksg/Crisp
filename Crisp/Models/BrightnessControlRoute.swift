import Foundation

/// How an external's brightness is done, as the Brightness Control row shows it: Hardware is
/// the backlight over DDC, Software is the gamma table.
enum BrightnessControlRoute: Equatable {
    case hardware, software

    struct Row: Equatable {
        let visible: Bool
        let shown: BrightnessControlRoute
        let hardwareSelectable: Bool
        /// Software shows because three writes failed, not by choice: it ends at the next reconnect
        /// unless a click saves it.
        let fallback: Bool
        /// A fallback on a monitor that took a write since it came online: it had hardware control
        /// and lost it. The panel says so under the slider. Not for a monitor that never answered.
        var lostHardware = false
    }

    /// `choseSoftware`: the saved choice. `ddcAvailable`: nil before the first write settles it,
    /// false once three writes in a row failed. `ddcReachable`: a DDC channel exists or a write
    /// succeeded since coming online; it tells a monitor that lost DDC (shown, as Software) from
    /// one that never had it (hidden). `ddcOff`: the Hardware Control switch is off (#346), so
    /// software is the only route and the row hides. `ddcAnswered`: a write succeeded since coming online.
    static func row(choseSoftware: Bool, ddcOff: Bool = false, hdr: Bool, ddcAvailable: Bool?,
                    ddcReachable: Bool, ddcAnswered: Bool = false) -> Row {
        if ddcOff { return Row(visible: false, shown: .software, hardwareSelectable: false, fallback: false) }
        let fallback = !choseSoftware && !hdr && ddcAvailable == false
        return Row(
            visible: choseSoftware || ddcAvailable == true || ddcReachable,
            shown: choseSoftware || hdr || ddcAvailable == false ? .software : .hardware,
            hardwareSelectable: !hdr,
            fallback: fallback,
            lostHardware: fallback && ddcAnswered
        )
    }

    /// Whether a wake or connection pass writes the level over DDC again: after a fallback that the wake or
    /// connection caused (`latchedWhileSettling`, DDCSettleLatch), or to clear software dimming left over on a
    /// display confirmed on DDC. `forcedSoftware`: the saved choice, or DDC turned off (#346).
    static func shouldRetryDDC(
        brightness: Double,
        gammaBlendThreshold: Double,
        forcedSoftware: Bool,
        hdr: Bool,
        ddcAvailable: Bool?,
        latchedWhileSettling: Bool,
        softwareFactor: Double?
    ) -> Bool {
        guard brightness <= 100, !hdr, !forcedSoftware else { return false }
        let leftoverDim = brightness >= gammaBlendThreshold && (softwareFactor ?? 1) < 1
        if ddcAvailable == true { return leftoverDim }
        return latchedWhileSettling && (ddcAvailable == false || leftoverDim)
    }
}
