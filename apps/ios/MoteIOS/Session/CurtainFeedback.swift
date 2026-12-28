/// The indicator follows the Mac, never the local request. A heartbeat from
/// before the tap may still be in flight when the request is sent.
struct CurtainFeedback: Equatable {
    enum Notice { case failed, emergency }
    private(set) var enabled = false
    private(set) var pending: Bool?

    mutating func request() -> Bool? {
        guard pending == nil else { return nil }
        pending = !enabled
        return pending
    }

    mutating func report(enabled: Bool, warning: String) -> Notice? {
        self.enabled = enabled
        if warning == "curtain_failed" {
            pending = nil
            return .failed
        }
        if warning == "curtain_emergency" {
            pending = nil
            return .emergency
        }
        if pending == enabled { pending = nil }
        return nil
    }

    mutating func timeout() { pending = nil }
}
