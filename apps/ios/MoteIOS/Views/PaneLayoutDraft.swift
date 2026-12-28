import Foundation

/// All coordinates are relative to the complete content stream (pane 255).
struct PaneLayoutDraft {
    struct Column {
        var end: Float
        var split: Float = 0
    }

    private(set) var columns: [Column]
    private(set) var selected: Int
    private(set) var preferred: Int

    init(columns detected: [Column], preferred: Int, selected: Int?) {
        var columns = Array(detected.prefix(6))
        if columns.isEmpty { columns = [Column(end: 1)] }
        // AX may report tiny panels or leave margins. Preserve the order and always tile the frame.
        var start: Float = 0
        for i in columns.indices {
            let end = columns[i].end
            let upper = 1 - 0.1 * Float(columns.count - 1 - i)
            let lower = i == columns.count - 1 ? 1 : start + 0.1
            columns[i].end = min(upper, max(lower, end.isFinite ? end : lower))
            columns[i].split = Self.normalizedSplit(columns[i].split)
            start = columns[i].end
        }
        self.columns = columns
        self.preferred = columns.indices.contains(preferred) ? preferred : 0
        self.selected = selected.flatMap { columns.indices.contains($0) ? $0 : nil } ?? self.preferred
    }

    func start(_ i: Int) -> Float { i == 0 ? 0 : columns[i - 1].end }
    func width(_ i: Int) -> Float { columns[i].end - start(i) }

    mutating func select(_ i: Int) {
        if columns.indices.contains(i) { selected = i }
    }

    /// Picking or moving a divider never changes the next launch target.
    mutating func makeDefault(_ index: Int? = nil) {
        let next = index ?? selected
        if columns.indices.contains(next) { preferred = next }
    }

    var canSplit: Bool { columns.count < 6 && width(selected) >= 0.199999 }

    mutating func splitColumn() {
        guard canSplit else { return }
        let midpoint = start(selected) + width(selected) / 2
        columns.insert(Column(end: midpoint, split: columns[selected].split), at: selected)
        if preferred > selected { preferred += 1 }
    }

    /// The selected column keeps its horizontal split when absorbing a neighbor.
    mutating func merge(left: Bool) {
        let neighbor = selected + (left ? -1 : 1)
        guard columns.indices.contains(neighbor) else { return }
        if !left { columns[selected].end = columns[neighbor].end }
        columns.remove(at: neighbor)
        if preferred == neighbor { preferred = selected }
        if preferred > neighbor { preferred -= 1 }
        if left { selected -= 1 }
    }

    mutating func moveEdge(_ i: Int, to value: Float) {
        guard value.isFinite, i >= 0, i + 1 < columns.count else { return }
        columns[i].end = min(columns[i + 1].end - 0.1, max(start(i) + 0.1, value))
    }

    mutating func toggleRows() {
        columns[selected].split = columns[selected].split == 0 ? 0.5 : 0
    }

    mutating func moveRow(_ i: Int, to value: Float) {
        guard columns.indices.contains(i), columns[i].split > 0, value.isFinite else { return }
        columns[i].split = min(0.9, max(0.1, value))
    }

    static func rowFraction(bottomY: Float, contentTop: Float) -> Float {
        guard contentTop >= 0, contentTop < 1 else { return 0 }
        return normalizedSplit((bottomY - contentTop) / (1 - contentTop))
    }

    private static func normalizedSplit(_ value: Float) -> Float {
        value.isFinite && value > 0 && value < 1 ? min(0.9, max(0.1, value)) : 0
    }
}
