enum Observation { case present, absent, unknown }

struct Presence {
    var interval = 1.0
    private(set) var start: Double?
    private var last: Double?
    private(set) var latched = false
    var delay: Double { start == nil ? interval : 0.25 }
    mutating func reset() { start = nil; last = nil }
    mutating func rearm() { reset(); latched = false }
    mutating func observe(_ value: Observation, at now: Double) -> Bool {
        switch value {
        case .unknown: reset()
        case .present: rearm()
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

// Keep a separate deadline for unlock (Touch ID may not generate an input event).
struct CameraRest {
    static let seconds = 30.0
    var enabled = true
    private var earliest = 0.0

    mutating func returned(at time: Double) {
        earliest = time + Self.seconds
    }

    func remaining(at time: Double, idle: Double) -> Double {
        guard enabled else { return 0 }
        let afterInput = idle.isFinite && idle >= 0 ? Self.seconds - idle : 0
        return max(0, earliest - time, afterInput)
    }
}
