import Foundation

/// Plain text scrollback for shell output. Keep PTY framing, cursor and UTF-8
/// state independent of network packet boundaries. This is not a TUI renderer.
struct TerminalTranscript {
    private enum State { case text, escape, charset, csi, payload, payloadEscape }
    private var state: State = .text
    private var parameters = ""
    private var pendingUTF8 = [UInt8]()
    private var history = ""
    // An empty cell is the trailing half of a wide character.
    private var lines: [[String]] = [[]]
    private var row = 0
    private var col = 0
    private var saved = (0, 0)
    private var columns: Int
    private var rows: Int

    init(cols: UInt32 = 58, rows: UInt32 = 30) {
        columns = min(256, max(2, Int(cols)))
        self.rows = min(100, max(1, Int(rows)))
    }

    mutating func clear() {
        self = Self(cols: UInt32(columns), rows: UInt32(rows))
    }

    mutating func resize(cols: UInt32, rows: UInt32) {
        columns = min(256, max(2, Int(cols)))
        self.rows = min(100, max(1, Int(rows)))
        while lines.count > self.rows { scrollUp() }
        for i in lines.indices where lines[i].count > columns {
            lines[i].removeLast(lines[i].count - columns)
        }
        move(row, col)
    }

    mutating func append(_ data: Data, exited: Bool = false) -> String {
        pendingUTF8.append(contentsOf: data)
        var end = pendingUTF8.count
        // Hold only a possibly incomplete final scalar. Malformed bytes elsewhere
        // become replacement characters without dropping the rest of the packet.
        if !exited {
            for i in pendingUTF8.indices.suffix(3).reversed() {
                let byte = pendingUTF8[i]
                if byte & 0xc0 == 0x80 { continue }
                let width = byte >= 0xf0 ? 4 : byte >= 0xe0 ? 3 : byte >= 0xc2 ? 2 : 1
                if end - i < width && byte <= 0xf4 { end = i }
                break
            }
        }
        let decoded = String(decoding: pendingUTF8[..<end], as: UTF8.self)
        pendingUTF8 = Array(pendingUTF8[end...])
        for scalar in decoded.unicodeScalars { consume(scalar) }
        let output = history + lines.map { $0.joined() }.joined(separator: "\n")
        return output.utf8.count > 48_000 ? String(output.suffix(48_000)) : output
    }

    private mutating func consume(_ c: Unicode.Scalar) {
        if state == .payload || state == .payloadEscape {
            // OSC (including titles and hyperlinks), DCS, SOS, PM and APC. Never
            // buffer or display the payload, even if ST itself spans packets.
            if c == "\u{07}" || (state == .payloadEscape && c == "\\") { state = .text }
            else { state = c == "\u{1b}" ? .payloadEscape : .payload }
            return
        }
        if c == "\u{1b}" { state = .escape; return }
        switch state {
        case .text:
            switch c.value {
            case 8: col = max(0, col - 1)
            case 9: col = min(columns - 1, (col / 8 + 1) * 8)
            case 10, 11, 12: newline()
            case 13: col = 0
            case 0...31, 127...159: break
            default: write(c)
            }
        case .escape:
            state = .text
            switch c {
            case "[": state = .csi; parameters = ""
            case "]", "P", "X", "^", "_": state = .payload
            case "(", ")", "*", "+", "#", "%": state = .charset
            case "7": saved = (row, col)
            case "8": move(saved.0, saved.1)
            case "D": let x = col; newline(); col = x
            case "E": newline()
            case "c": clearScreen()
            default: break
            }
        case .csi:
            if (0x40...0x7e).contains(c.value) {
                state = .text
                apply(c)
            } else if parameters.utf8.count < 64 {
                parameters.unicodeScalars.append(c)
            }
        case .charset, .payload, .payloadEscape: state = .text
        }
    }

