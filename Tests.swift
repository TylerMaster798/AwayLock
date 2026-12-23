@main struct Tests {
    static func main() {
        for interval in [0.5,1,2,5] as [Double] {
            var p = Presence(); p.interval = interval
            var locks = 0
            func sample(_ v: Observation, _ t: Double) {
                if p.observe(v, at:t) { locks += 1 }
            }
            precondition(p.delay == interval)
            for i in 0...20 { sample(.absent, Double(i)/4) }
            precondition(locks == 0 && p.delay == 0.25)
            sample(.present,5.1)
            precondition(p.start == nil && p.delay == interval)
            for i in 0...20 { sample(.absent,6+Double(i)/4) }
            sample(.unknown,11.1)
            precondition(p.start == nil)
            for i in 0...20 { sample(.absent,12+Double(i)/4) }
            sample(.absent,18)
            precondition(p.start == 18 && locks == 0)
            p.reset()
            for i in 0...20 { sample(.absent,20+Double(i)/4) }
            precondition(locks == 0)
            sample(.absent,25.001)
            precondition(locks == 1)
            p.reset()
            for i in 0...40 { sample(.absent,26+Double(i)/4) }
            precondition(locks == 1)
            sample(.present,37)
            for i in 0...21 { sample(.absent,38+Double(i)/4) }
            precondition(locks == 2)
            print(interval,"PASS")
        }
    }
}
