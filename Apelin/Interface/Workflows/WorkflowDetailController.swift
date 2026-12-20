import ApelinCore
import ApelinProtocol
import UIKit

private enum WorkflowApprovalError: Error, LocalizedError {
    case ownerCheckFailed

    var errorDescription: String? {
        "未通过设备所有者验证，审批请求仍在等待。"
    }
}

/// 一个工作流的详情：运行、暂停、继续、取消、审批、查看每一步的输出与运行记录。
/// 工作流定义与运行记录按项目隔离；审批沿用现有会话的审批与工具权限策略，工作流不会替用户批准。
final class WorkflowDetailController: TableController {
    private enum Section: Hashable {
        case summary
        case run
        case steps
        case history
    }

    private enum RowKind: Hashable {
        case help
        case detail
        case schedule
        case inputs
        case edit
        case delete
        case hint
        case start
        case run
        case pause
        case resume
        case cancel
        case approval(id: String)
        case step(index: Int)
        case history(id: UUID)
    }

    private struct Row: Hashable {
        let kind: RowKind
        let title: String
        let value: String?
        let destructive: Bool
        let selectable: Bool

        init(
            kind: RowKind,
            title: String,
            value: String? = nil,
            destructive: Bool = false,
            selectable: Bool = false,
        ) {
            self.kind = kind
            self.title = title
            self.value = value
            self.destructive = destructive
            self.selectable = selectable
        }
    }

    private let projectName: String
    private let definitionID: UUID
    private var definition: WorkflowDefinition?
    private var latestRun: WorkflowRun?
    private var refreshTimer: Timer?

    private lazy var dataSource = TableDataSource<Section, RowKind, Row>(
        tableView: tableView,
        identifier: { $0.kind },
    ) { [weak self] table, _, row in
        self?.cell(in: table, row: row)
    }

    init(projectName: String, definitionID: UUID) {
        self.projectName = projectName
        self.definitionID = definitionID
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(projectName:definitionID:)")
    }

    deinit {
        refreshTimer?.invalidate()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "工作流"
        navigationItem.backButtonDisplayMode = .minimal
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

    /// 定时运行由会话宿主在后台更新记录：页面可见时定期重读，状态与下次触发时间保持最新。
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
        guard let definition = WorkflowRunner.shared.definitions(for: projectName).first(where: { $0.id == definitionID }) else {
            navigationController?.popViewController(animated: false)
            return
        }
        self.definition = definition
        let runs = WorkflowRunner.shared.runs(for: projectName, workflowID: definitionID)
        for run in runs where run.status.isActive {
            WorkflowRunner.shared.ensureDriving(runID: run.id, projectName: projectName)
        }
        // 有未结束的运行（运行中、等待审批、暂停、中断）时显示它的控制；
        // 否则显示最近一次运行。这样暂停或中断的运行不会被后来的新运行盖住而无法继续或取消。
        let control = runs.first(where: { !$0.status.isTerminal }) ?? runs.first
        latestRun = control

        var sections: [(Section, [Row])] = []
        sections.append((.summary, summaryRows(definition)))
        sections.append((.run, runRows(control)))
        sections.append((.steps, stepRows(definition, run: control)))
        if !runs.isEmpty {
            let rows = runs.prefix(15).map { run -> Row in
                Row(
                    kind: .history(id: run.id),
                    title: WorkflowPresentation.date(run.createdAt),
                    value: WorkflowPresentation.runSummary(run),
                )
            }
            sections.append((.history, Array(rows)))
        }

        dataSource.headerTitle = { section in
            switch section {
            case .summary: return nil
            case .run: return "运行"
            case .steps: return "步骤"
            case .history: return "运行记录"
            }
        }
        dataSource.footerTitle = { section in
            switch section {
            case .summary:
                return nil
            case .run:
                return "审批沿用设置里的权限模式和工具权限策略；需要审批的操作会停下来等你点「去审批」决定，工作流不会替你批准。"
            case .steps:
                return "点步骤可以查看它的提示词、输出与失败原因。失败时运行停在失败的步骤，记录保留。"
            case .history:
                return "保留最近 50 次运行；暂停或中断的运行可以继续，取消或失败的运行保留记录。"
            }
        }
        dataSource.update(sections, reconfigure: true)
    }

