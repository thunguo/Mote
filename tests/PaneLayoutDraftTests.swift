// swiftc apps/ios/MoteIOS/Views/PaneLayoutDraft.swift tests/PaneLayoutDraftTests.swift -o /tmp/mote-layout-draft && /tmp/mote-layout-draft
import Foundation

@main
struct PaneLayoutDraftTests {
    static func main() {
        func validate(_ draft: PaneLayoutDraft) {
            precondition((1...6).contains(draft.columns.count))
            precondition(draft.columns.last?.end == 1)
            precondition(draft.columns.indices.contains(draft.preferred))
            precondition(draft.columns.indices.contains(draft.selected))
            for i in draft.columns.indices {
                let split = draft.columns[i].split
                precondition(split == 0 || (0.1...0.9).contains(split))
                precondition(draft.width(i) >= 0.09999)
            }
        }

        var narrow = PaneLayoutDraft(columns: [.init(end: 0.1), .init(end: 0.2), .init(end: 1)],
                                     preferred: 2, selected: 1)
        narrow.select(0)
        narrow.toggleRows()
        narrow.moveRow(0, to: 0.51)
        narrow.moveEdge(0, to: 0.11)
        precondition(narrow.preferred == 2 && narrow.selected == 0)
        narrow.makeDefault(1)
        precondition(narrow.preferred == 1 && narrow.selected == 0 && narrow.columns[0].split == 0.51)
        narrow.makeDefault(-1)
        narrow.select(9)
        precondition(narrow.preferred == 1 && narrow.selected == 0)
        narrow.merge(left: false)
        precondition(narrow.preferred == 0 && narrow.selected == 0)
        validate(narrow)
        let upper = PaneLayoutDraft.rowFraction(bottomY: 0.55, contentTop: 0.1)
        precondition(abs(upper - 0.5) < 0.00001)
        precondition(PaneLayoutDraft.rowFraction(bottomY: 0.1, contentTop: 1) == 0)
        var draft = PaneLayoutDraft(columns: [], preferred: 99, selected: nil)
        validate(draft)
        draft.splitColumn()
        draft.select(1)
        draft.makeDefault()
        draft.toggleRows()
        draft.moveRow(1, to: 2)
        draft.select(0)
        draft.splitColumn()
        precondition(draft.columns.map(\.end) == [0.25, 0.5, 1])
        precondition(draft.preferred == 2 && draft.columns[2].split == 0.9)
        draft.moveEdge(0, to: 0.99)
        precondition(draft.columns[0].end == 0.4)
        draft.select(2)
        draft.merge(left: true)
        precondition(draft.selected == 1 && draft.preferred == 1 && draft.columns[1].split == 0.9)
        draft.select(0)
        draft.merge(left: false)
        precondition(draft.preferred == 0 && draft.columns[0].split == 0)
        validate(draft)

        let badEdges: [Float] = [-3, .nan, 4, 0.01, 0.02, .infinity, 1]
        draft = PaneLayoutDraft(columns: badEdges.map { .init(end: $0, split: $0) }, preferred: 7, selected: 8)
        validate(draft)
        precondition(!draft.canSplit)
        for i in 0..<6 {
            draft.select(i)
            draft.moveEdge(i, to: i.isMultiple(of: 2) ? 1 : 0)
            draft.moveRow(i, to: -1)
            validate(draft)
        }
        print("Pane layout draft tests passed")
    }
}
