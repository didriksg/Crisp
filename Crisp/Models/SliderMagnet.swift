/// Magnetic stops for a slider over whole-number indices: the value holds on a stop
/// while it is within `pull` of it, and follows the pointer freely in between.
enum SliderMagnet {
    static func value(_ raw: Double, pull: Double) -> Double {
        let stop = raw.rounded()
        return abs(raw - stop) < pull ? stop : raw
    }
}
