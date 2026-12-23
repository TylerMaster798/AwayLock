enum Observation { case present, absent, unknown }

struct Presence {
    var interval = 1.0
    private(set) var start: Double?
    private var last: Double?
    private(set) var latched = false
    var delay: Double { start == nil ? interval : 0.25 }
    mutating func reset() { start = nil; last = nil }
    mutating func observe(_ value: Observation, at now: Double) -> Bool {
        switch value {
        case .unknown: reset()
        case .present: reset(); latched = false
        case .absent:
            guard !latched else { return false }
            if let t = last, now <= t || now - t > 0.65 { reset() }
            last = now
            guard let first = start else { start = now; return false }
            if now - first > 5 {
                reset()
                latched = true
                return true
            }
        }
        return false
    }
}
