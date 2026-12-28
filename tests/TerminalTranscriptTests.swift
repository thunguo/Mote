// swiftc apps/ios/MoteIOS/Session/TerminalTranscript.swift tests/TerminalTranscriptTests.swift -o /tmp/mote-transcript && /tmp/mote-transcript
import Foundation

@main
struct TerminalTranscriptTests {
    static func main() {
        let esc = "\u{1b}"
        func check(_ input: String, _ expected: String) {
            // Test every two-packet split plus the most fragmented delivery.
            let bytes = Data(input.utf8)
            for i in 0...bytes.count {
                var terminal = TerminalTranscript()
                _ = terminal.append(bytes.prefix(i))
                let result = terminal.append(bytes.dropFirst(i))
                precondition(result == expected, "split \(i), got \(result.debugDescription), expected \(expected.debugDescription)")
            }
            var terminal = TerminalTranscript()
            for byte in bytes { _ = terminal.append(Data([byte])) }
            precondition(terminal.append(Data()) == expected)
        }

        check("中文 👩🏽‍💻 cafe\u{301}\r\nOK", "中文 👩🏽‍💻 cafe\u{301}\nOK")
        check("~ ❯ 19:40:14\r\(esc)[2K~ ❯ 19:40:14", "~ ❯ 19:40:14")
        check("~ ❯ 19:40:14\r~ ❯ \(esc)[K", "~ ❯ ")
        check("line\r\nline\r\n", "line\nline\n")
        check("progress: 8%\rprogress: 90%\rdone\(esc)[0K", "done")
        check("abcd\rZ", "Zbcd")
        check("abcd\u{08}\u{08}XY", "abXY")
        check("ab\(esc)[1Gx\(esc)[K", "x")
        check("A中文Z\(esc)[4G字", "A中字Z")
        check("abc\(esc)[2D\(esc)[P", "ac")
        check("abc\r\(esc)[1C\(esc)[1K", "  c")
        check("one\r\ntwo\(esc)[A\rONE\(esc)[2;1HTWO", "ONE\nTWO")
        check("abc\(esc)[s\(esc)[2;3Hx\(esc)[u!", "abc!\n  x")
        check("abc\(esc)[2J\(esc)[Hclean", "clean")
        check("\(esc)]0;hidden title\u{07}\(esc)[32mgreen\(esc)[0m", "green")
        check("\(esc)]8;;hidden\(esc)\\link\(esc)]8;;\(esc)\\", "link")
        check("a\(esc)[?2004hb\(esc)[?2004l", "ab")
        check("a\tb", "a       b")

        var terminal = TerminalTranscript()
        precondition(terminal.append(Data([0xe4, 0xb8])).isEmpty)
        precondition(terminal.append(Data(), exited: true) == "�")
        terminal.clear()
        _ = terminal.append(Data("\(esc)]title".utf8))
        terminal.clear()
        precondition(terminal.append(Data([65, 0xff, 66])) == "A�B")
        terminal.clear()
        let large = String(repeating: "1234567890\r\n", count: 7_000) + "end"
        let result = terminal.append(Data(large.utf8))
        precondition(result.count <= 48_000 && result.hasSuffix("1234567890\nend"))
        terminal.resize(cols: 4, rows: 1)
        terminal.clear()
        precondition(terminal.append(Data("abcd\rxy".utf8)) == "xycd")
        precondition(terminal.append(Data("\r\nline".utf8)) == "xycd\nline")
        precondition(terminal.append(Data("\(esc)[3J".utf8)) == "line")
        print("Terminal transcript tests passed")
    }
}
