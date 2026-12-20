import ApelinCore
import UIKit

/// 聊天「更多」菜单里的「工作流」入口：列出这个项目本地保存的工作流。
/// 工作流定义与运行记录按项目隔离，只显示当前项目文件夹名下的内容。
final class WorkflowListController: TableController {
    private enum Section: Hashable {
        case workflows
    }

    private enum RowID: Hashable {
        case workflow(UUID)
    }

    private struct Row: Hashable {
        let id: RowID
        let workflowID: UUID
        let name: String
        let detail: String
    }

    private let projectName: String
    private var refreshTimer: Timer?
    private lazy var emptyStateView: UIView = makeEmptyStateView()

    private lazy var dataSource = TableDataSource<Section, RowID, Row>(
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

    deinit {
        refreshTimer?.invalidate()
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
        let help = UIBarButtonItem(
            title: "怎么用",
            primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                WorkflowHelp.present(from: self)
            },
        )
        help.accessibilityLabel = "工作流怎么用"
        navigationItem.rightBarButtonItems = [help, add]
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: .workflowChanged, object: nil)
        reload()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        dataSource.beginLoad()
        reload()
        startRefreshTimer()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    /// 定时运行由会话宿主在后台更新记录：页面可见时定期重读，看到最新状态与下次触发时间。
    private func startRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(timeInterval: 3, target: self, selector: #selector(poll), userInfo: nil, repeats: true)
    }

    @objc private dynamic func poll() {
        guard isViewLoaded else { return }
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
            var parts = ["\(definition.steps.count) 个步骤", status]
            if definition.schedule != nil {
                let state = WorkflowRunner.shared.scheduleState(workflowID: definition.id, projectName: projectName)
                parts.append(WorkflowPresentation.scheduleDetail(definition: definition, state: state))
            }
            return Row(
                id: .workflow(definition.id),
                workflowID: definition.id,
                name: definition.name,
                detail: parts.joined(separator: " · "),
            )
        }
        tableView.backgroundView = rows.isEmpty ? emptyStateView : nil
        dataSource.footerTitle = { _ in
            rows.isEmpty
                ? nil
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
            WorkflowDetailController(projectName: projectName, definitionID: row.workflowID),
            animated: true,
        )
    }

    private func createWorkflow() {
        navigationController?.pushViewController(
            WorkflowEditorController(projectName: projectName, definition: nil),
            animated: true,
        )
    }

    /// 空状态：说明工作流是什么，并给出「新建工作流」与「从示例创建」两个直接入口。
    private func makeEmptyStateView() -> UIView {
        let container = UIView()
        let stack = UIStackView()
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor, constant: -30),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -28),
        ])

        let headline = UILabel()
        headline.text = "还没有工作流"
        headline.font = .preferredFont(forTextStyle: .headline)
        headline.adjustsFontForContentSizeCategory = true
        headline.textAlignment = .center
        headline.numberOfLines = 0
        stack.addArrangedSubview(headline)

        let body = UILabel()
        body.text = "工作流 = 把几步 AI 任务按顺序自动做，每步都是这个项目里的独立会话，需要审批的操作会停下来等你点。"
        body.font = .preferredFont(forTextStyle: .body)
        body.adjustsFontForContentSizeCategory = true
        body.textColor = .secondaryLabel
        body.textAlignment = .center
        body.numberOfLines = 0
        stack.addArrangedSubview(body)

        var createConfig = UIButton.Configuration.filled()
        createConfig.title = "新建工作流"
        createConfig.cornerStyle = .medium
        let create = UIButton(configuration: createConfig, primaryAction: UIAction { [weak self] _ in
            self?.createWorkflow()
        })
        create.accessibilityLabel = "新建工作流"
        stack.addArrangedSubview(create)

        var sampleConfig = UIButton.Configuration.tinted()
        sampleConfig.title = "从示例创建"
        sampleConfig.cornerStyle = .medium
        let sample = UIButton(configuration: sampleConfig, primaryAction: UIAction { [weak self] _ in
            self?.createSample()
        })
        sample.accessibilityLabel = "从示例创建"
        stack.addArrangedSubview(sample)

        stack.setCustomSpacing(18, after: body)
        return container
    }

    /// 一键创建一个预填好的两步示例并直接打开运行页。
    private func createSample() {
        let steps = [
            WorkflowStep(
                title: "列出项目文件",
                prompt: "列出这个项目里的文件，并用三句话简述每一类文件的作用。",
            ),
            WorkflowStep(
                title: "总结并给出下一步",
                prompt: "上一步的结果是：\n{{previous}}\n\n请用三句话总结这个项目最值得先看的三个地方，并说明建议先从哪个文件入手。关注点：{{focus}}",
            ),
        ]
        let definition = WorkflowDefinition(
            projectName: projectName,
            name: "示例：项目速览",
            detail: "两步示例：先列出项目文件并简述，再根据上一步的输出做总结。可以直接运行，也可以编辑后再用。",
            inputs: [
                WorkflowInput(name: "focus", title: "关注点", defaultValue: "项目结构"),
            ],
            steps: steps,
        )
        do {
            try WorkflowRunner.shared.saveDefinition(definition)
        } catch {
            let alert = UIAlertController(title: "无法创建示例", message: error.readableMessage, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "好", style: .cancel))
            present(alert, animated: true)
            return
        }
        navigationController?.pushViewController(
            WorkflowDetailController(projectName: projectName, definitionID: definition.id),
            animated: true,
        )
    }
}
