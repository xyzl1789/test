import ApelinCore
import SPIndicator
import UIKit

/// 新建或编辑一个本地工作流定义：名称、说明、输入变量与有序步骤。
/// 保存时由 `WorkflowEngine.validate` 与项目作用域的存储校验，无效定义不会落盘。
final class WorkflowEditorController: TableController {
    private enum Section: Hashable {
        case basic
        case inputs
        case steps
    }

    private enum RowKind: Hashable {
        case help
        case name
        case detail
        case schedule
        case input(index: Int)
        case addInput
        case step(index: Int)
        case addStep
    }

    private struct Row: Hashable {
        let kind: RowKind
        let title: String
        let value: String?
        let selectable: Bool
    }

    private let projectName: String
    private var draft: WorkflowDefinition
    private let isNew: Bool

    private lazy var dataSource = TableDataSource<Section, RowKind, Row>(
        tableView: tableView,
        identifier: { $0.kind },
    ) { [weak self] table, _, row in
        self?.cell(in: table, row: row)
    }

    init(projectName: String, definition: WorkflowDefinition?) {
        self.projectName = projectName
        if let definition {
            draft = definition
            isNew = false
        } else {
            draft = WorkflowDefinition(projectName: projectName, name: "", detail: "", inputs: [], steps: [])
            isNew = true
        }
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(projectName:definition:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = isNew ? "新建工作流" : "编辑工作流"
        navigationItem.backButtonDisplayMode = .minimal
        let save = UIBarButtonItem(title: "保存", primaryAction: UIAction { [weak self] _ in self?.save() })
        save.style = .done
        navigationItem.rightBarButtonItem = save
        reload()
    }

    private func reload() {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let basicRows: [Row] = [
            Row(kind: .help, title: "怎么用", value: "变量写法、独立会话、审批与运行记录", selectable: true),
            Row(kind: .name, title: "名称", value: name.isEmpty ? "未填写" : name, selectable: true),
            Row(kind: .detail, title: "说明", value: draft.detail.isEmpty ? "未填写" : draft.detail, selectable: true),
            Row(kind: .schedule, title: "定时触发", value: WorkflowPresentation.scheduleTitle(draft.schedule), selectable: true),
        ]
        var inputRows: [Row] = draft.inputs.enumerated().map { entry in
            let input = entry.element
            let value = input.defaultValue.isEmpty ? "默认值：无（启动时必填）" : "默认值：\(input.defaultValue)"
            return Row(
                kind: .input(index: entry.offset),
                title: "\(input.displayTitle)（\(input.name)）",
                value: value,
                selectable: true,
            )
        }
        inputRows.append(Row(kind: .addInput, title: "添加变量", value: nil, selectable: true))
        var stepRows: [Row] = draft.steps.enumerated().map { entry in
            let step = entry.element
            var parts = [WorkflowPresentation.truncated(
                step.prompt.replacingOccurrences(of: "\n", with: " "),
                limit: 60,
            )]
            if let condition = step.condition {
                parts.append("条件：" + WorkflowPresentation.conditionSummary(condition))
            }
            return Row(
                kind: .step(index: entry.offset),
                title: "\(entry.offset + 1). \(step.title)",
                value: parts.joined(separator: " · "),
                selectable: true,
            )
        }
        stepRows.append(Row(kind: .addStep, title: "添加步骤", value: nil, selectable: true))

        dataSource.headerTitle = { section in
            switch section {
            case .basic: return "基本信息"
            case .inputs: return "输入变量"
            case .steps: return "步骤"
            }
        }
        dataSource.footerTitle = { section in
            switch section {
            case .basic:
                return "提示词写你希望这一步做什么，越具体越好；没填变量就别写 {{}}。定时触发的运行与手动运行使用相同的权限模式和工具权限策略。"
            case .inputs:
                return "变量在启动运行前填写，在步骤提示词里用 {{变量名}} 引用。默认值留空的变量启动时必须填写；没有变量也可以不添加。"
            case .steps:
                return "每个步骤是一次独立的智能体会话，按顺序执行。上一步的结果用 {{previous}} 引用，第 N 步的结果用 {{step1}}、{{step2}}… 引用；需要审批的操作会停下来等你批准。"
            }
        }
        dataSource.update([(.basic, basicRows), (.inputs, inputRows), (.steps, stepRows)], reconfigure: true)
    }

    private func cell(in tableView: UITableView, row: Row) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "workflowEditor")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "workflowEditor")
        var content = UIListContentConfiguration.subtitleCell()
        content.text = row.title
        content.secondaryText = row.value
        content.secondaryTextProperties.color = .secondaryLabel
        cell.contentConfiguration = content
        switch row.kind {
        case .input, .step, .help, .schedule:
            cell.accessoryType = .disclosureIndicator
        default:
            cell.accessoryType = .none
        }
        cell.selectionStyle = row.selectable ? .default : .none
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = dataSource.value(at: indexPath) else { return }
        switch row.kind {
        case .help:
            WorkflowHelp.present(from: self)
        case .name:
            editName()
        case .detail:
            editDetail()
        case .schedule:
            editSchedule()
        case let .input(index):
            editInput(index: index)
        case .addInput:
            editInput(index: nil)
        case let .step(index):
            presentStepMenu(index: index)
        case .addStep:
            addStep()
        }
    }

    private func editSchedule() {
        let editor = WorkflowScheduleEditorController(schedule: draft.schedule) { [weak self] schedule in
            guard let self else { return }
            draft.schedule = schedule
            reload()
        }
        navigationController?.pushViewController(editor, animated: true)
    }

    private func editName() {
        let alert = UIAlertController(title: "工作流名称", message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.text = self.draft.name
            field.placeholder = "名称"
            field.accessibilityLabel = "工作流名称"
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "确定", style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            draft.name = alert?.textFields?.first?.text ?? ""
            reload()
        })
        present(alert, animated: true)
    }

    private func editDetail() {
        let alert = UIAlertController(title: "工作流说明", message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.text = self.draft.detail
            field.placeholder = "这个工作流做什么（可选）"
            field.accessibilityLabel = "工作流说明"
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "确定", style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            draft.detail = alert?.textFields?.first?.text ?? ""
            reload()
        })
        present(alert, animated: true)
    }

    private func editInput(index: Int?) {
        let existing = index.flatMap { value -> WorkflowInput? in
            draft.inputs.indices.contains(value) ? draft.inputs[value] : nil
        }
        let alert = UIAlertController(
            title: existing == nil ? "添加变量" : "编辑变量",
            message: "变量在步骤提示词里用 {{变量名}} 引用。变量名不能含空格、花括号或斜杠，不能是 previous 或 step1、step2…。没有变量时不要添加，也不要在提示词里写 {{}}。",
            preferredStyle: .alert,
        )
        alert.addTextField { field in
            field.text = existing?.name ?? ""
            field.placeholder = "变量名，例如 topic"
            field.accessibilityLabel = "变量名"
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.clearButtonMode = .whileEditing
        }
        alert.addTextField { field in
            field.text = existing?.title ?? ""
            field.placeholder = "显示标题（可选）"
            field.accessibilityLabel = "显示标题"
            field.clearButtonMode = .whileEditing
        }
        alert.addTextField { field in
            field.text = existing?.defaultValue ?? ""
            field.placeholder = "默认值（留空表示每次运行前必填）"
            field.accessibilityLabel = "默认值"
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let index {
            alert.addAction(UIAlertAction(title: "删除", style: .destructive) { [weak self] _ in
                guard let self, draft.inputs.indices.contains(index) else { return }
                draft.inputs.remove(at: index)
                reload()
            })
        }
        alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let fields = alert?.textFields ?? []
            let name = (fields.count > 0 ? fields[0].text ?? "" : "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let title = fields.count > 1 ? fields[1].text ?? "" : ""
            let defaultValue = fields.count > 2 ? fields[2].text ?? "" : ""
            guard WorkflowEngine.isValidInputName(name), !WorkflowEngine.isReservedInputName(name) else {
                presentMessage(
                    "变量名无效",
                    "请换一个变量名：不能为空，不能含空格、花括号或斜杠，也不能是 previous、step1、step2…。例如用 topic。",
                )
                return
            }
            let duplicate = draft.inputs.enumerated().contains { entry in
                entry.offset != index && entry.element.name == name
            }
            guard !duplicate else {
                presentMessage("变量名重复", "已经有名为「\(name)」的变量了；请换一个名字，或直接编辑原来的变量。")
                return
            }
            let input = WorkflowInput(
                name: name,
                title: title,
                defaultValue: defaultValue,
                isRequired: defaultValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            )
            if let index, draft.inputs.indices.contains(index) {
                draft.inputs[index] = input
            } else {
                draft.inputs.append(input)
            }
            reload()
        })
        present(alert, animated: true)
    }

    private func presentMessage(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .cancel))
        present(alert, animated: true)
    }

    private func presentStepMenu(index: Int) {
        guard draft.steps.indices.contains(index) else { return }
        let step = draft.steps[index]
        let sheet = UIAlertController(
            title: "第 \(index + 1) 步：\(step.title)",
            message: nil,
            preferredStyle: .actionSheet,
        )
        sheet.addAction(UIAlertAction(title: "编辑步骤", style: .default) { [weak self] _ in
            self?.editStep(index: index)
        })
        if index > 0 {
            sheet.addAction(UIAlertAction(title: "上移", style: .default) { [weak self] _ in
                guard let self, draft.steps.indices.contains(index) else { return }
                draft.steps.swapAt(index, index - 1)
                reload()
            })
        }
        if index + 1 < draft.steps.count {
            sheet.addAction(UIAlertAction(title: "下移", style: .default) { [weak self] _ in
                guard let self, draft.steps.indices.contains(index + 1) else { return }
                draft.steps.swapAt(index, index + 1)
                reload()
            })
        }
        sheet.addAction(UIAlertAction(title: "删除步骤", style: .destructive) { [weak self] _ in
            guard let self, draft.steps.indices.contains(index) else { return }
            draft.steps.remove(at: index)
            reload()
        })
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        present(sheet, animated: true)
    }

    private func editStep(index: Int) {
        guard draft.steps.indices.contains(index) else { return }
        let editor = WorkflowStepEditorController(step: draft.steps[index]) { [weak self] updated in
            guard let self, draft.steps.indices.contains(index) else { return }
            draft.steps[index] = updated
            reload()
        }
        navigationController?.pushViewController(editor, animated: true)
    }

    private func addStep() {
        let editor = WorkflowStepEditorController(step: WorkflowStep(title: "", prompt: "")) { [weak self] step in
            guard let self else { return }
            draft.steps.append(step)
            reload()
        }
        navigationController?.pushViewController(editor, animated: true)
    }

    @objc private dynamic func save() {
        view.endEditing(true)
        var candidate = draft
        candidate.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        candidate.updatedAt = Date()
        if isNew { candidate.createdAt = candidate.updatedAt }
        do {
            try WorkflowRunner.shared.saveDefinition(candidate)
        } catch {
            presentMessage("无法保存", "\(error.readableMessage)\n\n请按提示补全名称、步骤和提示词后再保存。")
            return
        }
        draft = candidate
        SPIndicator.present(title: "已保存", preset: .done, haptic: .success)
        if let navigation = navigationController {
            navigation.popViewController(animated: true)
        } else {
            dismiss(animated: true)
        }
    }
}

