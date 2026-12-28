// swiftc apps/ios/MoteIOS/Views/DirectTextEdit.swift apps/mac-host/Sources/SemanticEngine/InputInjector.swift tests/DirectInputTests.swift -o /tmp/mote-input && /tmp/mote-input
import Foundation

@main
struct DirectInputTests {
    private static func compositionLifecycle() {
        let marker = DirectTextEdit.sentinel
        var input = DirectTextEdit()
        input.beginMark()
        // The first editingChanged may arrive inside setMarkedText, while
        // markedTextRange still reads nil. No remote commit at this point.
        precondition(input.busy)
        precondition(input.change(raw: marker + "n", marked: nil, secure: false) == .settle)
        let pending = input.beginSettlement()
        precondition(pending != nil && input.beginSettlement() == nil)
        precondition(input.change(raw: marker + "ni", marked: "ni", secure: true, settled: true) == .preview(""))
        precondition(input.busy && !input.settling)
        precondition(input.change(raw: marker + "你", marked: nil, secure: false) == .settle)
        precondition(input.beginSettlement() == pending)
        input.reset() // Cancel during unmark or unbind a hidden editor.
        precondition(!input.busy && input.generation != pending)
        precondition(input.change(raw: marker, marked: nil, secure: false) == .reset)

        // Unmark without an earlier preview still blocks remote shortcuts
        // and backspace until the IME's final edit has been consumed once.
        let next = input.beginSettlement()
        precondition(next != nil && next != pending && input.busy)
        precondition(input.change(raw: marker + "好", marked: nil, secure: false) == .settle)
        precondition(input.change(raw: marker + "好", marked: nil, secure: false, settled: true) == .commit("好"))
        precondition(!input.busy && input.generation != next)
        precondition(input.change(raw: marker, marked: nil, secure: false) == .reset)
    }

    private static func interruptedDelivery() async {
        let body = String(repeating: "a", count: 20)
        precondition(!InputInjector.needsMultipleEvents(body))
        precondition(InputInjector.needsMultipleEvents(body + "你"))
        precondition(InputInjector.needsMultipleEvents(String(body.dropLast()) + "🧪"))

        func deliver(block: Int? = nil, fail: Int? = nil, expectedChecks: Int, expectedWrites: Int,
                     result: InputInjector.TextDelivery) async {
            var checks = 0, writes = 0
            let delivered = await InputInjector.dispatchText(body + body + "末", authorized: {
                checks += 1
                return checks != block
            }, emit: { _ in
                writes += 1
                return writes != fail
            })
            precondition(checks == expectedChecks && writes == expectedWrites && delivered == result)
        }
        await deliver(block: 1, expectedChecks: 1, expectedWrites: 0, result: .rejected)
        await deliver(block: 2, expectedChecks: 2, expectedWrites: 1, result: .partial)
        await deliver(fail: 1, expectedChecks: 1, expectedWrites: 1, result: .failed)
        await deliver(fail: 2, expectedChecks: 2, expectedWrites: 2, result: .partial)
        await deliver(expectedChecks: 3, expectedWrites: 3, result: .sent)
        var posted = 0
        let unconfirmed = await InputInjector.dispatchText(body + body, authorized: { true }, acknowledged: {
            precondition($0 == 20)
            return false
        }) { _ in posted += 1; return true }
        precondition(unconfirmed == .partial && posted == 1)

        // AppKit can consume just the leading control of a Unicode event.
        // Simulate that behaviour, including a newline at the old tenth start.
        let repeated = String(repeating: "你好，Mote📱 试验 1234\n", count: 20)
        for text in [repeated, body + "\n下一行", "\n下一行", "\t缩进", "\r\n新行", "\n\n双换行"] {
            precondition(InputInjector.needsMultipleEvents(text))
            var applied = "", sizes: [Int] = []
            let result = await InputInjector.dispatchText(text, authorized: { true }, acknowledged: {
                sizes.append($0)
                return true
            }) { units in
                let value = String(decoding: units, as: UTF16.self)
                if let first = value.first, first.isNewline || first == "\t" {
                    precondition(value.count == 1 && text != repeated)
                    applied.append(first)
                } else {
                    applied.append(value)
                }
                return true
            }
            precondition(result == .sent && applied.utf16.elementsEqual(text.utf16))
            precondition(sizes.reduce(0, +) == text.utf16.count && sizes.allSatisfy { (1...20).contains($0) })
        }
    }

    static func main() async {
        await interruptedDelivery()
        compositionLifecycle()
        let marker = DirectTextEdit.sentinel
        var input = DirectTextEdit()
        precondition(input.change(raw: marker + "ni", marked: "ni", secure: false) == .preview("ni"))
        precondition(input.change(raw: marker + "n", marked: "n", secure: false) == .preview("n"))
        precondition(input.change(raw: "", marked: nil, secure: false) == .settle)
        precondition(input.change(raw: "", marked: nil, secure: false, settled: true) == .reset)
        precondition(input.change(raw: marker + "nihao", marked: "nihao", secure: false) == .preview("nihao"))
        precondition(input.change(raw: marker + "你好", marked: nil, secure: false) == .settle)
        precondition(input.change(raw: marker + "你好", marked: nil, secure: false, settled: true) == .commit("你好"))
        precondition(input.change(raw: marker, marked: nil, secure: false) == .reset)
        precondition(input.change(raw: marker + "secret", marked: "secret", secure: true) == .preview(""))
        input = DirectTextEdit() // focus changed
        precondition(input.change(raw: marker, marked: nil, secure: false, settled: true) == .reset)
        let mixed = "a" + marker + "🧑🏽‍💻中文"
        precondition(input.change(raw: marker + mixed, marked: nil, secure: false) == .commit(mixed))

        let longCluster = "a" + String(repeating: "\u{0301}", count: 47)
        for text in [String(repeating: "x", count: 19) + "👨‍👩‍👦", longCluster, String(repeating: mixed + "\r\n", count: 2000)] {
            var chunks: [String] = []
            let result = await InputInjector.dispatchText(text, authorized: { true }) { units in
                precondition((1...20).contains(units.count))
                let decoded = String(decoding: units, as: UTF16.self)
                precondition(units == Array(decoded.utf16))
                chunks.append(decoded)
                return true
            }
            precondition(result == .sent)
            precondition(chunks.joined().utf16.elementsEqual(text.utf16))
            if text.hasSuffix("👨‍👩‍👦") { precondition(chunks.last == "👨‍👩‍👦") }
        }
        print("Direct input and Unicode chunk tests passed")
    }
}
