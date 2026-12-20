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
        case .skipped: return "已跳过"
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

    /// 运行来源的中文说法。
    static func triggerTitle(_ trigger: WorkflowRunTrigger?) -> String {
        (trigger ?? .manual) == .schedule ? "定时触发" : "手动触发"
    }

    /// 运行的一句话摘要：触发来源、状态，加上进行到第几步、失败原因或定时说明。
    static func runSummary(_ run: WorkflowRun) -> String {
        var text = "\(triggerTitle(run.trigger)) · \(runStatus(run.status))"
        if let index = run.currentStepIndex, run.steps.indices.contains(index) {
            text += " · 第 \(index + 1)/\(run.steps.count) 步"
        }
        if run.status == .failed, let failure = run.failureMessage, !failure.isEmpty {
            text += " · \(failure)"
        }
        if let note = run.triggerNote, !note.isEmpty {
            text += " · \(note)"
        }
        return text
    }

    /// 运行状态的一句话下一步提示，告诉新手现在能做什么。
    static func nextActionHint(_ run: WorkflowRun) -> String {
        switch run.status {
        case .running:
            if let index = run.currentStepIndex, run.steps.indices.contains(index) {
                return "正在执行第 \(index + 1) 步；可以等待完成，或点「暂停」中止当前步骤。"
            }
            return "正在准备下一步；可以等待完成，或点「暂停」中止当前步骤。"
        case .waitingForApproval:
            let tool = run.steps.compactMap(\.pendingApproval).first?.tool ?? ""
            return tool.isEmpty
                ? "下一步：点「去审批」处理等待中的操作，工作流不会替你批准。"
                : "下一步：点「去审批」处理「\(tool)」，工作流不会替你批准。"
        case .paused:
            return "下一步：点「继续运行」从被打断的步骤继续。"
        case .interrupted:
            if let index = firstPendingStepIndex(run), run.steps.indices.contains(index) {
                return "下一步：点「从第 \(index + 1) 步继续」重试；已完成的步骤不会重做。"
            }
            return "下一步：点「继续运行」从被打断的步骤重试；已完成的步骤不会重做。"
        case .succeeded:
            return "这次运行已完成。可在「运行记录」里回看每一步的输出，或再次运行。"
        case .failed:
            return "运行停在失败的步骤；可点开步骤查看原因，修正后再次运行。"
        case .cancelled:
            return "这次运行已取消，记录保留；需要时可以再次运行。"
        case .skipped:
            return "这次定时触发被跳过，没有执行步骤；可在运行记录里查看原因。"
        }
    }

    /// 第一个还没完成的步骤（用于「从第 N 步继续」的文案）。
    static func firstPendingStepIndex(_ run: WorkflowRun) -> Int? {
        run.steps.firstIndex { $0.status == .pending || $0.status == .running || $0.status == .waitingForApproval }
    }

    /// 继续运行按钮的行动文案：中断时写明从第几步继续。
    static func resumeActionTitle(_ run: WorkflowRun) -> String {
        if run.status == .interrupted, let index = firstPendingStepIndex(run) {
            return "从第 \(index + 1) 步继续"
        }
        return "继续运行"
    }

    /// 定时配置的一句话摘要（不含下次时间）。
    static func scheduleTitle(_ schedule: WorkflowSchedule?) -> String {
        guard let schedule else { return "未开启" }
        let zone = scheduleTimeZoneLabel(schedule)
        let base: String
        switch schedule.kind {
        case .daily:
            let hour = schedule.hour ?? 0
            let minute = schedule.minute ?? 0
            base = String(format: "每天 %02d:%02d", hour, minute)
        case .interval:
            base = "每 \(schedule.intervalMinutes ?? 0) 分钟"
        }
        if schedule.isEnabled {
            return "\(base)（\(zone)）"
        }
        return "已暂停（\(base)，\(zone)）"
    }

    static func scheduleTimeZoneLabel(_ schedule: WorkflowSchedule) -> String {
        if let id = schedule.timeZoneID, !id.isEmpty {
            return id
        }
        return "设备时区"
    }

    /// 定时配置加下次触发时间，用于列表与详情。
    static func scheduleDetail(
        definition: WorkflowDefinition,
        state: WorkflowScheduleState?,
        now: Date = Date(),
    ) -> String {
        guard let schedule = definition.schedule else { return "未开启" }
        guard schedule.isEnabled else { return scheduleTitle(schedule) }
        let next: Date?
        if let state, state.schedule == schedule, let armed = state.nextFireAt {
            next = armed
        } else {
            next = WorkflowScheduleCalculator.nextFireDate(
                after: now,
                schedule: schedule,
                deviceTimeZone: .current,
            )
        }
        guard let next else { return scheduleTitle(schedule) }
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        formatter.timeZone = schedule.resolvedTimeZone(device: .current)
        return "\(scheduleTitle(schedule)) · 下次触发：\(formatter.string(from: next))"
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
