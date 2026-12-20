import ApelinCore
import Foundation
import UIKit

/// 一个知识空间里的文档：导入粘贴文本或项目文件、删除文档、进入检索测试。
final class KnowledgeDocumentsController: TableController {
    private struct DocumentRow: Equatable {
        let id: String
        let title: String
        let detail: String
        let chunkCount: Int
        let isSearch: Bool
        let symbolName: String
    }

    private static let searchRowID = "__knowledge_search__"

    private let store = KnowledgeStore(root: DataFolder.app.root)
    private let space: KnowledgeSpace
    private var documents: [KnowledgeDocumentSummary] = []
    private var loader: Task<Void, Never>?

    private lazy var dataSource = TableDataSource<Int, String, DocumentRow>(
        tableView: tableView,
        identifier: { $0.id }
    ) { [weak self] table, _, row in
        self?.cell(in: table, row: row) ?? UITableViewCell()
    }

    init(space: KnowledgeSpace) {
        self.space = space
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(space:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = space.name
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "plus"),
            primaryAction: nil,
            menu: UIMenu(children: [
                UIAction(title: "粘贴文本导入", image: UIImage(systemName: "doc.on.clipboard")) { [weak self] _ in self?.pasteImport() },
                UIAction(title: "从项目文件导入", image: UIImage(systemName: "folder")) { [weak self] _ in self?.importFromProjectFile() },
            ])
        )
        navigationItem.rightBarButtonItem?.accessibilityLabel = "导入文档"
        dataSource.headerTitle = { section in
            section == 0 ? "文档" : "检索测试"
        }
        dataSource.footerTitle = { [weak self] section in
            guard section == 0 else {
                return "检索测试用的是智能体之后检索的同一个索引。中英文都能搜：中文按相邻两字分词，英文按单词；多个词用空格或 | 分隔，词尾的 * 是前缀匹配。"
            }
            let limit = KnowledgeStore.formatBytes(KnowledgeStore.maximumDocumentBytes)
            return "单篇上限 \(limit)，每个空间最多 \(KnowledgeStore.maximumDocumentsPerSpace) 篇。"
                + "同一空间里再次导入同一项目路径或同名文本会更新原文档：内容相同不会重复，内容变了就替换索引。"
                + "只能导入 UTF-8 文本或 Markdown，二进制文件和超大的文件会被拒绝。"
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
        let spaceID = space.id
        loader = Task { [weak self] in
            do {
                let list = try await Task.detached { try store.documents(spaceID: spaceID) }.value
                guard !Task.isCancelled, let self else { return }
                self.refreshControl?.endRefreshing()
                documents = list
                applyRows(list.map { document in
                    let detail = "\(document.source.label) · \(document.chunkCount) 块 · \(document.characterCount) 字"
                    return DocumentRow(id: document.id, title: document.title, detail: detail, chunkCount: document.chunkCount, isSearch: false, symbolName: "doc.text")
                })
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.refreshControl?.endRefreshing()
                documents = []
                applyRows([])
                presentKnowledgeNotice(title: "无法读取文档", message: error.localizedDescription)
            }
        }
    }

    private func applyRows(_ rows: [DocumentRow]) {
        let searchRow = DocumentRow(id: Self.searchRowID, title: "检索测试", detail: "输入关键词，看看能搜到什么", chunkCount: 0, isSearch: true, symbolName: "magnifyingglass")
        dataSource.update([(0, rows), (1, [searchRow])], reconfigure: true)
        tableView.backgroundView = rows.isEmpty ? EmptyStateView(
            symbolName: "books.vertical",
            title: "这个空间还没有文档",
            text: "点右上角的 + 导入：可以粘贴一段文本，或填写项目里的文本/Markdown 文件路径（例如 README.md）。再次导入同一路径或同名文本会更新原文档，不会重复。"
        ) : nil
    }