    private func summaryRows(_ definition: WorkflowDefinition) -> [Row] {
        var rows: [Row] = []
        let detail = definition.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if !detail.isEmpty {
            rows.append(Row(kind: .detail, title: "说明", value: detail))
        }
        rows.append(Row(kind: .help, title: "怎么用", value: "变量写法、独立会话、审批与运行记录", selectable: true))
        rows.append(Row(
            kind: .schedule,
            title: "定时触发",
            value: WorkflowPresentation.scheduleDetail(
                definition: definition,
                state: WorkflowRunner.shared.scheduleState(workflowID: definition.id, projectName: projectName),
            ),
        ))
        rows.append(Row(
            kind: .inputs,
            title: "输入变量",
            value: WorkflowPresentation.inputsSummary(definition.inputs),
        ))
        rows.append(Row(kind: .edit, title: "编辑工作流", selectable: true))
        rows.append(Row(kind: .delete, title: "删除工作流", destructive: true, selectable: true))
        return rows
    }

    private func runRows(_ run: WorkflowRun?) -> [Row] {
        var rows: [Row] = []
        if let run {
            rows.append(Row(kind: .hint, title: "下一步", value: WorkflowPresentation.nextActionHint(run)))
            rows.append(Row(kind: .run, title: "当前运行", value: WorkflowPresentation.runSummary(run)))
            if let approval = activeApproval(in: run) {
                let tool = approval.tool.isEmpty ? "操作" : approval.tool
                let reason = approval.reason.isEmpty ? "需要你的审批" : approval.reason
                rows.append(Row(
                    kind: .approval(id: approval.id),
                    title: "去审批：\(tool)",
                    value: reason,
                    selectable: true,
                ))
            }
            if run.status.isActive {
                rows.append(Row(
                    kind: .pause,
                    title: "暂停运行",
                    value: "中止当前步骤；继续时重新执行该步骤",
                    selectable: true,
                ))
            }
            if run.status.canResume {
                rows.append(Row(
                    kind: .resume,
                    title: WorkflowPresentation.resumeActionTitle(run),
                    value: "从被打断的步骤重新开始，已完成的步骤不会重做",
                    selectable: true,
                ))
            }
            if !run.status.isTerminal {
                rows.append(Row(kind: .cancel, title: "取消运行", destructive: true, selectable: true))
            }
        }
        if run == nil || run?.status.isTerminal == true {
            rows.append(Row(kind: .start, title: "运行工作流…", selectable: true))
        }
        return rows
    }

    private func stepRows(_ definition: WorkflowDefinition, run: WorkflowRun?) -> [Row] {
        if let run, run.steps.count == definition.steps.count {
            return run.steps.enumerated().map { entry in
                var parts = [WorkflowPresentation.stepStatus(entry.element.status)]
                if let failure = entry.element.failure, !failure.isEmpty {
                    parts.append(failure)
                } else if entry.element.status == .succeeded,
                          let output = entry.element.output, !output.isEmpty
                {
                    parts.append(WorkflowPresentation.truncated(
                        output.replacingOccurrences(of: "\n", with: " "),
                        limit: 80,
                    ))
                }
                return Row(
                    kind: .step(index: entry.offset),
                    title: "\(entry.offset + 1). \(entry.element.title)",
                    value: parts.joined(separator: " · "),
                    selectable: true,
                )
            }
        }
        return definition.steps.enumerated().map { entry in
            Row(
                kind: .step(index: entry.offset),
                title: "\(entry.offset + 1). \(entry.element.title)",
                value: "等待运行",
                selectable: true,
            )
        }
    }

