import Foundation

@main
struct ActionMenuTests {
    static func main() {
        typealias Item = ActionMenu.Item
        let id = ActionMenu.ID(window: 101, stream: 715, revision: 123, kind: .application)
        let stale = ActionMenu.ID(window: 101, stream: 715, revision: 122, kind: .application)
        let pending = ActionMenu(id: id, title: "Menus", phase: .loading)
        precondition(pending.acceptsResponse(window: 101, stream: 715, request: 123, source: 0))
        precondition(!pending.acceptsResponse(window: 101, stream: 715, request: 122, source: 0))
        precondition(!pending.acceptsResponse(window: 101, stream: 0, request: 0, source: 0))
        precondition(!pending.acceptsResponse(window: 102, stream: 715, request: 123, source: 0))
        precondition(!pending.acceptsResponse(window: 101, stream: 716, request: 123, source: 0))
        precondition(!pending.acceptsResponse(window: 101, stream: 715, request: 123, source: 1))
        let timeout = ActionMenu(id: id, title: "Menus", phase: .timedOut)
        precondition(!timeout.acceptsResponse(window: 101, stream: 715, request: 123, source: 0))

        let groups = Item.sections([
            Item(id: 1, title: "A", startsSection: true),
            Item(id: 2, title: "B"),
            Item(id: 3, title: "C", startsSection: true)
        ])
        precondition(groups.map(\.count) == [2, 1])
        precondition(Item.sections([]).isEmpty)
        let menu = ActionMenu(id: id, title: "Menus", items: [
            Item(id: 1, title: "文件", children: [
                Item(id: 2, title: "打开最近使用", children: [
                    Item(id: 3, title: "Café ☕", shortcut: "⌘⇧L", checked: true),
                    Item(id: 4, title: "旧文档", enabled: false)
                ]),
                Item(id: 5, title: "导出", children: [
                    Item(id: 6, title: "图片", children: [
                        Item(id: 7, title: "JPEG"),
                        Item(id: 8, title: "PDF")
                    ])
                ])
            ]),
            Item(id: 9, title: "Share", enabled: false, children: [Item(id: 10, title: "PDF")])
        ])
        precondition(menu.commands.count == 5)
        precondition(menu.search("  ").isEmpty)
        precondition(menu.search("不存在").isEmpty)
        precondition(menu.search("文件 › 打开 ＣＡＦＥ").first?.id == 3)
        precondition(menu.search("⌘⇧L").first?.item.checked == true)
        precondition(menu.search("导出→图片>pdf").map(\.id) == [8])
        precondition(menu.search("pdf").map(\.item.enabled) == [true, false])
        precondition(menu.search("jpeg").first?.path == "文件 › 导出 › 图片")
        precondition(menu.branches[5]?.children.first?.children.count == 2)
        for node: UInt64 in [0, 1, 2, 4, 5, 6, 9, 10, 566] {
            precondition(!menu.allows(node, in: id, window: 101, stream: 715))
        }
        precondition(menu.allows(3, in: id, window: 101, stream: 715))
        precondition(!menu.allows(3, in: stale, window: 101, stream: 715))
        precondition(!menu.allows(3, in: id, window: 102, stream: 715))
        precondition(!menu.allows(3, in: id, window: 101, stream: 717))
        precondition(!menu.acceptsResponse(window: 101, stream: 715, request: 123, source: 0))

        let popup = ActionMenu.ID(window: 101, stream: 715, revision: 123, kind: .context)
        precondition(!id.canCollapse && popup.canCollapse)
        let sheet = ActionMenu.ID(window: 101, stream: 715, revision: 124, kind: .dialog)
        let dialog = ActionMenu(id: sheet, title: "Save", items: menu.items)
        precondition(sheet.canCollapse)
        precondition(!dialog.allows(0, in: sheet, window: 101, stream: 715))
        precondition(dialog.allows(3, in: sheet, window: 101, stream: 715))
        precondition(!ActionMenu.ID(window: 101, stream: 0, revision: 124, kind: .dialog).canCollapse)
        let context = ActionMenu(id: popup, title: "Context Menu", items: menu.items)
        precondition(context.allows(8, in: popup, window: 101, stream: 715))
        precondition(!context.allows(8, in: id, window: 101, stream: 715))
        precondition(context.allows(0, in: popup, window: 101, stream: 715))
        precondition(!context.allows(0, in: popup, window: 101, stream: 716))
        precondition(popup.matchesPopup(window: 101, stream: 715, popup: 123))
        precondition(!popup.matchesPopup(window: 101, stream: 715, popup: 124))
        precondition(!id.matchesPopup(window: 101, stream: 715, popup: 123))
        let legacy = ActionMenu(id: .init(window: 101, stream: 0, revision: 128, kind: .application),
                                title: "Menus", phase: .loading)
        precondition(legacy.acceptsResponse(window: 101, stream: 0, request: 0, source: 0))
        precondition(!legacy.acceptsResponse(window: 102, stream: 0, request: 0, source: 0))
        print("Menu paths, search, disabled ancestors, stale responses and scoped popup dismissal passed")
    }
}
