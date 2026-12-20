import Foundation

/// 工作流的一个输入变量：启动运行前填写，步骤提示词里用 `{{变量名}}` 引用。
public struct WorkflowInput: Codable, Sendable, Hashable {
    public var name: String
    public var title: String
    public var defaultValue: String
    public var isRequired: Bool

    public init(name: String, title: String = "", defaultValue: String = "", isRequired: Bool = false) {
        self.name = name
        self.title = title
        self.defaultValue = defaultValue
        self.isRequired = isRequired
    }

    /// 界面上显示的名字：填了标题用标题，否则用变量名本身。
    public var displayTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? name : title
    }
}

/// 步骤执行前的条件：看紧邻的上一步（最近一个成功的步骤）的输出。
/// 条件不满足时该步骤记为已跳过，继续后面的步骤。
public struct WorkflowStepCondition: Codable, Sendable, Hashable {
    public enum Operator: String, Codable, Sendable, CaseIterable {
        case contains
        case notContains
        case equals
        case notEquals
    }

    public var op: Operator
    public var text: String

    public init(op: Operator, text: String) {
        self.op = op
        self.text = text
    }

    public func passes(output: String?) -> Bool {
        let value = output ?? ""
        switch op {
        case .contains:
            return value.contains(text)
        case .notContains:
            return !value.contains(text)
        case .equals:
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
                == text.trimmingCharacters(in: .whitespacesAndNewlines)
        case .notEquals:
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
                != text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

/// 一个步骤：一次独立的智能体会话，提示词可以引用输入变量与前面步骤的输出。
public struct WorkflowStep: Codable, Sendable, Hashable {
    public var id: UUID
    public var title: String
    public var prompt: String
    public var condition: WorkflowStepCondition?

    public init(
        id: UUID = UUID(),
        title: String,
        prompt: String,
        condition: WorkflowStepCondition? = nil,
    ) {
        self.id = id
        self.title = title
        self.prompt = prompt
        self.condition = condition
    }
}

/// 一个项目本地保存的工作流定义。`projectName` 是项目文件夹名，也是持久化作用域：
/// 一个项目的工作流定义和运行记录只能由这个项目的存储读写。
public struct WorkflowDefinition: Codable, Sendable, Hashable {
    public static let currentVersion = 1

    public var version: Int
    public var id: UUID
    public var projectName: String
    public var name: String
    public var detail: String
    public var inputs: [WorkflowInput]
    public var steps: [WorkflowStep]
    /// 可选的定时触发；旧定义没有这个字段时解码为 nil，保持未开启定时。
    public var schedule: WorkflowSchedule?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        projectName: String,
        name: String,
        detail: String = "",
        inputs: [WorkflowInput] = [],
        steps: [WorkflowStep] = [],
        schedule: WorkflowSchedule? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        version: Int = WorkflowDefinition.currentVersion,
    ) {
        self.version = version
        self.id = id
        self.projectName = projectName
        self.name = name
        self.detail = detail
        self.inputs = inputs
        self.steps = steps
        self.schedule = schedule
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum WorkflowRunStatus: String, Codable, Sendable {
    /// 正在逐步执行。
    case running
    /// 某一步正在等用户审批。
    case waitingForApproval
    /// 用户暂停；当前步骤已中止，继续时重新执行该步骤。
    case paused
    /// 应用或会话中断；记录保留，继续时从被打断的步骤重新执行。
    case interrupted
    case succeeded
    case failed
    case cancelled
    /// 定时触发到点时被跳过（已有未结束的运行、缺少必填变量等），不作为运行执行。
    case skipped

    public var isActive: Bool {
        self == .running || self == .waitingForApproval
    }

    public var isTerminal: Bool {
        self == .succeeded || self == .failed || self == .cancelled || self == .skipped
    }

    public var canResume: Bool {
        self == .paused || self == .interrupted
    }
}

public enum WorkflowStepStatus: String, Codable, Sendable {
    case pending
    case running
    case waitingForApproval
    case succeeded
    case failed
    case skipped
    case cancelled

    public var isActive: Bool {
        self == .running || self == .waitingForApproval
    }
}

/// 步骤里一次等待用户决定的审批。只作展示与恢复时识别，不是授权凭据：
/// 真正的决定仍由用户通过现有 `agentApprove` 发给会话宿主。
public struct WorkflowApproval: Codable, Sendable, Hashable {
    public var id: String
    public var tool: String
    public var reason: String
    public var arguments: String
    public var runsAsRoot: Bool
    public var isQuestion: Bool

    public init(
        id: String,
        tool: String,
        reason: String,
        arguments: String,
        runsAsRoot: Bool = false,
        isQuestion: Bool = false,
    ) {
        self.id = id
        self.tool = tool
        self.reason = reason
        self.arguments = arguments
        self.runsAsRoot = runsAsRoot
        self.isQuestion = isQuestion
    }
}

public struct WorkflowStepRun: Codable, Sendable, Hashable {
    public var stepID: UUID
    public var title: String
    public var status: WorkflowStepStatus
    /// 本步实际发出的提示词（已替换变量）。
    public var prompt: String?
    public var output: String?
    public var failure: String?
    public var agentSessionID: String?
    public var taskID: String?
    /// 已读到的事件序号；重启后从它继续跟随会话任务。
    public var lastSeq: UInt64
    public var pendingApproval: WorkflowApproval?
    public var startedAt: Date?
    public var finishedAt: Date?

    public init(stepID: UUID, title: String, status: WorkflowStepStatus = .pending) {
        self.stepID = stepID
        self.title = title
        self.status = status
        lastSeq = 0
    }
}

/// 一次运行的触发来源。
public enum WorkflowRunTrigger: String, Codable, Hashable, Sendable {
    case manual
    case schedule
}

/// 一次运行的完整记录，每一步的状态与输出都在里面，可跨重启继续。
public struct WorkflowRun: Codable, Sendable, Hashable {
    public static let currentVersion = 1

    public var version: Int
    public var id: UUID
    public var workflowID: UUID
    public var workflowName: String
    public var projectName: String
    public var inputs: [String: String]
    public var steps: [WorkflowStepRun]
    public var status: WorkflowRunStatus
    public var currentStepIndex: Int?
    public var failureStepIndex: Int?
    public var failureMessage: String?
    /// 触发来源；旧运行记录没有此字段时为 nil，按手动触发读取。
    public var trigger: WorkflowRunTrigger?
    /// 定时触发时本次对应的计划时间点。
    public var scheduledFor: Date?
    /// 被合并/跳过、没有单独补跑的计划时间点数量。
    public var coalescedOccurrences: Int?
    /// 定时触发的说明（例如错过合并、因已有运行而跳过）。
    public var triggerNote: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var finishedAt: Date?

    public init(
        id: UUID = UUID(),
        workflowID: UUID,
        workflowName: String,
        projectName: String,
        inputs: [String: String] = [:],
        steps: [WorkflowStepRun],
        status: WorkflowRunStatus = .running,
        currentStepIndex: Int? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        version: Int = WorkflowRun.currentVersion,
        trigger: WorkflowRunTrigger = .manual,
        scheduledFor: Date? = nil,
        coalescedOccurrences: Int = 0,
        triggerNote: String? = nil,
    ) {
        self.version = version
        self.id = id
        self.workflowID = workflowID
        self.workflowName = workflowName
        self.projectName = projectName
        self.inputs = inputs
        self.steps = steps
        self.status = status
        self.currentStepIndex = currentStepIndex
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.trigger = trigger
        self.scheduledFor = scheduledFor
        self.coalescedOccurrences = coalescedOccurrences == 0 ? nil : coalescedOccurrences
        self.triggerNote = triggerNote
    }

    /// 旧记录没有 `trigger` 字段时按手动触发处理。
    public var effectiveTrigger: WorkflowRunTrigger {
        trigger ?? .manual
    }
}

public enum WorkflowValidationError: Error, Equatable, LocalizedError, Sendable {
    case unsupportedVersion(Int)
    case invalidProjectName
    case emptyName
    case nameTooLong
    case detailTooLong
    case tooManyInputs
    case invalidInputName(String)
    case reservedInputName(String)
    case duplicateInput(String)
    case defaultValueTooLong(String)
    case noSteps
    case tooManySteps
    case duplicateStep(Int)
    case emptyStepTitle(Int)
    case stepTitleTooLong(Int)
    case emptyStepPrompt(Int)
    case promptTooLong(Int)
    case emptyCondition(Int)
    case invalidSchedule(String)
    case missingInput(String)
    case runMismatch(String)
    case invalidState

    public var errorDescription: String? {
        switch self {
        case let .unsupportedVersion(version):
            return "工作流版本 \(version) 不受支持。"
        case .invalidProjectName:
            return "项目名无效，工作流无法绑定到项目。"
        case .emptyName:
            return "请填写工作流名称。"
        case .nameTooLong:
            return "工作流名称不能超过 \(WorkflowEngine.maximumNameCharacters) 个字符。"
        case .detailTooLong:
            return "工作流说明不能超过 \(WorkflowEngine.maximumDetailCharacters) 个字符。"
        case .tooManyInputs:
            return "输入变量最多 \(WorkflowEngine.maximumInputs) 个。"
        case let .invalidInputName(name):
            return "变量名「\(name)」无效：不能为空，不能含空格、花括号或斜杠，最多 \(WorkflowEngine.maximumInputNameCharacters) 个字符。"
        case let .reservedInputName(name):
            return "变量名「\(name)」是保留名：previous 和 step1、step2… 用于引用步骤输出。"
        case let .duplicateInput(name):
            return "变量名「\(name)」重复了。"
        case let .defaultValueTooLong(name):
            return "变量「\(name)」的默认值太长。"
        case .noSteps:
            return "工作流至少需要一个步骤。"
        case .tooManySteps:
            return "工作流最多 \(WorkflowEngine.maximumSteps) 个步骤。"
        case let .duplicateStep(number):
            return "第 \(number) 个步骤的标识与其他步骤重复。"
        case let .emptyStepTitle(number):
            return "请填写第 \(number) 个步骤的标题。"
        case let .stepTitleTooLong(number):
            return "第 \(number) 个步骤的标题不能超过 \(WorkflowEngine.maximumNameCharacters) 个字符。"
        case let .emptyStepPrompt(number):
            return "请填写第 \(number) 个步骤的提示词。"
        case let .promptTooLong(number):
            return "第 \(number) 个步骤的提示词不能超过 \(WorkflowEngine.maximumPromptCharacters) 个字符。"
        case let .emptyCondition(number):
            return "第 \(number) 个步骤的条件内容为空；不需要条件请关闭条件。"
        case let .invalidSchedule(reason):
            return "定时触发设置无效：\(reason)"
        case let .missingInput(title):
            return "请填写必填变量「\(title)」。"
        case let .runMismatch(reason):
            return "运行记录与工作流定义不匹配：\(reason)"
        case .invalidState:
            return "当前运行状态不允许这个操作。"
        }
    }
}

/// 引擎下一步要做的事：执行某一步（提示词已替换变量），或者没有待执行的步骤了。
public enum WorkflowAction: Equatable, Sendable {
    case run(stepIndex: Int, prompt: String)
    case complete
}

/// 纯状态机：所有状态变化都只依赖传入的 `WorkflowRun`、`WorkflowDefinition` 与时间，
/// 不读文件、不联网，便于单元测试与跨重启恢复。真正调用智能体和审批由应用侧运行器完成。
public enum WorkflowEngine {
    public static let maximumSteps = 20
    public static let maximumInputs = 20
    public static let maximumPromptCharacters = 8000
    public static let maximumNameCharacters = 80
    public static let maximumDetailCharacters = 2000
    public static let maximumInputNameCharacters = 32
    public static let maximumDefaultValueCharacters = 4000

    // MARK: 校验

    public static func isValidInputName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= maximumInputNameCharacters else { return false }
        guard name == name.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        for scalar in name.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { return false }
            if scalar == "{" || scalar == "}" || scalar == "/" || scalar == "\\" { return false }
            if scalar.properties.generalCategory == .control { return false }
        }
        return true
    }

    /// `previous` 与 `step1`、`step2`… 留给模板引用步骤输出，不能当输入变量名。
    public static func isReservedInputName(_ name: String) -> Bool {
        if name == "previous" { return true }
        let suffix = name.dropFirst(4)
        guard name.hasPrefix("step"), !suffix.isEmpty, let number = Int(suffix), number >= 1 else { return false }
        return String(number) == String(suffix)
    }

    public static func validate(_ definition: WorkflowDefinition) throws {
        guard definition.version == WorkflowDefinition.currentVersion else {
            throw WorkflowValidationError.unsupportedVersion(definition.version)
        }
        guard ProjectName.validate(definition.projectName) == nil else {
            throw WorkflowValidationError.invalidProjectName
        }
        let name = definition.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw WorkflowValidationError.emptyName }
        guard name.count <= maximumNameCharacters else { throw WorkflowValidationError.nameTooLong }
        guard definition.detail.count <= maximumDetailCharacters else { throw WorkflowValidationError.detailTooLong }
        guard definition.inputs.count <= maximumInputs else { throw WorkflowValidationError.tooManyInputs }
        var inputNames = Set<String>()
        for input in definition.inputs {
            guard isValidInputName(input.name) else { throw WorkflowValidationError.invalidInputName(input.name) }
            guard !isReservedInputName(input.name) else { throw WorkflowValidationError.reservedInputName(input.name) }
            guard inputNames.insert(input.name).inserted else { throw WorkflowValidationError.duplicateInput(input.name) }
            guard input.defaultValue.count <= maximumDefaultValueCharacters else {
                throw WorkflowValidationError.defaultValueTooLong(input.name)
            }
        }
        guard !definition.steps.isEmpty else { throw WorkflowValidationError.noSteps }
        guard definition.steps.count <= maximumSteps else { throw WorkflowValidationError.tooManySteps }
        var stepIDs = Set<UUID>()
        for (index, step) in definition.steps.enumerated() {
            let number = index + 1
            guard stepIDs.insert(step.id).inserted else { throw WorkflowValidationError.duplicateStep(number) }
            let title = step.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { throw WorkflowValidationError.emptyStepTitle(number) }
            guard title.count <= maximumNameCharacters else { throw WorkflowValidationError.stepTitleTooLong(number) }
            guard !step.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw WorkflowValidationError.emptyStepPrompt(number)
            }
            guard step.prompt.count <= maximumPromptCharacters else { throw WorkflowValidationError.promptTooLong(number) }
            if let condition = step.condition, condition.text.isEmpty {
                throw WorkflowValidationError.emptyCondition(number)
            }
        }
        if let schedule = definition.schedule, let reason = schedule.validationError() {
            throw WorkflowValidationError.invalidSchedule(reason)
        }
    }

