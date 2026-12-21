import CoreGraphics

/// Which display IDs need their DDC transport invalidated after a reconfiguration.
enum DDCTopologyChange {
    /// IDs whose fingerprint (identity + channel location) changed, plus ones that went away. An
    /// unchanged ID keeps its in-flight work, so ID reuse across a reconnect and swaps between
    /// identical monitors are caught.
    static func changedChannels(
        previous: [CGDirectDisplayID: String],
        current: [CGDirectDisplayID: String]
    ) -> Set<CGDirectDisplayID> {
        var changed = Set(current.keys.filter { previous[$0] != current[$0] })
        changed.formUnion(previous.keys.filter { current[$0] == nil })
        return changed
    }

    struct Identity {
        let vendor: UInt32
        let model: UInt32
        let serial: UInt32
        let uuid: String?
    }

    /// A display ID that stayed online but now reports another real monitor: macOS can hand an ID over with
    /// no ID leaving the list. The UUID tells two of the same monitor apart; a missing one decides nothing.
    /// A placeholder identity (a wake phantom, #91) is not a swap, so a monitor that reports nothing for a
    /// moment keeps its entry.
    static func isSwap(stored: Identity, live: Identity) -> Bool {
        guard ScreenCount.hasPanel(vendor: stored.vendor, model: stored.model),
              ScreenCount.hasPanel(vendor: live.vendor, model: live.model) else { return false }
        if (stored.vendor, stored.model, stored.serial) != (live.vendor, live.model, live.serial) { return true }
        if let was = stored.uuid, let now = live.uuid { return was != now }
        return false
    }
}