    private mutating func apply(_ command: Unicode.Scalar) {
        guard parameters.utf8.allSatisfy({ (48...57).contains($0) || $0 == 59 }) else { return }
        let args = parameters.split(separator: ";", omittingEmptySubsequences: false)
            .map { min(Int($0) ?? 0, 10_000) }
        let mode = args.first ?? 0
        let n = max(1, mode)
        switch command {
        case "A": move(row - n, col)
        case "B": move(row + n, col)
        case "C", "a": move(row, col + n)
        case "D": move(row, col - n)
        case "E": move(row + n, 0)
        case "F": move(row - n, 0)
        case "G", "`": move(row, n - 1)
        case "d": move(n - 1, col)
        case "H", "f": move(n - 1, (args.dropFirst().first ?? 1) - 1)
        case "s": saved = (row, col)
        case "u": move(saved.0, saved.1)
        case "K": eraseLine(mode)
        case "J":
            switch mode {
            case 0: eraseLine(0); lines.removeSubrange((row + 1)...)
            case 1:
                for i in 0..<row { lines[i] = [] }
                eraseLine(1)
            case 2: clearScreen()
            case 3: history = ""
            default: break
            }
        case "P", "X":
            let end = min(col + n, lines[row].count)
            guard end > col else { return }
            erase(col..<end)
            if command == "P" { lines[row].removeSubrange(col..<end) }
        default: break // Attributes and mode changes have no plain text output.
        }
    }

    private mutating func clearScreen() {
        history = ""
        lines = [[]]
        row = 0
        col = 0
        saved = (0, 0)
    }

    private mutating func move(_ y: Int, _ x: Int) {
        row = min(rows - 1, max(0, y))
        col = min(columns - 1, max(0, x))
        while lines.count <= row { lines.append([]) }
    }

    private mutating func newline() {
        if row + 1 == rows { scrollUp(); lines.append([]); row = rows - 1 }
        else { move(row + 1, 0) }
        col = 0
    }

    private mutating func scrollUp() {
        history += lines.removeFirst().joined() + "\n"
        if history.utf8.count > 48_000 {
            // Keep complete lines where possible and amortize trimming.
            let tail = history.utf8.suffix(36_000)
            history = String(decoding: tail.drop(while: { $0 != 10 }).dropFirst(), as: UTF8.self)
        }
        row = max(0, row - 1)
    }

    private mutating func eraseLine(_ mode: Int) {
        switch mode {
        case 0:
            if col < lines[row].count {
                if lines[row][col].isEmpty && col > 0 { lines[row][col - 1] = " " }
                lines[row].removeSubrange(col...)
            }
        case 1: erase(0..<min(col + 1, lines[row].count))
        case 2: lines[row] = []
        default: break
        }
    }

    private mutating func erase(_ range: Range<Int>) {
        var start = range.lowerBound
        var end = range.upperBound
        if start > 0 && lines[row][start].isEmpty { start -= 1 }
        if end < lines[row].count && lines[row][end].isEmpty { end += 1 }
        for i in start..<end { lines[row][i] = " " }
    }

    private mutating func write(_ c: Unicode.Scalar) {
        if c.value > 127 && col > 0 && col <= lines[row].count {
            let last = lines[row][col - 1].isEmpty ? max(0, col - 2) : col - 1
            let previous = lines[row][last]
            if previous.utf8.count < 64 && (previous + String(c)).count == 1 {
                lines[row][last].unicodeScalars.append(c)
                return
            }
        }
        let width: Int
        switch c.value {
        case 0x1100...0x115f, 0x2e80...0xa4cf, 0xac00...0xd7a3, 0xf900...0xfaff,
             0xfe10...0xfe6f, 0xff01...0xff60, 0xffe0...0xffe6, 0x1f300...0x1faff,
             0x20000...0x3fffd: width = 2
        default: width = 1
        }
        if col + width > columns { newline() }
        while lines[row].count < col { lines[row].append(" ") }
        if col < lines[row].count { erase(col..<min(col + width, lines[row].count)) }
        while lines[row].count < col + width { lines[row].append("") }
        lines[row][col] = String(c)
        if width == 2 { lines[row][col + 1] = "" }
        col += width
    }
}