    /// 运行记录必须属于这份定义：同一工作流、同一项目、同样的步骤标识与顺序。
    public static func validatePair(_ run: WorkflowRun, _ definition: WorkflowDefinition) throws {
        guard run.version == WorkflowRun.currentVersion else {
            throw WorkflowValidationError.unsupportedVersion(run.version)
        }
        guard run.workflowID == definition.id else {
            throw WorkflowValidationError.runMismatch("不是这份工作流的运行记录")
        }
        guard run.projectName == definition.projectName else {
            throw WorkflowValidationError.runMismatch("项目不一致")
        }
        guard run.steps.count == definition.steps.count else {
            throw WorkflowValidationError.runMismatch("步骤数量已改变")
        }
        for (stepRun, step) in zip(run.steps, definition.steps) where stepRun.stepID != step.id {
            throw WorkflowValidationError.runMismatch("步骤标识已改变")
        }
        guard run.currentStepIndex.map({ run.steps.indices.contains($0) }) ?? true else {
            throw WorkflowValidationError.runMismatch("当前步骤超出范围")
        }
    }

    // MARK: 模板

    /// 替换 `{{变量名}}`、`{{previous}}`（最近一个成功步骤的输出）与 `{{step1}}`、`{{step2}}`…（第 N 步输出）。
    /// 不认识的占位符原样保留，不做递归展开。
    public static func render(
        _ template: String,
        inputs: [String: String],
        previous: String?,
        stepOutputs: [String?],
    ) -> String {
        let characters = Array(template)
        var result = ""
        var index = 0
        while index < characters.count {
            if characters[index] == "{", index + 1 < characters.count, characters[index + 1] == "{" {
                var cursor = index + 2
                var close: Int?
                while cursor + 1 < characters.count {
                    if characters[cursor] == "}" && characters[cursor + 1] == "}" {
                        close = cursor
                        break
                    }
                    if characters[cursor] == "{" { break }
                    cursor += 1
                }
                if let close {
                    let raw = String(characters[(index + 2)..<close])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if let value = replacement(raw, inputs: inputs, previous: previous, stepOutputs: stepOutputs) {
                        result += value
                        index = close + 2
                        continue
                    }
                }
            }
            result.append(characters[index])
            index += 1
        }
        return result
    }

