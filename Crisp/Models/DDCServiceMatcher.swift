import Foundation
import CoreGraphics

/// Decision core that pairs DDC I2C channels (`IOAVService`) to `CGDirectDisplayID`s on Apple
/// Silicon (PR #13). No IOKit state, no probes, so it runs headlessly in XCTestCase.
///
/// `services` are in IORegistry traversal order; `displays` are externals in
/// `CGGetOnlineDisplayList` order. Both are order-sensitive: don't sort either.
enum DDCServiceMatcher {
    struct Identity: Equatable {
        let vendor: UInt32
        let product: UInt32
        let serial: UInt32
        let location: String?

        init(vendor: UInt32, product: UInt32, serial: UInt32, location: String? = nil) {
            self.vendor = vendor
            self.product = product
            self.serial = serial
            self.location = location
        }
    }

    struct Result: Equatable {
        let byDisplayID: [CGDirectDisplayID: Int]
        /// True iff the traversal-order fallback had to guess among >1 indistinguishable leftovers.
        let ambiguous: Bool
    }

    /// I2C address for a channel, from its registry parent's `EPICProviderClass`. The converter behind some
    /// Macs' HDMI ports acks 0x37 but passes nothing on (docs/ddc-notes.md, HDMI converter address).
    static func chipAddress(providerClass: String?) -> UInt32 {
        providerClass == "AppleDCPMCDP29XX" ? 0xB7 : 0x37
    }

    /// Matches DDC channels to external displays. `nil` in `services`: the channel's framebuffer
    /// exposed no identity.
    static func match(
        services: [Identity?],
        displays: [(id: CGDirectDisplayID, identity: Identity)]
    ) -> Result {
        var serviceByDisplayID: [CGDirectDisplayID: Int] = [:]
        var usedDisplays = Set<CGDirectDisplayID>()
        var unmatched: [Int] = []

        for i in services.indices {
            guard let idty = services[i] else { unmatched.append(i); continue }
            let byLocation = displays.first {
                guard let location = idty.location, !location.isEmpty else { return false }
                return !usedDisplays.contains($0.id) && $0.identity.location == location
            }
            let exact = byLocation ?? displays.first {
                !usedDisplays.contains($0.id)
                    && idty.serial != 0
                    && $0.identity.serial != 0
                    && $0.identity.vendor == idty.vendor
                    && $0.identity.product == idty.product
                    && $0.identity.serial == idty.serial
            }
            let byModel = exact ?? displays.first {
                !usedDisplays.contains($0.id)
                    && $0.identity.vendor == idty.vendor
                    && $0.identity.product == idty.product
            }
            if let matched = byModel {
                serviceByDisplayID[matched.id] = i
                usedDisplays.insert(matched.id)
            } else {
                unmatched.append(i)
            }
        }

        let leftovers = displays.map(\.id).filter { !usedDisplays.contains($0) }.sorted()
        for (n, i) in unmatched.enumerated() where n < leftovers.count {
            serviceByDisplayID[leftovers[n]] = i
        }

        // Warn only when the fallback had to guess among >1 indistinguishable displays.
        let ambiguous = !unmatched.isEmpty && leftovers.count > 1

        return Result(byDisplayID: serviceByDisplayID, ambiguous: ambiguous)
    }
}
