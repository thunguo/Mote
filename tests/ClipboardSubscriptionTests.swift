@main
struct ClipboardSubscriptionTests {
    static func main() {
        var state = ClipboardSubscription()
        state.set(true, session: 0)
        precondition(state.permit == nil)
        state.set(true, session: 1)
        let grant = state.permit!
        precondition(!state.shouldRead(10, under: grant))
        state.set(true, session: 1)
        precondition(state.shouldRead(11, under: grant))
        precondition(!state.shouldRead(11, under: grant))
        state.injected(12)
        precondition(!state.shouldRead(12, under: grant))
        state.set(false, session: 1)
        precondition(state.permit == nil && !state.shouldRead(13, under: grant))
        state.set(true, session: 1)
        let next = state.permit!
        precondition(next != grant && !state.shouldRead(14, under: next))
        precondition(!state.shouldRead(15, under: grant))
        precondition(state.shouldRead(15, under: next))
        state.set(true, session: 2)
        precondition(!state.shouldRead(16, under: next))
        let other = state.permit!
        precondition(!state.shouldRead(16, under: other))
        print("Clipboard subscription lifecycle tests passed")
    }
}