    private static func replacement(
        _ name: String,
        inputs: [String: String],
        previous: String?,
        stepOutputs: [String?],
    ) -> String? {
        guard !name.isEmpty, !name.contains("{"), !name.contains("}") else { return nil }
        if let value = inputs[name] { return value }
        if name == "previous" { return previous ?? "" }
        guard name.hasPrefix("step") else { return nil }
        let suffix = name.dropFirst(4)
        guard !suffix.isEmpty, let number = Int(suffix), number >= 1,
              String(number) == String(suffix), number <= stepOutputs.count
        else { return nil }
        return stepOutputs[number - 1] ?? ""
    }

    /// 第 `index` 步之前最近一个成功步骤的输出。
    public static func previousOutput(in run: WorkflowRun, before index: Int) -> String? {
        var cursor = min(index, run.steps.count) - 1
        while cursor >= 0 {
            let step = run.steps[cursor]
            if step.status == .succeeded, let output = step.output { return output }
            cursor -= 1
        }
        return nil
    }

    // MARK: 状态变化

    /// 新建一次运行。必填变量为空时抛出 `missingInput`；未提供的可选变量取默认值。
    public static func start(
        definition: WorkflowDefinition,
        inputs: [String: String],
        id: UUID = UUID(),
        now: Date = Date(),
        trigger: WorkflowRunTrigger = .manual,
        scheduledFor: Date? = nil,
        coalescedOccurrences: Int = 0,
        triggerNote: String? = nil,
    ) throws -> WorkflowRun {
        try validate(definition)
        var values: [String: String] = [:]
        for input in definition.inputs {
            let value = inputs[input.name] ?? input.defaultValue
            if input.isRequired, value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw WorkflowValidationError.missingInput(input.displayTitle)
            }
            values[input.name] = value
        }
        let steps = definition.steps.map { WorkflowStepRun(stepID: $0.id, title: $0.title) }
        return WorkflowRun(
            id: id,
            workflowID: definition.id,
            workflowName: definition.name,
            projectName: definition.projectName,
            inputs: values,
            steps: steps,
            status: .running,
            createdAt: now,
            updatedAt: now,
            trigger: trigger,
            scheduledFor: scheduledFor,
            coalescedOccurrences: coalescedOccurrences,
            triggerNote: triggerNote,
        )
    }

    /// 记录一次被跳过的定时触发：不执行任何步骤，只保留这条记录说明原因。
    public static func skippedRun(
        definition: WorkflowDefinition,
        reason: String,
        id: UUID = UUID(),
        now: Date = Date(),
        scheduledFor: Date? = nil,
        coalescedOccurrences: Int = 0,
        triggerNote: String? = nil,
    ) -> WorkflowRun {
        let steps = definition.steps.map { WorkflowStepRun(stepID: $0.id, title: $0.title) }
        let note = [reason, triggerNote].compactMap(\.self)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "；")
        return WorkflowRun(
            id: id,
            workflowID: definition.id,
            workflowName: definition.name,
            projectName: definition.projectName,
            inputs: [:],
            steps: steps,
            status: .skipped,
            createdAt: now,
            updatedAt: now,
            trigger: .schedule,
            scheduledFor: scheduledFor,
            coalescedOccurrences: coalescedOccurrences,
            triggerNote: note.isEmpty ? nil : note,
        )
    }

    /// 找下一个待执行步骤：条件不满足的记为跳过；都做完了把运行记为成功。
    /// 运行不在 `running` 状态时什么都不改，返回 `.complete`。
    public static func nextAction(
        run: inout WorkflowRun,
        definition: WorkflowDefinition,
        now: Date = Date(),
    ) throws -> WorkflowAction {
        try validatePair(run, definition)
        guard run.status == .running else { return .complete }
        while true {
            guard let index = run.steps.firstIndex(where: { $0.status == .pending }) else {
                run.status = .succeeded
                run.currentStepIndex = nil
                run.failureStepIndex = nil
                run.failureMessage = nil
                run.finishedAt = now
                run.updatedAt = now
                return .complete
            }
            let step = definition.steps[index]
            let previous = previousOutput(in: run, before: index)
            if let condition = step.condition, !condition.passes(output: previous) {
                run.steps[index].status = .skipped
                run.steps[index].output = nil
                run.steps[index].failure = nil
                run.steps[index].pendingApproval = nil
                run.steps[index].agentSessionID = nil
                run.steps[index].taskID = nil
                run.steps[index].lastSeq = 0
                if run.steps[index].startedAt == nil { run.steps[index].startedAt = now }
                run.steps[index].finishedAt = now
                run.updatedAt = now
                continue
            }
            let prompt = render(
                step.prompt,
                inputs: run.inputs,
                previous: previous,
                stepOutputs: run.steps.map(\.output),
            )
            run.steps[index].status = .running
            run.steps[index].prompt = prompt
            run.steps[index].output = nil
            run.steps[index].failure = nil
            run.steps[index].pendingApproval = nil
            run.steps[index].agentSessionID = nil
            run.steps[index].taskID = nil
            run.steps[index].lastSeq = 0
            run.steps[index].startedAt = now
            run.steps[index].finishedAt = nil
            run.currentStepIndex = index
            run.updatedAt = now
            return .run(stepIndex: index, prompt: prompt)
        }
    }

    /// 记录当前步骤打开的会话与任务，供审批与重启后重新跟随。
    @discardableResult
    public static func attachSession(
        run: inout WorkflowRun,
        index: Int,
        sessionID: String,
        taskID: String,
        now: Date = Date(),
    ) -> Bool {
        guard run.steps.indices.contains(index), run.currentStepIndex == index,
              run.steps[index].status.isActive,
              run.status.isActive
        else { return false }
        run.steps[index].agentSessionID = sessionID
        run.steps[index].taskID = taskID
        run.steps[index].lastSeq = 0
        run.updatedAt = now
        return true
    }

    /// 记下已读到的事件序号，重启后从它继续。
    @discardableResult
    public static func recordSeq(
        run: inout WorkflowRun,
        index: Int,
        seq: UInt64,
        now: Date = Date(),
    ) -> Bool {
        guard run.steps.indices.contains(index), run.currentStepIndex == index,
              run.steps[index].status.isActive
        else { return false }
        guard seq > run.steps[index].lastSeq else { return true }
        run.steps[index].lastSeq = seq
        run.updatedAt = now
        return true
    }

    /// 步骤在等用户审批：运行进入 `waitingForApproval`，记录待审批的内容。
    @discardableResult
    public static func requestApproval(
        run: inout WorkflowRun,
        index: Int,
        approval: WorkflowApproval,
        now: Date = Date(),
    ) -> Bool {
        guard run.steps.indices.contains(index), run.currentStepIndex == index,
              run.steps[index].status.isActive, run.status.isActive
        else { return false }
        run.steps[index].status = .waitingForApproval
        run.steps[index].pendingApproval = approval
        run.status = .waitingForApproval
        run.updatedAt = now
        return true
    }

    /// 某个审批有了决定（或请求已失效）：清掉对应的待审批标记，回到运行中。
    @discardableResult
    public static func resolveApproval(
        run: inout WorkflowRun,
        index: Int,
        approvalID: String,
        now: Date = Date(),
    ) -> Bool {
        guard run.steps.indices.contains(index), run.currentStepIndex == index,
              run.steps[index].pendingApproval?.id == approvalID
        else { return false }
        run.steps[index].pendingApproval = nil
        if run.steps[index].status == .waitingForApproval {
            run.steps[index].status = .running
        }
        if run.status == .waitingForApproval {
            run.status = .running
        }
        run.updatedAt = now
        return true
    }

    /// 当前步骤成功结束：记下输出，运行继续。
    @discardableResult
    public static func completeStep(
        run: inout WorkflowRun,
        index: Int,
        output: String,
        now: Date = Date(),
    ) -> Bool {
        guard run.steps.indices.contains(index), run.currentStepIndex == index,
              run.steps[index].status.isActive, run.status.isActive
        else { return false }
        run.steps[index].status = .succeeded
        run.steps[index].output = output
        run.steps[index].failure = nil
        run.steps[index].pendingApproval = nil
        run.steps[index].finishedAt = now
        run.currentStepIndex = nil
        run.status = .running
        run.updatedAt = now
        return true
    }

    /// 当前步骤失败：运行就停在失败步骤，后续步骤保持未执行，记录保留。
    @discardableResult
    public static func failStep(
        run: inout WorkflowRun,
        index: Int,
        reason: String,
        now: Date = Date(),
    ) -> Bool {
        guard run.steps.indices.contains(index), run.currentStepIndex == index,
              run.steps[index].status.isActive, run.status.isActive
        else { return false }
        let message = reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "步骤执行失败" : reason
        run.steps[index].status = .failed
        run.steps[index].failure = message
        run.steps[index].pendingApproval = nil
        run.steps[index].finishedAt = now
        run.currentStepIndex = nil
        run.status = .failed
        run.failureStepIndex = index
        run.failureMessage = message
        run.finishedAt = now
        run.updatedAt = now
        return true
    }

    /// 运行层面无法继续（定义缺失、记录不一致等）：有活动步骤就把它记为失败，
    /// 否则直接把运行记为失败并保留已有步骤记录。
    @discardableResult
    public static func failRun(run: inout WorkflowRun, reason: String, now: Date = Date()) -> Bool {
        guard run.status.isActive else { return false }
        if let index = run.currentStepIndex, run.steps.indices.contains(index), run.steps[index].status.isActive {
            return failStep(run: &run, index: index, reason: reason, now: now)
        }
        let message = reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "运行无法继续" : reason
        run.status = .failed
        run.currentStepIndex = nil
        run.failureMessage = message
        run.finishedAt = now
        run.updatedAt = now
        return true
    }

    /// 暂停：当前步骤已中止，退回待执行，继续时重新执行这一步。
    @discardableResult
    public static func pause(run: inout WorkflowRun, now: Date = Date()) -> Bool {
        guard run.status.isActive else { return false }
        if let index = run.currentStepIndex, run.steps.indices.contains(index), run.steps[index].status.isActive {
            resetActiveStep(&run.steps[index])
        }
        run.status = .paused
        run.currentStepIndex = nil
        run.updatedAt = now
        return true
    }

    /// 继续一个已暂停或已中断的运行，从被打断的步骤重新开始。
    @discardableResult
    public static func resume(run: inout WorkflowRun, now: Date = Date()) -> Bool {
        guard run.status.canResume else { return false }
        run.status = .running
        run.updatedAt = now
        return true
    }

    /// 取消：不再执行任何步骤，记录保留。已结束的运行不再变化。
    @discardableResult
    public static func cancel(run: inout WorkflowRun, now: Date = Date()) -> Bool {
        guard !run.status.isTerminal else { return false }
        if let index = run.currentStepIndex, run.steps.indices.contains(index), run.steps[index].status.isActive {
            run.steps[index].status = .cancelled
            run.steps[index].pendingApproval = nil
            run.steps[index].finishedAt = now
        }
        run.status = .cancelled
        run.currentStepIndex = nil
        run.failureMessage = nil
        run.finishedAt = now
        run.updatedAt = now
        return true
    }

    /// 应用或会话中断：保留记录，当前步骤退回待执行，用户点继续即可重试。
    @discardableResult
    public static func interrupt(run: inout WorkflowRun, now: Date = Date()) -> Bool {
        guard run.status.isActive else { return false }
        if let index = run.currentStepIndex, run.steps.indices.contains(index), run.steps[index].status.isActive {
            resetActiveStep(&run.steps[index])
        }
        run.status = .interrupted
        run.currentStepIndex = nil
        run.updatedAt = now
        return true
    }

    private static func resetActiveStep(_ step: inout WorkflowStepRun) {
        step.status = .pending
        step.prompt = nil
        step.pendingApproval = nil
        step.agentSessionID = nil
        step.taskID = nil
        step.lastSeq = 0
        step.startedAt = nil
        step.finishedAt = nil
    }
}
