import Foundation

/// A menu lives only as long as the corresponding Mac window, crop and AX snapshot.
struct ActionMenu: Identifiable {
    enum Kind { case application, context, dialog }
    enum Phase { case loading, ready, timedOut }

    struct ID: Hashable {
        let window: UInt32
        let stream: UInt64
        let revision: UInt64
        let kind: Kind

        /// Swiping a sheet away is a phone-only action. Keep a remote
        /// popup available so the user can explicitly act on it later.
        var canCollapse: Bool { kind != .application && stream != 0 && revision != 0 }

        func matches(window: UInt32, stream: UInt64) -> Bool {
            self.window == window && self.stream == stream
        }

        func matchesPopup(window: UInt32, stream: UInt64, popup: UInt64) -> Bool {
            kind != .application && revision == popup && matches(window: window, stream: stream)
        }
    }

    struct Item: Identifiable {
        let id: UInt64
        let title: String
        var shortcut = ""
        var enabled = true
        var checked = false
        var destructive = false
        var isDefault = false
        var children: [Item] = []
        var startsSection = false

        static func sections(_ items: [Self]) -> [[Self]] {
            var groups: [[Self]] = []
            for item in items {
                if groups.isEmpty || item.startsSection { groups.append([]) }
                groups[groups.count - 1].append(item)
            }
            return groups
        }
    }

    struct Command: Identifiable {
        let item: Item
        let path: String
        var id: UInt64 { item.id }
        fileprivate let searchText: String
    }

    let id: ID
    let title: String
    let message: String
    let items: [Item]
    let phase: Phase
    private(set) var commands: [Command] = []
    private(set) var branches: [UInt64: Item] = [:]

    init(id: ID, title: String, message: String = "", items: [Item] = [], phase: Phase = .ready) {
        self.id = id
        self.title = title
        self.message = message
        self.phase = phase
        self.items = items
        index(items, parents: [], enabled: true)
    }

    private mutating func index(_ items: [Item], parents: [String], enabled: Bool) {
        for var item in items {
            item.enabled = item.enabled && enabled
            if item.children.isEmpty {
                let text = (parents + [item.title, item.shortcut]).joined(separator: " ")
                commands.append(.init(item: item, path: parents.joined(separator: " › "),
                                      searchText: Self.fold(text)))
            } else {
                branches[item.id] = item
                index(item.children, parents: parents + [item.title], enabled: item.enabled)
            }
        }
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }

    /// Search all path components and shortcut labels. A disabled parent also
    /// disables the matching command even when a search bypasses the parent row.
    func search(_ query: String) -> [Command] {
        let words = Self.fold(query).split { $0.isWhitespace || "›>→".contains($0) }
        guard !words.isEmpty else { return [] }
        return commands.filter { command in
            words.allSatisfy { command.searchText.contains($0) }
        }
    }

    func acceptsResponse(window: UInt32, stream: UInt64, request: UInt64, source: UInt8) -> Bool {
        guard phase == .loading, source == 0, id.kind == .application,
              id.matches(window: window, stream: stream) else { return false }
        // Hosts before stream IDs can only echo the window.
        return request == id.revision || (stream == 0 && request == 0)
    }

    func allows(_ node: UInt64, in snapshot: ID, window: UInt32, stream: UInt64) -> Bool {
        guard phase == .ready, snapshot == id, id.matches(window: window, stream: stream) else { return false }
        if node == 0 { return id.kind == .context && id.canCollapse }
        return branches[node] == nil && commands.contains { $0.id == node && $0.item.enabled }
    }
}

#if os(iOS)
extension ActionMenu.Item {
    static func read(_ nodes: [FfiMenuItemNode]) -> [Self] {
        var section = false
        return nodes.compactMap { node in
            if node.isSeparator {
                section = true
                return nil
            }
            guard var item = Self(node) else { return nil }
            item.startsSection = section
            section = false
            return item
        }
    }

    private init?(_ node: FfiMenuItemNode) {
        guard !node.isSeparator, node.nodeId != 0,
              !node.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let children = Self.read(node.children)
        self.init(id: node.nodeId, title: node.title, shortcut: node.shortcut,
                  enabled: node.enabled && (node.children.isEmpty || !children.isEmpty),
                  checked: node.checked, children: children)
    }

    init?(_ action: FfiPopupActionItem) {
        guard action.nodeId != 0, !action.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let children = Self.read(action.children)
        self.init(id: action.nodeId, title: action.title, shortcut: action.shortcut,
                  enabled: action.enabled && (action.children.isEmpty || !children.isEmpty),
                  checked: action.checked, destructive: action.isDestructive,
                  isDefault: action.isDefault, children: children)
    }
}
#endif
