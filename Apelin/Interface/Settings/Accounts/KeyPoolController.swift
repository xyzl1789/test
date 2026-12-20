import ApelinCore
import ApelinProtocol
import UIKit

/// 设置 ▸ 模型服务商 ▸ 账号菜单 ▸ 密钥池：查看兼容账号的原始密钥与额外密钥
/// （只显示掩码与使用统计），添加新密钥或移除额外密钥。密钥本身只保存在系统
/// 钥匙串中，这里与任何错误提示都不会展示或记录完整密钥。
final class KeyPoolController: UITableViewController {
    private let provider: AgentProvider
    private let accountID: String?
    private var entries: [AgentKeyPoolEntrySummary] = []
    private var loading = true
    private var failure: String?
    private var busy = false

    init(provider: AgentProvider, accountID: String?) {
        self.provider = provider
        self.accountID = accountID
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(provider:accountID:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "密钥池"
        navigationItem.backButtonDisplayMode = .minimal
        let add = UIBarButtonItem(
            image: UIImage(systemName: "plus"),
            primaryAction: UIAction { [weak self] _ in self?.promptAddKey() },
        )
        add.accessibilityLabel = "添加密钥"
        navigationItem.rightBarButtonItem = add
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 72
        refreshControl = UIRefreshControl()
        refreshControl?.addAction(UIAction { [weak self] _ in self?.load() }, for: .valueChanged)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if loading { load() }
    }

    private func load() {
        loading = true
        failure = nil
        tableView.reloadData()
        let provider = provider
        let accountID = accountID
        Task { [weak self] in
            do {
                let response = try await ApelinService.app.agentKeyPool(provider: provider, accountID: accountID)
                guard let self else { return }
                entries = response.entries
                failure = nil
                loading = false
                refreshControl?.endRefreshing()
                tableView.reloadData()
                updateBackground()
            } catch {
                guard let self else { return }
                loading = false
                failure = error.localizedDescription
                refreshControl?.endRefreshing()
                tableView.reloadData()
                updateBackground()
            }
        }
    }

    private func updateBackground() {
        if let failure {
            tableView.backgroundView = EmptyStateView(symbolName: "exclamationmark.triangle", title: "无法读取密钥池", text: failure)
        } else if !loading, entries.isEmpty {
            tableView.backgroundView = EmptyStateView(
                symbolName: "key",
                title: "密钥池为空",
                text: "没有读到这个账号的密钥池信息，请尝试下拉刷新。",
            )
        } else {
            tableView.backgroundView = nil
        }
    }

    override func numberOfSections(in _: UITableView) -> Int { failure == nil && !loading ? 1 : 0 }

    override func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int { entries.count }

    override func tableView(_: UITableView, titleForHeaderInSection _: Int) -> String? {
        entries.isEmpty ? nil : "按顺序使用"
    }

    override func tableView(_: UITableView, titleForFooterInSection _: Int) -> String? {
        let general = "密钥按这里显示的顺序使用；遇到 401、429、5xx 或网络错误会切换到下一把，全部失败时返回最后一次的原始错误，不会循环重试。界面只显示尾号掩码，密钥保存在系统钥匙串里，不会写入日志或错误信息。账号的接口格式（Chat Completions / Responses）设置不受影响。"
        guard entries.count <= 1 else { return general }
        return "当前只有原始密钥，单密钥行为与以前完全一致。点右上角的 + 添加额外 API 密钥，即可与原始密钥组成密钥池轮流使用。\n\n" + general
    }

    private func detailText(for entry: AgentKeyPoolEntrySummary, index: Int) -> String {
        var parts: [String] = []
        parts.append(entry.isOriginal ? "原始密钥" : "密钥 \(index)")
        parts.append("掩码 \(entry.masked)")
        parts.append("已使用 \(entry.useCount) 次")
        if let lastUsed = entry.lastUsedAt {
            parts.append("最后使用：\(Self.dateText(lastUsed))")
        } else {
            parts.append("尚未使用")
        }
        if let reason = entry.lastFailureReason {
            if let at = entry.lastFailureAt {
                parts.append("最近失败：\(reason)（\(Self.dateText(at))）")
            } else {
                parts.append("最近失败：\(reason)")
            }
        }
        return parts.joined(separator: " · ")
    }

    private static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter.string(from: date)
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "key") ?? UITableViewCell(style: .subtitle, reuseIdentifier: "key")
        guard entries.indices.contains(indexPath.row) else { return cell }
        let entry = entries[indexPath.row]
        let detail = detailText(for: entry, index: indexPath.row)
        var content = UIListContentConfiguration.subtitleCell()
        content.text = entry.isOriginal ? "原始密钥 \(entry.masked)" : "额外密钥 \(entry.masked)"
        content.secondaryText = detail
        content.secondaryTextProperties.color = .secondaryLabel
        content.secondaryTextProperties.numberOfLines = 0
        content.image = UIImage(systemName: entry.isOriginal ? "key.fill" : "key")
        content.imageProperties.tintColor = .secondaryLabel
        cell.contentConfiguration = content
        cell.selectionStyle = .none
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = entry.isOriginal ? "原始密钥，掩码 \(entry.masked)" : "额外密钥，掩码 \(entry.masked)"
        cell.accessibilityValue = detail
        cell.accessibilityTraits = .staticText
        return cell
    }

    override func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard entries.indices.contains(indexPath.row) else { return nil }
        let entry = entries[indexPath.row]
        guard !entry.isOriginal else { return nil }
        let remove = UIContextualAction(style: .destructive, title: "移除") { [weak self] _, _, complete in
            self?.confirmRemove(entry)
            complete(true)
        }
        return UISwipeActionsConfiguration(actions: [remove])
    }

    private func promptAddKey() {
        guard !busy else { return }
        let alert = UIAlertController(
            title: "添加 API 密钥",
            message: "新密钥会追加到密钥池末尾；它只会保存在系统钥匙串里，之后界面只显示末尾四位。",
            preferredStyle: .alert,
        )
        alert.addTextField { field in
            field.placeholder = "粘贴新的 API 密钥"
            field.isSecureTextEntry = true
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.spellCheckingType = .no
            field.clearButtonMode = .whileEditing
            field.accessibilityLabel = "新的 API 密钥"
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "添加", style: .default) { [weak self, weak alert] _ in
            let value = alert?.textFields?.first?.text ?? ""
            self?.perform(add: [value], remove: nil)
        })
        present(alert, animated: true)
    }

    private func confirmRemove(_ entry: AgentKeyPoolEntrySummary) {
        let alert = UIAlertController(
            title: "移除这把密钥？",
            message: "将从密钥池移除掩码为 \(entry.masked) 的密钥，之后不会再使用它。原始密钥不受影响。",
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "移除", style: .destructive) { [weak self] _ in
            self?.perform(add: nil, remove: [entry.id])
        })
        present(alert, animated: true)
    }

    private func perform(add: [String]?, remove: [String]?) {
        guard !busy else { return }
        busy = true
        let provider = provider
        let accountID = accountID
        Task { [weak self] in
            defer { self?.busy = false }
            do {
                try await ApelinService.app.agentKeyPool(provider: provider, accountID: accountID, add: add, remove: remove)
                guard let self else { return }
                busy = false
                load()
            } catch {
                guard let self else { return }
                busy = false
                let alert = UIAlertController(title: "操作没有完成", message: error.localizedDescription, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "好", style: .default))
                present(alert, animated: true)
            }
        }
    }
}
