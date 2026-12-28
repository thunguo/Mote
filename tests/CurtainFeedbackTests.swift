@main
struct CurtainFeedbackTests {
    static func main() {
        var status = CurtainFeedback()
        precondition(status.request() == true && !status.enabled)
        precondition(status.request() == nil)
        precondition(status.report(enabled: false, warning: "") == nil)
        precondition(status.pending == true)
        precondition(status.report(enabled: true, warning: "curtain_on") == nil)
        precondition(status.enabled && status.pending == nil)
        precondition(status.request() == false && status.enabled)
        status.timeout()
        precondition(status.pending == nil && status.enabled)
        precondition(status.report(enabled: false, warning: "") == nil && !status.enabled)
        precondition(status.request() == true)
        precondition(status.report(enabled: false, warning: "curtain_failed") == .failed)
        precondition(status.request() == true)
        precondition(status.report(enabled: true, warning: "") == nil && status.enabled)
        precondition(status.report(enabled: false, warning: "curtain_emergency") == .emergency)
        precondition(!status.enabled && status.pending == nil)
        print("Curtain confirmation, timeouts and emergency release passed")
    }
}