    private func cell(in table: UITableView, row: DocumentRow) -> UITableViewCell {
        let cell = table.dequeueReusableCell(withIdentifier: "document")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "document")
        var content = UIListContentConfiguration.subtitleCell()
        content.text = row.title
        content.secondaryText = row.detail
        content.secondaryTextProperties.color = .secondaryLabel
        content.secondaryTextProperties.numberOfLines = row.isSearch ? 1 : 2
        content.image = UIImage(systemName: row.symbolName)
        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        cell.selectionStyle = .default
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = row.title
        cell.accessibilityValue = row.detail
        cell.accessibilityTraits = [.button]
        cell.accessibilityHint = row.isSearch ? "连按打开检索测试" : "连按查看文档信息"
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = dataSource.value(at: indexPath) else { return }
        if row.isSearch {
            navigationController?.pushViewController(KnowledgeSearchController(space: space), animated: true)
            return
        }
        guard let document = documents.first(where: { $0.id == row.id }) else { return }
        presentDocumentDetail(document)
    }

    private func presentDocumentDetail(_ document: KnowledgeDocumentSummary) {
        let alert = UIAlertController(
            title: document.title,
            message: "来源：\(document.source.label)\n共 \(document.chunkCount) 块、\(document.characterCount) 字。\n空间：\(space.name)",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "删除", style: .destructive) { [weak self] _ in
            self?.confirmDelete(document)
        })
        alert.addAction(UIAlertAction(title: "好", style: .cancel))
        present(alert, animated: true)
    }

    override func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let row = dataSource.value(at: indexPath), !row.isSearch,
              let document = documents.first(where: { $0.id == row.id }) else { return nil }
        let action = UIContextualAction(style: .destructive, title: "删除") { [weak self] _, _, complete in
            self?.confirmDelete(document)
            complete(true)
        }
        return UISwipeActionsConfiguration(actions: [action])
    }

    private func confirmDelete(_ document: KnowledgeDocumentSummary) {
        presentKnowledgeConfirmation(
            title: "删除文档《\(document.title)》？",
            message: "它的 \(document.chunkCount) 块索引会一起删除，无法恢复。",
            confirmTitle: "删除",
            destructive: true
        ) { [weak self] in
            let id = document.id
            self?.perform { store in try store.deleteDocument(id: id) }
        }
    }

    // MARK: 导入

    private func pasteImport() {
        navigationController?.pushViewController(KnowledgePasteController(space: space), animated: true)
    }

    private func importFromProjectFile() {
        Task { [weak self] in
            let projects = await (try? ProjectSummary.load()) ?? []
            guard let self else { return }
            guard !projects.isEmpty else {
                presentKnowledgeNotice(title: "还没有项目", message: "请先在 Apelin 里创建或导入一个项目，再把其中的文本或 Markdown 文件导入知识库。")
                return
            }
            let sheet = UIAlertController(title: "选择项目", message: "从哪个项目里选择文本/Markdown 文件？", preferredStyle: .actionSheet)
            for project in projects {
                sheet.addAction(UIAlertAction(title: project.displayTitle, style: .default) { [weak self] _ in
                    self?.promptProjectFilePath(for: project)
                })
            }
            sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
            if let popover = sheet.popoverPresentationController {
                popover.sourceView = view
                popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
                popover.permittedArrowDirections = []
            }
            present(sheet, animated: true)
        }
    }

    private func promptProjectFilePath(for project: ProjectSummary) {
        let limit = KnowledgeStore.formatBytes(KnowledgeStore.maximumDocumentBytes)
        let alert = UIAlertController(
            title: "从项目「\(project.displayTitle)」导入",
            message: "填写项目内的相对路径，例如 README.md 或 Documents/notes.md。只支持 UTF-8 文本或 Markdown，单篇上限 \(limit)；二进制文件和更大的文件会被拒绝。",
            preferredStyle: .alert
        )
        alert.addTextField { field in
            field.placeholder = "例如 README.md"
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.clearButtonMode = .whileEditing
            field.accessibilityLabel = "项目内文件路径"
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "导入", style: .default) { [weak self, weak alert] _ in
            let path = alert?.textFields?.first?.text ?? ""
            self?.importFile(project: project, relativePath: path)
        })
        present(alert, animated: true)
    }

    private func importFile(project: ProjectSummary, relativePath: String) {
        guard let projectRoot = DataFolder.app.project(named: project.name) else {
            presentKnowledgeNotice(title: "找不到项目文件夹", message: "项目「\(project.displayTitle)」的文件夹不存在，可能已被删除或移动。")
            return
        }
        let spaceID = space.id
        let spaceName = space.name
        importDocument(spaceName: spaceName) { store in
            try store.importProjectFile(projectRoot: projectRoot, relativePath: relativePath, spaceID: spaceID)
        }
    }

    private func importDocument(spaceName: String, _ operation: @escaping @Sendable (KnowledgeStore) throws -> KnowledgeImportResult) {
        let store = store
        Task { [weak self] in
            do {
                let result = try await Task.detached { try operation(store) }.value
                guard let self else { return }
                presentImportResult(result, spaceName: spaceName)
                load()
            } catch {
                guard let self else { return }
                presentKnowledgeNotice(title: "导入失败", message: error.localizedDescription)
            }
        }
    }

    private func presentImportResult(_ result: KnowledgeImportResult, spaceName: String) {
        let document = result.document
        let title: String
        switch result.change {
        case .created: title = "已导入新文档"
        case .updated: title = "已更新原有文档"
        case .unchanged: title = "内容没有变化"
        }
        let tail = result.change == .unchanged ? "没有重复导入。" : ""
        presentKnowledgeNotice(
            title: title,
            message: "《\(document.title)》在空间「\(spaceName)」里，共 \(document.chunkCount) 块、\(document.characterCount) 字。来源：\(document.source.label)。\(tail)"
        )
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
