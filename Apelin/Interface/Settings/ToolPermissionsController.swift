import ApelinProtocol
import UIKit

/// 「工具权限」一栏列出的工具与它们的中文名。只列会写、会执行、会动设备或
/// 会改动远端的工具：只读工具没有单独策略，按预设与权限模式运行。
enum ToolPermissionCatalog {
    struct Entry: Hashable {
        let tool: String
        let title: String
    }

    static let entries: [Entry] = [
        Entry(tool: AgentToolName.fileWrite.rawValue, title: "写文件"),
        Entry(tool: AgentToolName.fileEdit.rawValue, title: "编辑文件"),
        Entry(tool: AgentToolName.fileCreate.rawValue, title: "新建文件"),
        Entry(tool: AgentToolName.fileExtract.rawValue, title: "解压到项目"),
        Entry(tool: AgentToolName.shellRun.rawValue, title: "运行命令"),
        Entry(tool: AgentToolName.projectBuild.rawValue, title: "构建项目"),
        Entry(tool: AgentToolName.packageInstall.rawValue, title: "安装包"),
        Entry(tool: AgentToolName.packageRemove.rawValue, title: "移除包"),
        Entry(tool: AgentToolName.packagePublish.rawValue, title: "发布包"),
        Entry(tool: AgentToolName.packageRelease.rawValue, title: "发布 GitHub 发行版"),
        Entry(tool: AgentToolName.deviceRespring.rawValue, title: "注销主屏"),
        Entry(tool: AgentToolName.screenCapture.rawValue, title: "截屏"),
        Entry(tool: AgentToolName.screenReadTree.rawValue, title: "读取屏幕界面"),
        Entry(tool: AgentToolName.screenInteract.rawValue, title: "操作屏幕"),
        Entry(tool: AgentToolName.webFetch.rawValue, title: "抓取网页"),
        Entry(tool: AgentToolName.webSearch.rawValue, title: "搜索网页"),
        Entry(tool: AgentToolName.knowledgeSearch.rawValue, title: "检索知识库"),
        Entry(tool: AgentToolName.gitStage.rawValue, title: "暂存更改"),
        Entry(tool: AgentToolName.gitCommit.rawValue, title: "提交"),
        Entry(tool: AgentToolName.gitPush.rawValue, title: "推送"),
        Entry(tool: AgentToolName.gitTag.rawValue, title: "标签"),
        Entry(tool: AgentToolName.gitBranchDelete.rawValue, title: "删除分支"),
        Entry(tool: AgentToolName.gitRestore.rawValue, title: "丢弃更改"),
        Entry(tool: AgentToolName.gitClean.rawValue, title: "删除未跟踪文件"),
        Entry(tool: AgentToolName.gitSquash.rawValue, title: "合并提交"),
        Entry(tool: AgentToolName.projectDelete.rawValue, title: "删除项目"),
        Entry(tool: AgentToolName.toolchainSetup.rawValue, title: "安装工具链"),
        Entry(tool: AgentToolName.sdkImport.rawValue, title: "导入 SDK"),
    ]

    static func title(for tool: String) -> String {
        if let entry = entries.first(where: { $0.tool == tool }) {
            return entry.title
        }
        return AgentToolName(rawValue: tool)?.rawValue ?? tool
    }
}

/// 设置 ▸ 权限模式 ▸ 工具权限：每个工具的「总是允许 / 每次询问 / 禁止」，
/// 「总是允许」还可以限定到工作区里的一段路径。
final class ToolPermissionsController: TableController {
    private enum Section: Hashable {
        case tools
    }

    private struct Row: Hashable {
        let tool: String
        let title: String
        let policy: String
        let scopes: [String]
    }

    private lazy var dataSource = TableDataSource<Section, String, Row>(
        tableView: tableView,
        identifier: { $0.tool },
    ) { [weak self] table, _, row in
        self?.cell(in: table, row: row)
    }

    init() {
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "工具权限"
        updateRows()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateRows()
    }