/// 编辑一个步骤：标题、提示词与可选执行条件。保存后把步骤交回定义编辑页。
final class WorkflowStepEditorController: UIViewController, UITextFieldDelegate, UITextViewDelegate {
    private static let operators: [WorkflowStepCondition.Operator] = [.contains, .notContains, .equals, .notEquals]

    private var step: WorkflowStep
    private let onSave: (WorkflowStep) -> Void

    private let titleField = UITextField()
    private let promptView = UITextView()
    private let promptPlaceholder = UILabel()
    private let conditionSwitch = UISwitch()
    private let operatorControl = UISegmentedControl(items: ["包含", "不包含", "等于", "不等于"])
    private let conditionField = UITextField()
    private let conditionStack = UIStackView()

    init(step: WorkflowStep, onSave: @escaping (WorkflowStep) -> Void) {
        self.step = step
        self.onSave = onSave
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(step:onSave:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "步骤"
        view.backgroundColor = .systemGroupedBackground
        let done = UIBarButtonItem(title: "完成", primaryAction: UIAction { [weak self] _ in self?.save() })
        done.style = .done
        navigationItem.rightBarButtonItem = done

        let scrollView = UIScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.keyboardDismissMode = .interactive
        view.addSubview(scrollView)
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -16),
        ])

        stack.addArrangedSubview(makeLabel("步骤标题"))
        titleField.text = step.title
        titleField.placeholder = "例如：列出项目文件"
        titleField.borderStyle = .roundedRect
        titleField.clearButtonMode = .whileEditing
        titleField.returnKeyType = .done
        titleField.delegate = self
        titleField.accessibilityLabel = "步骤标题"
        stack.addArrangedSubview(titleField)

        stack.addArrangedSubview(makeLabel("提示词（写你希望这一步做什么）"))
        promptView.text = step.prompt
        promptView.font = .preferredFont(forTextStyle: .body)
        promptView.adjustsFontForContentSizeCategory = true
        promptView.backgroundColor = .secondarySystemGroupedBackground
        promptView.layer.cornerRadius = 12
        promptView.layer.cornerCurve = .continuous
        promptView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        promptView.accessibilityLabel = "步骤提示词"
        promptView.delegate = self
        promptView.heightAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
        promptPlaceholder.text = "例如：列出这个项目里的文件，并用三句话简述每一类文件的作用。"
        promptPlaceholder.font = .preferredFont(forTextStyle: .body)
        promptPlaceholder.adjustsFontForContentSizeCategory = true
        promptPlaceholder.textColor = .placeholderText
        promptPlaceholder.numberOfLines = 0
        promptPlaceholder.isUserInteractionEnabled = false
        promptPlaceholder.isAccessibilityElement = false
        promptPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        promptView.addSubview(promptPlaceholder)
        NSLayoutConstraint.activate([
            promptPlaceholder.topAnchor.constraint(equalTo: promptView.frameLayoutGuide.topAnchor, constant: 12),
            promptPlaceholder.leadingAnchor.constraint(equalTo: promptView.frameLayoutGuide.leadingAnchor, constant: 17),
            promptPlaceholder.trailingAnchor.constraint(equalTo: promptView.frameLayoutGuide.trailingAnchor, constant: -17),
        ])
        promptPlaceholder.isHidden = !step.prompt.isEmpty
        stack.addArrangedSubview(promptView)

        let hint = UILabel()
        hint.font = .preferredFont(forTextStyle: .footnote)
        hint.textColor = .secondaryLabel
        hint.numberOfLines = 0
        hint.text = "写清楚你希望这一步做什么，越具体越好；不用变量就不用写 {{}}。要用变量时写 {{变量名}}，用上一步的结果写 {{previous}}，用第 N 步的结果写 {{step1}}、{{step2}}…。"
        stack.addArrangedSubview(hint)

        let conditionRow = UIStackView()
        conditionRow.axis = .horizontal
        conditionRow.alignment = .center
        conditionRow.spacing = 8
        let conditionLabel = UILabel()
        conditionLabel.text = "仅当条件满足时执行这一步"
        conditionLabel.font = .preferredFont(forTextStyle: .body)
        conditionLabel.numberOfLines = 0
        conditionSwitch.isOn = step.condition != nil
        conditionSwitch.accessibilityLabel = "条件执行"
        conditionSwitch.addAction(UIAction { [weak self] _ in self?.conditionSwitchChanged() }, for: .valueChanged)
        conditionRow.addArrangedSubview(conditionLabel)
        conditionRow.addArrangedSubview(conditionSwitch)
        stack.addArrangedSubview(conditionRow)

        operatorControl.selectedSegmentIndex = 0
        if let condition = step.condition, let index = Self.operators.firstIndex(of: condition.op) {
            operatorControl.selectedSegmentIndex = index
        }
        operatorControl.accessibilityLabel = "条件比较方式"
        conditionField.text = step.condition?.text ?? ""
        conditionField.placeholder = "与上一步输出比较的文本"
        conditionField.borderStyle = .roundedRect
        conditionField.clearButtonMode = .whileEditing
        conditionField.accessibilityLabel = "条件比较文本"

        conditionStack.axis = .vertical
        conditionStack.spacing = 8
        conditionStack.addArrangedSubview(operatorControl)
        conditionStack.addArrangedSubview(conditionField)
        stack.addArrangedSubview(conditionStack)
        conditionStack.isHidden = step.condition == nil
    }

    private func makeLabel(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.textColor = .secondaryLabel
        return label
    }

    private func conditionSwitchChanged() {
        conditionStack.isHidden = !conditionSwitch.isOn
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }

    func textViewDidChange(_ textView: UITextView) {
        promptPlaceholder.isHidden = !textView.text.isEmpty
    }

    @objc private dynamic func save() {
        view.endEditing(true)
        let title = titleField.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else {
            presentMessage("请填写步骤标题，例如「列出项目文件」。")
            return
        }
        let prompt = promptView.text ?? ""
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            presentMessage("请填写提示词：写清楚你希望这一步做什么，例如「列出项目文件并简述」。")
            return
        }
        var condition: WorkflowStepCondition?
        if conditionSwitch.isOn {
            let text = conditionField.text ?? ""
            guard !text.isEmpty else {
                presentMessage("请填写条件比较的文本；如果每一步都要执行，请关闭「仅当条件满足时执行这一步」。")
                return
            }
            let index = operatorControl.selectedSegmentIndex
            let op = Self.operators.indices.contains(index) ? Self.operators[index] : .contains
            condition = WorkflowStepCondition(op: op, text: text)
        }
        var updated = step
        updated.title = title
        updated.prompt = prompt
        updated.condition = condition
        onSave(updated)
        navigationController?.popViewController(animated: true)
    }

    private func presentMessage(_ message: String) {
        let alert = UIAlertController(title: "无法保存步骤", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .cancel))
        present(alert, animated: true)
    }
}
