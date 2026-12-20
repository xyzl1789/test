import ApelinCore
import UIKit

/// 设置 ▸ Agent ▸ 角色卡：角色卡列表，新建、编辑、复制、删除都在这里。
final class CharactersController: UITableViewController {
    private let store = CharacterStore(root: DataFolder.app.root)
    private var cards: [CharacterCard] = []
    private var unreadable = 0
    private var loadError: String?

    init() {
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "角色卡"
        navigationItem.backButtonDisplayMode = .minimal
        let add = UIBarButtonItem(
            image: UIImage(systemName: "plus"),
            primaryAction: UIAction { [weak self] _ in self?.addCard() },
        )
        add.accessibilityLabel = "新建角色卡"
        navigationItem.rightBarButtonItem = add
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 64
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: .charactersDidChange, object: nil)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    @objc private func reload() {
        do {
            cards = try store.list()
            unreadable = try store.unreadableCount()
            loadError = nil
        } catch {
            cards = []
            unreadable = 0
            loadError = error.localizedDescription
        }
        if let loadError {
            tableView.backgroundView = EmptyStateView(symbolName: "exclamationmark.triangle", title: "无法读取角色卡", text: loadError)
        } else if cards.isEmpty {
            tableView.backgroundView = EmptyStateView(
                symbolName: "person.2.circle",
                title: "还没有角色卡",
                text: "点右上角的 + 新建角色卡：填写名称、头像与人设提示词，之后可以在会话里指定默认角色，或用 @ 点名多个角色一起发言。",
            )
        } else {
            tableView.backgroundView = nil
        }
        tableView.reloadData()
    }

    private func detail(for card: CharacterCard) -> String {
        var parts: [String] = []
        if let model = card.model, !model.isEmpty {
            parts.append("绑定模型：\(model)")
        }
        let persona = card.persona.trimmingCharacters(in: .whitespacesAndNewlines)
        if persona.isEmpty {
            parts.append("未填写人设")
        } else {
            let firstLine = persona.split(whereSeparator: \.isNewline).first.map(String.init) ?? persona
            parts.append(String(firstLine.prefix(30)))
        }
        return parts.joined(separator: " · ")
    }

    override func numberOfSections(in _: UITableView) -> Int { 1 }

    override func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int { cards.count }

    override func tableView(_: UITableView, titleForFooterInSection _: Int) -> String? {
        var lines = [
            "角色卡保存在本应用的数据目录里，不会上传。在会话里可以指定默认角色，也可以一次点名多个角色（例如 @小明 @小红）协作发言；每个角色使用自己的人设提示词，但审批模式与工具权限仍由会话统一决定，不会被角色放宽。",
        ]
        if unreadable > 0 {
            lines.append("另有 \(unreadable) 条无法读取的旧记录已原样保留。")
        }
        return lines.joined(separator: "\n\n")
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "character")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "character")
        guard cards.indices.contains(indexPath.row) else { return cell }
        let card = cards[indexPath.row]
        let detailText = detail(for: card)
        var content = UIListContentConfiguration.subtitleCell()
        content.text = card.name
        content.secondaryText = detailText
        content.secondaryTextProperties.color = .secondaryLabel
        content.secondaryTextProperties.numberOfLines = 2
        content.image = CharacterAvatar.image(for: card, pointSize: 22)
        content.imageProperties.maximumSize = CGSize(width: 34, height: 34)
        content.imageProperties.reservedLayoutSize = CGSize(width: 38, height: 38)
        content.imageProperties.tintColor = .secondaryLabel
        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = card.name
        cell.accessibilityValue = detailText
        cell.accessibilityTraits = [.button]
        cell.accessibilityHint = "连按编辑角色卡"
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard cards.indices.contains(indexPath.row) else { return }
        edit(cards[indexPath.row])
    }

    override func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard cards.indices.contains(indexPath.row) else { return nil }
        let card = cards[indexPath.row]
        let delete = UIContextualAction(style: .destructive, title: "删除") { [weak self] _, _, complete in
            self?.confirmDelete(card)
            complete(true)
        }
        let duplicate = UIContextualAction(style: .normal, title: "复制") { [weak self] _, _, complete in
            self?.duplicate(card)
            complete(true)
        }
        return UISwipeActionsConfiguration(actions: [delete, duplicate])
    }

    override func tableView(_: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point _: CGPoint) -> UIContextMenuConfiguration? {
        guard cards.indices.contains(indexPath.row) else { return nil }
        let card = cards[indexPath.row]
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: [
                UIAction(title: "编辑", image: UIImage(systemName: "pencil")) { _ in self?.edit(card) },
                UIAction(title: "复制", image: UIImage(systemName: "plus.square.on.square")) { _ in self?.duplicate(card) },
                UIAction(title: "删除", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in self?.confirmDelete(card) },
            ])
        }
    }

    private func addCard() {
        let editor = CharacterEditorController(card: CharacterCard(name: "", persona: ""), isNew: true)
        editor.onSaved = { [weak self] in self?.reload() }
        navigationController?.pushViewController(editor, animated: true)
    }

    private func edit(_ card: CharacterCard) {
        let editor = CharacterEditorController(card: card, isNew: false)
        editor.onSaved = { [weak self] in self?.reload() }
        navigationController?.pushViewController(editor, animated: true)
    }

    private func duplicate(_ card: CharacterCard) {
        do {
            _ = try store.duplicate(id: card.id)
            NotificationCenter.default.post(name: .charactersDidChange, object: nil)
            reload()
        } catch {
            showAlert(title: "无法复制角色卡", message: error.localizedDescription)
        }
    }

    private func confirmDelete(_ card: CharacterCard) {
        let alert = UIAlertController(
            title: "删除角色卡「\(card.name)」？",
            message: "删除后无法恢复，角色卡的头像图片也会一起删除。已经发送过的消息不受影响。",
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "删除", style: .destructive) { [weak self] _ in
            guard let self else { return }
            do {
                try store.delete(id: card.id)
                NotificationCenter.default.post(name: .charactersDidChange, object: nil)
                reload()
            } catch {
                showAlert(title: "无法删除角色卡", message: error.localizedDescription)
            }
        })
        present(alert, animated: true)
    }

    private func showAlert(title: String, message: String) {
        let alert = UIAlertController(title: title, message: message.isEmpty ? nil : message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }
}
