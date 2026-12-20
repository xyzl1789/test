import ApelinCore
import Foundation

/// 工作流页面共用的中文文案与摘要。
enum WorkflowPresentation {
    static func runStatus(_ status: WorkflowRunStatus) -> String {
        switch status {
        case .running: return "运行中"
        case .waitingForApproval: return "等待审批"
        case .paused: return "已暂停"
        case .interrupted: return "已中断"
        case .succeeded: return "成功"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        }
    }

    static func stepStatus(_ status: WorkflowStepStatus) -> String {
        switch status {
        case .pending: return "等待执行"
        case .running: return "运行中"
        case .waitingForApproval: return "等待审批"
        case .succeeded: return "已完成"
        case .failed: return "失败"
        case .skipped: return "已跳过"
        case .cancelled: return "已取消"
        }
    }

    /// 运行的一句话摘要：状态，加上进行到第几步或失败原因。
    static func runSummary(_ run: WorkflowRun) -> String {
        var text = runStatus(run.status)
        if let index = run.currentStepIndex, run.steps.indices.contains(index) {
            text += " · 第 \(index + 1)/\(run.steps.count) 步"
        }
        if run.status == .failed, let failure = run.failureMessage, !failure.isEmpty {
            text += " · \(failure)"
        }
        return text
    }

    static func date(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    static func truncated(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }

    /// 变量列表的一行摘要。
    static func inputsSummary(_ inputs: [WorkflowInput]) -> String {
        guard !inputs.isEmpty else { return "无" }
        return inputs.map { input in
            let value = input.defaultValue.isEmpty ? "启动时填写" : input.defaultValue
            return "\(input.displayTitle) = \(value)"
        }.joined(separator: "；")
    }

    /// 步骤执行条件的一句话说明。
    static func conditionSummary(_ condition: WorkflowStepCondition) -> String {
        let op: String
        switch condition.op {
        case .contains: op = "包含"
        case .notContains: op = "不包含"
        case .equals: op = "等于"
        case .notEquals: op = "不等于"
        }
        return "上一步输出\(op)「\(condition.text)」"
    }
}
