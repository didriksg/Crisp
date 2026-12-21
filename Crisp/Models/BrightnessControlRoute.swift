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
    }

    /// `choseSoftware`: the saved choice. `ddcAvailable`: nil before the first write settles it,
    /// false once three writes in a row failed. `ddcReachable`: a DDC channel exists or a write
    /// succeeded since coming online; it tells a monitor that lost DDC (shown, as Software) from
    /// one that never had it (hidden). `ddcOff`: the Hardware Control switch is off (#346), so
    /// software is the only route and the row hides.
    static func row(choseSoftware: Bool, ddcOff: Bool = false, hdr: Bool, ddcAvailable: Bool?,
                    ddcReachable: Bool) -> Row {
        if ddcOff { return Row(visible: false, shown: .software, hardwareSelectable: false, fallback: false) }
        return Row(
            visible: choseSoftware || ddcAvailable == true || ddcReachable,
            shown: choseSoftware || hdr || ddcAvailable == false ? .software : .hardware,
            hardwareSelectable: !hdr,
            fallback: !choseSoftware && !hdr && ddcAvailable == false
        )
    }
}
