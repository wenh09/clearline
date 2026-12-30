import AppKit
import ClearlineKit

@MainActor
enum DirectDomainEditor {
    static func show() {
        NSApp.activate(ignoringOtherApps: true)
        do {
            let lists = try NetworkPreferences.domainLists()
            guard !lists.isEmpty else { throw NetworkFailure.preferences("没有可编辑的网络服务。") }
            let alert = NSAlert()
            alert.messageText = "直连域名"
            alert.informativeText = "中国大陆IP已自动直连。这里可添加其他直连域名，修改后重新连接生效。规则保存在系统代理例外中，断开后仍保留。受保护的AI服务优先走隧道。"
            let picker = NSPopUpButton()
            picker.addItems(withTitles: lists.map(\.name))
            picker.selectItem(at: lists.firstIndex { $0.name == "Wi-Fi" } ?? 0)
            let field = NSTextField()
            field.placeholderString = "粘贴网址，或输入 *.example.com"
            let rules = NSPopUpButton()
            func refresh() {
                rules.removeAllItems()
                rules.addItem(withTitle: "查看或选择已有域名")
                rules.addItems(withTitles: lists[picker.indexOfSelectedItem].entries.filter { DirectDomain.normalized($0) != nil })
                field.stringValue = ""
            }
            refresh()
            let onNetwork = Action { refresh() }
            let onRule = Action { field.stringValue = rules.indexOfSelectedItem > 0 ? rules.titleOfSelectedItem ?? "" : "" }
            picker.target = onNetwork
            rules.target = onRule
            picker.action = #selector(Action.run)
            rules.action = #selector(Action.run)
            let stack = NSStackView(views: [picker, rules, field])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 10
            for view in stack.arrangedSubviews { view.widthAnchor.constraint(equalToConstant: 340).isActive = true }
            stack.frame.size = stack.fittingSize
            alert.accessoryView = stack
            alert.addButton(withTitle: "添加")
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "移除")
            alert.window.initialFirstResponder = field
            try withExtendedLifetime((onNetwork, onRule)) {
                while true {
                    let result = alert.runModal()
                    guard result == .alertFirstButtonReturn || result == .alertThirdButtonReturn else { return }
                    let list = lists[picker.indexOfSelectedItem]
                    let remove = result == .alertThirdButtonReturn
                    guard let domain = DirectDomain.normalized(field.stringValue) else {
                        alert.informativeText = "请输入完整域名、网址或 *.example.com 形式的子域规则。"
                        continue
                    }
                    if remove && !list.entries.contains(where: { $0.lowercased() == domain }) {
                        alert.informativeText = "列表中没有这条规则，请从已有域名中选择。"
                        continue
                    }
                    try NetworkPreferences.edit(list, input: domain, remove: remove)
                    return
                }
            }
        } catch { NSAlert(error: error).runModal() }
    }

    private final class Action: NSObject {
        let handler: () -> Void
        init(_ handler: @escaping () -> Void) { self.handler = handler }
        @objc func run() { handler() }
    }
}
