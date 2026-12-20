import ApelinCore
import UIKit

/// 检索测试：输入关键词在本地索引里查，显示命中的文档、来源、块号、行号和片段。
/// 用的就是智能体之后调 apelin_knowledge_search 时查的同一个索引。
final class KnowledgeSearchController: TableController, UISearchResultsUpdating, UISearchBarDelegate {
    private struct HitRow: Equatable, Sendable {
        let key: String
        let title: String
        let meta: String
        let snippet: String
    }

    private struct Loaded: Sendable {
        var rows: [HitRow]
        var total: Int
        var failure: String?
    }

    private let store = KnowledgeStore(root: DataFolder.app.root)
    private let initialSpace: KnowledgeSpace?
    private var scopes: [KnowledgeSpace] = []
    private var rows: [HitRow] = []
    private var total = 0
    private var searchedQuery = ""
    private var searchTask: Task<Void, Never>?
    private let searchController = UISearchController(searchResultsController: nil)

    private lazy var dataSource = TableDataSource<Int, String, HitRow>(
        tableView: tableView,
        identifier: { $0.key }
    ) { [weak self] table, _, row in
        self?.cell(in: table, row: row) ?? UITableViewCell()
    }

    init(space: KnowledgeSpace?) {
        initialSpace = space
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(space:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "检索测试"
        navigationItem.backButtonDisplayMode = .minimal
        scopes = (try? store.spaces()) ?? []

        searchController.searchResultsUpdater = self
        searchController.obscuresBackgroundDuringPresentation = false
        searchController.searchBar.delegate = self
        searchController.searchBar.placeholder = "输入关键词，例如 知识库 或 memory"
        searchController.searchBar.autocapitalizationType = .none
        searchController.searchBar.autocorrectionType = .no
        searchController.searchBar.scopeButtonTitles = ["全部空间"] + scopes.map(\.name)
        if let initialSpace, let index = scopes.firstIndex(where: { $0.id == initialSpace.id }) {
            searchController.searchBar.selectedScopeButtonIndex = index + 1
        } else {
            searchController.searchBar.selectedScopeButtonIndex = 0
        }
        navigationItem.searchController = searchController
        navigationItem.hidesSearchBarWhenScrolling = false
        definesPresentationContext = true

        dataSource.headerTitle = { _ in "结果" }
        dataSource.footerTitle = { [weak self] _ in
            guard let self, !rows.isEmpty else { return nil }
            let query = searchedQuery.isEmpty ? "" : "「\(searchedQuery)」"
            return "关键词\(query)共命中 \(total) 块，显示前 \(rows.count) 条。中文按相邻两字分词，英文按单词；多个词用空格或 | 分隔，词尾的 * 是前缀匹配。"
        }
        applyState(example: true)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        dataSource.beginLoad()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        searchTask?.cancel()
    }

    // MARK: - 搜索

    func updateSearchResults(for searchController: UISearchController) {
        scheduleSearch(searchController.searchBar.text ?? "")
    }

    func searchBar(_: UISearchBar, selectedScopeButtonIndexDidChange _: Int) {
        scheduleSearch(searchController.searchBar.text ?? "")
    }

    private func scheduleSearch(_ text: String) {
        searchTask?.cancel()
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            rows = []
            total = 0
            searchedQuery = ""
            applyState(example: true)
            return
        }
        let store = store
        let scopeIndex = searchController.searchBar.selectedScopeButtonIndex
        let spaceID: String? = scopeIndex > 0 && scopeIndex - 1 < scopes.count ? scopes[scopeIndex - 1].id : nil
        searchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            let loaded = await Task.detached { () -> Loaded in
                do {
                    let answer = try store.search(query, spaceID: spaceID, limit: KnowledgeStore.maximumSearchLimit)
                    let rows = answer.results.map { hit -> HitRow in
                        let space = hit.spaceName ?? hit.spaceID
                        let lines = hit.startLine == hit.endLine ? "第 \(hit.startLine) 行" : "第 \(hit.startLine)–\(hit.endLine) 行"
                        let meta = "\(space) · \(hit.source.label) · 第 \(hit.chunkIndex) 块（\(lines)）"
                        return HitRow(key: "\(hit.documentID)#\(hit.chunkIndex)", title: hit.title, meta: meta, snippet: hit.snippet)
                    }
                    return Loaded(rows: rows, total: answer.total, failure: nil)
                } catch {
                    return Loaded(rows: [], total: 0, failure: error.localizedDescription)
                }
            }.value
            guard !Task.isCancelled, let self else { return }
            rows = loaded.rows
            total = loaded.total
            searchedQuery = query
            applyState(example: false)
            if let failure = loaded.failure {
                presentKnowledgeNotice(title: "检索失败", message: failure)
            }
        }
    }

    private func applyState(example: Bool) {
        if example {
            tableView.backgroundView = EmptyStateView(
                symbolName: "text.magnifyingglass",
                title: "输入关键词测试检索",
                text: "中英文都能搜：中文按相邻两字分词，英文按单词。多个词用空格或 | 分隔，词尾的 * 是前缀匹配。\n例如：知识库、memory、部署|安装。"
            )
        } else if rows.isEmpty {
            tableView.backgroundView = EmptyStateView(
                symbolName: "magnifyingglass",
                title: "没有找到匹配的片段",
                text: "试试更短的关键词或同义词，或用 | 分隔多个词；也检查一下上面的空间筛选是不是选对了。"
            )
        } else {
            tableView.backgroundView = nil
        }
        dataSource.update([(0, rows)], reconfigure: true)
    }

    // MARK: - 表格

    private func cell(in table: UITableView, row: HitRow) -> UITableViewCell {
        let cell = table.dequeueReusableCell(withIdentifier: "hit")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "hit")
        var content = UIListContentConfiguration.subtitleCell()
        content.text = row.title
        content.secondaryText = row.meta + "\n" + row.snippet
        content.secondaryTextProperties.color = .secondaryLabel
        content.secondaryTextProperties.numberOfLines = 5
        cell.contentConfiguration = content
        cell.accessoryType = .none
        cell.selectionStyle = .none
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = "\(row.title)，\(row.meta)"
        cell.accessibilityValue = row.snippet
        cell.accessibilityTraits = [.staticText]
        return cell
    }
}
