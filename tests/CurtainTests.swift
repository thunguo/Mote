import CoreGraphics

// No NSApplication, window, permission request, event handler or display needed.
@main
struct CurtainTests {
    static func main() {
        typealias Shield = CurtainCoverage.Shield
        let primary = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let external = CGRect(x: -1920, y: -98, width: 1920, height: 1080)
        let single: [CGDirectDisplayID: CGRect] = [1: primary]
        let both: [CGDirectDisplayID: CGRect] = [1: primary, 2: external]
        var shields: [CGDirectDisplayID: Shield] = [1: Shield(id: 76, frame: primary, visible: true)]
        precondition(CurtainCoverage.verified([:], shields: [:]) == nil)
        precondition(CurtainCoverage.verified(single, shields: shields) == [76])
        precondition(CurtainCoverage.verified(both, shields: shields) == nil)
        shields[2] = Shield(id: 84, frame: external, visible: true)
        precondition(CurtainCoverage.verified(both, shields: shields) == [76, 84])
        precondition(CurtainCoverage.verified(single, shields: shields) == nil)
        for invalid in [Shield(id: 76, frame: external, visible: true),
                        Shield(id: 84, frame: external, visible: false),
                        Shield(id: 84, frame: external.offsetBy(dx: 0, dy: 1), visible: true),
                        Shield(id: 0, frame: external, visible: true)] {
            shields[2] = invalid
            precondition(CurtainCoverage.verified(both, shields: shields) == nil)
        }
        shields.removeValue(forKey: 2)
        precondition(CurtainCoverage.verified(single, shields: shields) == [76])
        let moved = primary.offsetBy(dx: 30, dy: 0)
        precondition(CurtainCoverage.verified([1: moved], shields: shields) == nil)
        shields[1] = Shield(id: 76, frame: moved, visible: true)
        precondition(CurtainCoverage.verified([1: moved], shields: shields) == [76])
        print("Curtain coverage, display changes and stale shields passed")
    }
}
