import ApelinCore
import UIKit

/// 知识库页面共用的提示框。这里用 UIKit 的 UIAlertController 直接显示
/// 写好的中文文案，不走多语言目录。
extension UIViewController {
    func presentKnowledgeNotice(title: String, message: String, onDismiss: @escaping () -> Void = {}) {
        let alert = UIAlertController(title: title, message: message.isEmpty ? nil : message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default) { _ in onDismiss() })
        present(alert, animated: true)
    }

    func presentKnowledgeConfirmation(
        title: String,
        message: String,
        confirmTitle: String,
        destructive: Bool = false,
        onCancel: @escaping () -> Void = {},
        onConfirm: @escaping () -> Void
    ) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in onCancel() })
        alert.addAction(UIAlertAction(title: confirmTitle, style: destructive ? .destructive : .default) { _ in onConfirm() })
        present(alert, animated: true)
    }
}

/// 设置 ▸ Agent ▸ 知识库：知识空间列表。空间之间互不干扰，每个空间有自己的
/// 文档和索引；点开一个空间可以导入、删除文档并测试检索。
final class KnowledgeController: TableController {
    private struct SpaceRow: Equatable {
        let id: String
        let name: String
        let detail: String
    }

    private struct Loaded: Sendable {
        var spaces: [KnowledgeSpace]
        var documentCounts: [String: Int]
        var chunkCounts: [String: Int]
        var failure: String?
    }

    private let store = KnowledgeStore(root: DataFolder.app.root)
    private var spaces: [KnowledgeSpace] = []
    private var loader: Task<Void, Never>?