    private func activeApproval(in run: WorkflowRun) -> WorkflowApproval? {
        if let index = run.currentStepIndex, run.steps.indices.contains(index) {
            return run.steps[index].pendingApproval
        }
        return run.steps.compactMap(\.pendingApproval).first
    }

    private func cell(in tableView: UITableView, row: Row) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "workflowDetail")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "workflowDetail")
        var content = UIListContentConfiguration.subtitleCell()
        content.text = row.title
        content.secondaryText = row.value
        content.secondaryTextProperties.color = .secondaryLabel
        if row.destructive {
            content.textProperties.color = .systemRed
        }
        cell.contentConfiguration = content
        switch row.kind {
        case .edit, .approval, .step, .help:
            cell.accessoryType = .disclosureIndicator
        default:
            cell.accessoryType = .none
        }
        cell.selectionStyle = row.selectable ? .default : .none
        return cell
    }

    override func tableView(_: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        dataSource.value(at: indexPath)?.selectable ?? false
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = dataSource.value(at: indexPath), row.selectable else { return }
        switch row.kind {
        case .detail, .inputs, .run, .history, .schedule, .hint:
            break
        case .help:
            WorkflowHelp.present(from: self)
        case .edit:
            guard let definition else { return }
            navigationController?.pushViewController(
                WorkflowEditorController(projectName: projectName, definition: definition),
                animated: true,
            )
        case .delete:
            confirmDelete()
        case .start:
            presentStart()
        case .pause:
            guard let run = latestRun else { return }
            do {
                try WorkflowRunner.shared.pause(runID: run.id, projectName: projectName)
            } catch {
                presentError(error)
            }
            reload()
        case .resume:
            guard let run = latestRun else { return }
            do {
                try WorkflowRunner.shared.resume(runID: run.id, projectName: projectName)
            } catch {
                presentError(error)
            }
            reload()
        case .cancel:
            confirmCancel()
        case let .approval(id):
            presentApproval(id: id)
        case let .step(index):
            presentStep(index: index)
        }
    }

    private func presentError(_ error: Error) {
        let alert = UIAlertController(title: "无法完成", message: error.readableMessage, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .cancel))
        present(alert, animated: true)
    }

    private func confirmDelete() {
        guard let definition else { return }
        let alert = UIAlertController(
            title: "删除工作流？",
            message: "「\(definition.name)」的定义会被删除，已有运行记录保留。",
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "删除", style: .destructive) { [weak self] _ in
            guard let self else { return }
            do {
                try WorkflowRunner.shared.deleteDefinition(definition)
                navigationController?.popViewController(animated: true)
            } catch {
                presentError(error)
            }
        })
        present(alert, animated: true)
    }

    private func confirmCancel() {
        guard let run = latestRun else { return }
        let alert = UIAlertController(
            title: "取消这次运行？",
            message: "当前步骤会被中止，运行记录保留。",
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: "继续运行", style: .cancel))
        alert.addAction(UIAlertAction(title: "取消运行", style: .destructive) { [weak self] _ in
            guard let self else { return }
            do {
                try WorkflowRunner.shared.cancel(runID: run.id, projectName: projectName)
            } catch {
                presentError(error)
            }
            reload()
        })
        present(alert, animated: true)
    }

    private func presentStart() {
        guard let definition else { return }
        guard !definition.inputs.isEmpty else {
            startRun(definition: definition, inputs: [:])
            return
        }
        let alert = UIAlertController(
            title: "运行「\(definition.name)」",
            message: "填写输入变量。默认值留空的变量必须填写。",
            preferredStyle: .alert,
        )
        for input in definition.inputs {
            alert.addTextField { field in
                field.text = input.defaultValue
                field.placeholder = input.displayTitle
                field.accessibilityLabel = input.displayTitle
                field.clearButtonMode = .whileEditing
            }
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "运行", style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            var inputs: [String: String] = [:]
            let fields = alert?.textFields ?? []
            for (index, input) in definition.inputs.enumerated() {
                inputs[input.name] = index < fields.count ? fields[index].text ?? "" : ""
            }
            startRun(definition: definition, inputs: inputs)
        })
        present(alert, animated: true)
    }

    private func startRun(definition: WorkflowDefinition, inputs: [String: String]) {
        do {
            _ = try WorkflowRunner.shared.start(definition: definition, inputs: inputs)
        } catch {
            presentError(error)
        }
        reload()
    }

    private func presentApproval(id: String) {
        guard let run = latestRun, let approval = activeApproval(in: run), approval.id == id else { return }
        let tool = approval.tool.isEmpty ? "操作" : approval.tool
        var lines: [String] = []
        if !approval.reason.isEmpty { lines.append(approval.reason) }
        if !approval.arguments.isEmpty {
            lines.append("参数：" + WorkflowPresentation.truncated(approval.arguments, limit: 1500))
        }
        if approval.runsAsRoot {
            lines.append("该命令以 root 运行。批准前需要通过设备所有者验证（面容、触控 ID 或密码）。")
        }
        if approval.isQuestion {
            lines.append("这是智能体的提问或运行模式切换，工作流页面暂不支持回答，只能拒绝。")
        }
        let alert = UIAlertController(
            title: "需要你的审批：\(tool)",
            message: lines.joined(separator: "\n\n"),
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: "稍后处理", style: .cancel))
        alert.addAction(UIAlertAction(title: "拒绝这次操作", style: .destructive) { [weak self] _ in
            self?.decide(approval: approval, decision: .deny, note: "工作流中拒绝")
        })
        if !approval.isQuestion {
            alert.addAction(UIAlertAction(title: "批准这次操作", style: .default) { [weak self] _ in
                self?.approve(approval)
            })
        }
        present(alert, animated: true)
    }

    private func approve(_ approval: WorkflowApproval) {
        if approval.runsAsRoot {
            Task { [weak self] in
                let confirmed = await DeviceOwnerCheck.confirm(reason: "批准以 root 运行的命令。")
                guard let self else { return }
                guard confirmed else {
                    presentError(WorkflowApprovalError.ownerCheckFailed)
                    return
                }
                decide(approval: approval, decision: .approve, ownerVerified: true)
            }
        } else {
            decide(approval: approval, decision: .approve)
        }
    }

    private func decide(
        approval: WorkflowApproval,
        decision: ApprovalDecision,
        ownerVerified: Bool? = nil,
        note: String? = nil,
    ) {
        guard let run = latestRun else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await WorkflowRunner.shared.approve(
                    runID: run.id,
                    projectName: projectName,
                    approvalID: approval.id,
                    decision: decision,
                    ownerVerified: ownerVerified,
                    note: note,
                )
            } catch {
                presentError(error)
            }
            reload()
        }
    }

    private func presentStep(index: Int) {
        guard let definition, definition.steps.indices.contains(index) else { return }
        let step = definition.steps[index]
        var lines: [String] = []
        if let run = latestRun, run.steps.indices.contains(index) {
            let stepRun = run.steps[index]
            lines.append("状态：\(WorkflowPresentation.stepStatus(stepRun.status))")
            if let prompt = stepRun.prompt, !prompt.isEmpty {
                lines.append("提示词：\n" + WorkflowPresentation.truncated(prompt, limit: 1200))
            }
            if let output = stepRun.output, !output.isEmpty {
                lines.append("输出：\n" + WorkflowPresentation.truncated(output, limit: 2000))
            }
            if let failure = stepRun.failure, !failure.isEmpty {
                lines.append("失败原因：\n" + WorkflowPresentation.truncated(failure, limit: 1200))
            }
        } else {
            lines.append("提示词：\n" + WorkflowPresentation.truncated(step.prompt, limit: 1200))
        }
        if let condition = step.condition {
            lines.append("执行条件：" + WorkflowPresentation.conditionSummary(condition))
        }
        let alert = UIAlertController(
            title: "第 \(index + 1) 步：\(step.title)",
            message: lines.joined(separator: "\n\n"),
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: "好", style: .cancel))
        present(alert, animated: true)
    }
}
