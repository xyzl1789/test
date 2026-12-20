import ApelinCore
import UIKit

/// 聊天「更多」菜单里的「工作流」入口：列出这个项目本地保存的工作流。
/// 工作流定义与运行记录按项目隔离，只显示当前项目文件夹名下的内容。
final class WorkflowListController: TableController {
    private enum Section: Hashable {
        case workflows
    }

    private struct Row: Hashable {
        let id: UUID
        let name: String
        let detail: String
    }

    private let projectName: String

    private lazy var dataSource = TableDataSource<Section, UUID, Row>(
        tableView: tableView,
        identifier: { $0.id },
    ) { [weak self] table, _, row in
        self?.cell(in: table, row: row)
    }

    init(projectName: String) {
        self.projectName = projectName
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(projectName:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "工作流"
        navigationItem.backButtonDisplayMode = .minimal
        let add = UIBarButtonItem(
            image: UIImage(systemName: "plus"),
            primaryAction: UIAction { [weak self] _ in self?.createWorkflow() },
        )
        add.accessibilityLabel = "新建工作流"
        navigationItem.rightBarButtonItem = add
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: .workflowChanged, object: nil)
        reload()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        dataSource.beginLoad()
        reload()
    }

    @objc private dynamic func reload() {
        guard isViewLoaded else { return }
        let definitions = WorkflowRunner.shared.definitions(for: projectName)
        let runs = WorkflowRunner.shared.runs(for: projectName)
        for run in runs where run.status.isActive {
            WorkflowRunner.shared.ensureDriving(runID: run.id, projectName: projectName)
        }
        // runs 已按创建时间从新到旧排列，每个工作流取第一条。
        var latest: [UUID: WorkflowRun] = [:]
        for run in runs where latest[run.workflowID] == nil {
            latest[run.workflowID] = run
        }
        let rows = definitions.map { definition -> Row in
            let status = latest[definition.id].map { WorkflowPresentation.runSummary($0) } ?? "还没有运行"
            return Row(
                id: definition.id,
                name: definition.name,
                detail: "\(definition.steps.count) 个步骤 · \(status)",
            )
        }
        dataSource.footerTitle = { _ in
            rows.isEmpty
                ? "还没有工作流。点右上角的加号新建一个。"
                : "工作流只属于这个项目。每个步骤都是一次独立的智能体会话，按当前的权限模式与工具权限策略执行；需要审批的操作会在工作流页面等待你批准，不会被跳过。"
        }
        dataSource.update([(.workflows, rows)], reconfigure: true)
    }

    private func cell(in tableView: UITableView, row: Row) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "workflow")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "workflow")
        var content = UIListContentConfiguration.subtitleCell()
        content.text = row.name
        content.secondaryText = row.detail
        content.secondaryTextProperties.color = .secondaryLabel
        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = dataSource.value(at: indexPath) else { return }
        navigationController?.pushViewController(
            WorkflowDetailController(projectName: projectName, definitionID: row.id),
            animated: true,
        )
    }

    private func createWorkflow() {
        navigationController?.pushViewController(
            WorkflowEditorController(projectName: projectName, definition: nil),
            animated: true,
        )
    }
}