    private lazy var dataSource = TableDataSource<Int, String, SpaceRow>(
        tableView: tableView,
        identifier: { $0.id }
    ) { [weak self] table, _, row in
        self?.cell(in: table, row: row) ?? UITableViewCell()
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
        title = "知识库"
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "plus"),
            primaryAction: UIAction { [weak self] _ in self?.addSpace() }
        )
        navigationItem.rightBarButtonItem?.accessibilityLabel = "新建知识空间"
        dataSource.headerTitle = { _ in "知识空间" }
        dataSource.footerTitle = { _ in
            "知识库把粘贴的文本和项目里的文本/Markdown 文件按块建立索引，保存在本应用的数据目录里，不会上传。"
                + "智能体通过只读工具 apelin_knowledge_search 检索；每次检索是否需要你确认，由 设置 ▸ 权限模式 ▸ 工具权限 决定。"
        }
        refreshControl = UIRefreshControl()
        refreshControl?.addAction(UIAction { [weak self] _ in self?.load() }, for: .valueChanged)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        load()
    }

    private func load() {
        loader?.cancel()
        let store = store
        loader = Task { [weak self] in
            let loaded = await Task.detached { () -> Loaded in
                do {
                    let spaces = try store.ensureDefaultSpace()
                    // 把索引和文档文件对齐；索引损坏时这里会留档旧库并重建。
                    try? store.reindexIfNeeded()
                    let documents = try store.documents()
                    var documentCounts: [String: Int] = [:]
                    var chunkCounts: [String: Int] = [:]
                    for document in documents {
                        documentCounts[document.spaceID, default: 0] += 1
                        chunkCounts[document.spaceID, default: 0] += document.chunkCount
                    }
                    return Loaded(spaces: spaces, documentCounts: documentCounts, chunkCounts: chunkCounts, failure: nil)
                } catch {
                    return Loaded(spaces: [], documentCounts: [:], chunkCounts: [:], failure: error.localizedDescription)
                }
            }.value
            guard !Task.isCancelled, let self else { return }
            self.refreshControl?.endRefreshing()
            if let failure = loaded.failure {
                presentKnowledgeNotice(title: "无法读取知识库", message: failure)
            }
            spaces = loaded.spaces
            let rows = loaded.spaces.map { space -> SpaceRow in
                let documents = loaded.documentCounts[space.id] ?? 0
                let chunks = loaded.chunkCounts[space.id] ?? 0
                let detail = documents == 0 ? "还没有文档" : "\(documents) 篇文档 · \(chunks) 块"
                return SpaceRow(id: space.id, name: space.name, detail: detail)
            }
            dataSource.update([(0, rows)], reconfigure: true)
            tableView.backgroundView = rows.isEmpty ? EmptyStateView(
                symbolName: "books.vertical",
                title: "还没有知识空间",
                text: "点右上角的 + 新建一个知识空间，然后导入文本或项目文件。"
            ) : nil
        }
    }

    private func cell(in table: UITableView, row: SpaceRow) -> UITableViewCell {
        let cell = table.dequeueReusableCell(withIdentifier: "space")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "space")
        var content = UIListContentConfiguration.subtitleCell()
        content.text = row.name
        content.secondaryText = row.detail
        content.secondaryTextProperties.color = .secondaryLabel
        content.secondaryTextProperties.numberOfLines = 1
        content.leadingGlyph(.folder)
        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        cell.selectionStyle = .default
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = row.name
        cell.accessibilityValue = row.detail
        cell.accessibilityTraits = [.button]
        cell.accessibilityHint = "连按打开这个空间，导入文档或测试检索"
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = dataSource.value(at: indexPath), let space = spaces.first(where: { $0.id == row.id }) else { return }
        navigationController?.pushViewController(KnowledgeDocumentsController(space: space), animated: true)
    }

    override func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let row = dataSource.value(at: indexPath) else { return nil }
        let delete = UIContextualAction(style: .destructive, title: "删除") { [weak self] _, _, complete in
            self?.confirmDelete(row)
            complete(true)
        }
        let rename = UIContextualAction(style: .normal, title: "重命名") { [weak self] _, _, complete in
            self?.promptRename(row)
            complete(true)
        }
        return UISwipeActionsConfiguration(actions: [delete, rename])
    }

    override func tableView(_: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point _: CGPoint) -> UIContextMenuConfiguration? {
        guard let row = dataSource.value(at: indexPath) else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: [
                UIAction(title: "重命名", image: UIImage(systemName: "pencil")) { _ in self?.promptRename(row) },
                UIAction(title: "删除", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in self?.confirmDelete(row) },
            ])
        }
    }

    private func addSpace() {
        promptSpaceName(
            title: "新建知识空间",
            message: "空间用来分开不同的文档集合，检索时可以只搜一个空间。最多 \(KnowledgeStore.maximumSpaces) 个。",
            initial: "",
            confirmTitle: "创建"
        ) { [weak self] name in
            self?.perform { store in _ = try store.createSpace(name: name) }
        }
    }

    private func promptRename(_ row: SpaceRow) {
        let id = row.id
        promptSpaceName(
            title: "重命名空间",
            message: "新名称只改变显示，空间里的文档和索引都保留。",
            initial: row.name,
            confirmTitle: "保存"
        ) { [weak self] name in
            self?.perform { store in _ = try store.renameSpace(id: id, name: name) }
        }
    }

    private func promptSpaceName(title: String, message: String, initial: String, confirmTitle: String, onConfirm: @escaping (String) -> Void) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addTextField { field in
            field.text = initial
            field.placeholder = "例如 工作笔记"
            field.clearButtonMode = .whileEditing
            field.accessibilityLabel = "空间名称"
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: confirmTitle, style: .default) { [weak alert] _ in
            let name = alert?.textFields?.first?.text ?? ""
            onConfirm(name)
        })
        present(alert, animated: true)
    }

    private func confirmDelete(_ row: SpaceRow) {
        let id = row.id
        presentKnowledgeConfirmation(
            title: "删除空间「\(row.name)」？",
            message: "这个空间里的所有文档和索引都会一起删除，无法恢复。其他空间不受影响。",
            confirmTitle: "删除",
            destructive: true
        ) { [weak self] in
            self?.perform { store in try store.deleteSpace(id: id) }
        }
    }

    private func perform(_ change: @escaping @Sendable (KnowledgeStore) throws -> Void) {
        let store = store
        Task { [weak self] in
            do {
                try await Task.detached { try change(store) }.value
                self?.load()
            } catch {
                guard let self else { return }
                presentKnowledgeNotice(title: "操作没有完成", message: error.localizedDescription)
                load()
            }
        }
    }
}
