import Foundation

@main
enum ActionReceiptTests {
    static func main() {
        var ledger = ActionReceipts()
        var host = InteractionContext()
        host.changeStream(9)
        func reserve(_ kind: ActionReceipts.Kind, supported: Bool = true) -> UInt64? {
            ledger.reserve(window: 7, stream: 9, kind: kind, supported: supported, now: 100)
        }
        precondition(reserve(.menu, supported: false) == 0 && ledger.isEmpty)
        let edit = reserve(.input(3))!
        let menu = reserve(.menu)!
        precondition(host.claim(edit, stream: 9))
        precondition(!host.claim(edit, stream: 9))
        precondition(!host.claim(menu + 1, stream: 8))
        precondition(host.claim(menu, stream: 9))
        precondition(!host.claim(edit, stream: 9))
        precondition(ledger.finish(edit, window: 7, stream: 8) == nil)
        precondition(ledger.finish(menu, window: 8, stream: 9) == nil)
        precondition(ledger.finish(menu, window: 7, stream: 9) == .menu)
        precondition(ledger.finish(menu, window: 7, stream: 9) == nil)
        precondition(ledger.finish(edit, window: 7, stream: 9) == .input(3))
        let popup = reserve(.popup)!
        precondition(!ledger.expire(now: 4_000_099))
        precondition(ledger.expire(now: 4_000_100))
        precondition(ledger.finish(popup, window: 7, stream: 9) == nil)
        let long = ledger.reserve(window: 7, stream: 9, kind: .input(2), supported: true, now: 100, textUnits: 4_000)!
        precondition(!ledger.expire(now: 4_000_100))
        precondition(ledger.finish(long, window: 7, stream: 9) == .input(2))
        for _ in 0..<128 { precondition(reserve(.rail) != nil) }
        precondition(reserve(.input(34)) == nil)
        ledger.clear()
        precondition(ledger.isEmpty && reserve(.rail)! > popup)
        print("Action receipt scope, duplicate rejection, overflow and timeout tests passed")
    }
}