    private func updateRows() {
        dataSource.footerTitle = { _ in
            "「每次询问」是默认：按权限模式与预设决定。「总是允许」仍受强制必问的操作和路径作用域限制；越出作用域的调用会退回询问。「禁止」在任何模式下都拒绝这个工具。改动从下一条消息起生效。"
        }
        var stored: [String: AgentToolPolicy] = [:]
        for rule in AgentPermissions.toolPolicies {
            stored[rule.tool] = rule
        }
        var rows = ToolPermissionCatalog.entries.map { entry in
            Row(
                tool: entry.tool,
                title: entry.title,
                policy: stored[entry.tool]?.policy ?? "ask",
                scopes: stored[entry.tool]?.scopes ?? [],
            )
        }
        // MCP 与代理扩展工具按名字设过规则的，也要看得见、改得动。
        let known = Set(ToolPermissionCatalog.entries.map(\.tool))
        for tool in stored.keys.sorted() where !known.contains(tool) {
            guard let rule = stored[tool] else { continue }
            rows.append(Row(
                tool: tool,
                title: ToolPermissionCatalog.title(for: tool),
                policy: rule.policy,
                scopes: rule.scopes ?? [],
            ))
        }
        dataSource.update([(.tools, rows)], reconfigure: true)
    }

    private func cell(in tableView: UITableView, row: Row) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "tool")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "tool")
        var content = UIListContentConfiguration.subtitleCell()
        content.text = row.title
        content.secondaryText = Self.summary(policy: row.policy, scopes: row.scopes)
        content.secondaryTextProperties.color = .secondaryLabel
        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = row.title
        cell.accessibilityValue = Self.summary(policy: row.policy, scopes: row.scopes)
        cell.accessibilityTraits = [.button]
        cell.accessibilityHint = "连按可以切换这个工具的权限"
        return cell
    }

    private static func summary(policy: String, scopes: [String]) -> String {
        switch policy {
        case "allow":
            return scopes.isEmpty ? "总是允许（整个项目）" : "总是允许 · 作用域：\(scopes.joined(separator: "、"))"
        case "deny":
            return "禁止"
        default:
            return "每次询问"
        }
    }

    override func tableView(_: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = dataSource.value(at: indexPath) else { return }
        presentPolicyMenu(for: row)
    }

    private func presentPolicyMenu(for row: Row) {
        let sheet = UIAlertController(
            title: "\(row.title) 的权限",
            message: "总是允许仍受强制必问的操作限制。",
            preferredStyle: .actionSheet,
        )
        sheet.addAction(UIAlertAction(title: "总是允许", style: .default) { [weak self] _ in
            self?.askScopes(for: row)
        })
        sheet.addAction(UIAlertAction(title: "每次询问", style: .default) { [weak self] _ in
            self?.save(policy: "ask", scopes: [], for: row.tool)
        })
        sheet.addAction(UIAlertAction(title: "禁止", style: .destructive) { [weak self] _ in
            self?.save(policy: "deny", scopes: [], for: row.tool)
        })
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        present(sheet, animated: true)
    }

    private func askScopes(for row: Row) {
        // 这一页的文案是写好的中文，不是 12 语言 catalog 的 key：用 UIKit 的
        // alert，`String` 参数不会被 Xcode 抽取成可本地化 key。
        let alert = UIAlertController(
            title: "总是允许的范围",
            message: "填写项目相对的路径前缀，多个用逗号分隔；留空表示整个项目。作用域之外的调用仍会逐次询问。",
            preferredStyle: .alert,
        )
        alert.addTextField { field in
            field.placeholder = "例如 Sources, Packages"
            field.clearButtonMode = .whileEditing
            field.accessibilityLabel = "路径作用域"
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let text = alert?.textFields?.first?.text ?? ""
            let scopes = Self.parseScopes(text)
            let dropped = text.split(whereSeparator: { ",，、 \n\t".contains($0) })
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && ToolPolicyScopeRule.components(String($0)) == nil }
            save(policy: "allow", scopes: scopes, for: row.tool)
            if !dropped.isEmpty {
                presentScopeNotice(dropped)
            }
        })
        present(alert, animated: true)
    }

    /// 输入里不合法的前缀经 `String` 参数提示，同样不进 catalog。
    private func presentScopeNotice(_ dropped: [String]) {
        let alert = UIAlertController(
            title: "部分作用域已忽略",
            message: "这些前缀不是项目内的相对路径，已忽略：" + dropped.joined(separator: "、"),
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }

    private static func parseScopes(_ text: String) -> [String] {
        text.split(whereSeparator: { ",，、 \n\t".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && ToolPolicyScopeRule.components(String($0)) != nil }
    }

    private func save(policy: String, scopes: [String], for tool: String) {
        var rules = AgentPermissions.toolPolicies.filter { $0.tool != tool }
        if policy != "ask" {
            rules.append(AgentToolPolicy(tool: tool, policy: policy, scopes: scopes.isEmpty ? nil : scopes))
        }
        AgentPermissions.toolPolicies = rules
        updateRows()
    }
}