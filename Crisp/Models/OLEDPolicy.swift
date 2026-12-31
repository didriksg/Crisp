import CoreGraphics

enum OLEDPolicy {
    struct Pointer {
        private var previous: CGPoint?

        // nil means the pointer is on another display.
        mutating func isActive(at location: CGPoint?, visual: Bool) -> Bool {
            defer { previous = location }
            return visual ? location != previous : location != nil
        }
    }

    enum Stage { case visible, dimmed, black }

    static func stage(idle: Double, minutes: Int) -> Stage {
        let timeout = Double(minutes) * 60
        if idle >= timeout { return .black }
        return idle >= timeout - 30 ? .dimmed : .visible
    }

    // Ignore isolated changes such as a blinking caret.
    static func changed(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return true }
        var count = 0
        var total = 0
        for i in a.indices {
            let diff = abs(Int(a[i]) - Int(b[i]))
            if diff > 15 { count += 1 }
            total += diff
        }
        return count > a.count / 200 || total > a.count * 2
    }
}
