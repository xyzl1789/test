import Foundation
import Testing
@testable import ApelinCore

@Suite("Workflow schedule")
struct WorkflowScheduleTests {
    private let utc = TimeZone(identifier: "UTC")!
    private let shanghai = TimeZone(identifier: "Asia/Shanghai")!
    private let newYork = TimeZone(identifier: "America/New_York")!

    private func date(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int,
        _ minute: Int,
        zone: TimeZone,
    ) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: 0)
        return calendar.date(from: components)!
    }

    private func definition(
        project: String = "demo",
        schedule: WorkflowSchedule? = nil,
        inputs: [WorkflowInput] = [],
    ) -> WorkflowDefinition {
        WorkflowDefinition(
            projectName: project,
            name: "定时示例",
            inputs: inputs,
            steps: [WorkflowStep(title: "第一步", prompt: "处理任务")],
            schedule: schedule,
        )
    }

    private func daily(_ hour: Int, _ minute: Int, zone: String? = nil) -> WorkflowSchedule {
        WorkflowSchedule(kind: .daily, hour: hour, minute: minute, timeZoneID: zone)
    }

    private func interval(_ minutes: Int) -> WorkflowSchedule {
        WorkflowSchedule(kind: .interval, intervalMinutes: minutes)
    }

    // MARK: 计算

    @Test("每天触发按所选时区的本地时间计算，跨过当天时间后取次日")
    func dailyNextFireDate() {
        let schedule = daily(9, 0, zone: "Asia/Shanghai")
        let before = date(2026, 12, 20, 8, 0, zone: shanghai)
        let expected = date(2026, 12, 20, 9, 0, zone: shanghai)
        #expect(WorkflowScheduleCalculator.nextFireDate(after: before, schedule: schedule, deviceTimeZone: utc) == expected)

        let atTime = date(2026, 12, 20, 9, 0, zone: shanghai)
        let nextDay = date(2026, 12, 21, 9, 0, zone: shanghai)
        #expect(WorkflowScheduleCalculator.nextFireDate(after: atTime, schedule: schedule, deviceTimeZone: utc) == nextDay)
    }

    @Test("间隔触发按实际分钟数计算，不受时区影响")
    func intervalNextFireDate() {
        let schedule = interval(30)
        let reference = Date(timeIntervalSince1970: 1_800_000_000)
        let next = WorkflowScheduleCalculator.nextFireDate(after: reference, schedule: schedule, deviceTimeZone: utc)
        #expect(next == reference.addingTimeInterval(30 * 60))
        #expect(WorkflowScheduleCalculator.nextFireDate(after: reference, schedule: schedule, deviceTimeZone: shanghai)
            == reference.addingTimeInterval(30 * 60))
    }

    @Test("时区为空时跟随设备时区，固定时区不受设备时区影响")
    func timeZoneRules() {
        let reference = date(2026, 12, 20, 0, 0, zone: utc)
        let fixed = daily(9, 0, zone: "Asia/Shanghai")
        let fixedExpected = date(2026, 12, 20, 9, 0, zone: shanghai)
        #expect(WorkflowScheduleCalculator.nextFireDate(after: reference, schedule: fixed, deviceTimeZone: utc) == fixedExpected)
        #expect(WorkflowScheduleCalculator.nextFireDate(after: reference, schedule: fixed, deviceTimeZone: shanghai) == fixedExpected)

        let followingDevice = daily(9, 0, zone: nil)
        #expect(WorkflowScheduleCalculator.nextFireDate(after: reference, schedule: followingDevice, deviceTimeZone: utc)
            == date(2026, 12, 20, 9, 0, zone: utc))
        #expect(WorkflowScheduleCalculator.nextFireDate(after: reference, schedule: followingDevice, deviceTimeZone: shanghai)
            == fixedExpected)
    }

    @Test("夏令时跳过的本地时间顺延到跳变后的同一分钟")
    func springForwardGap() {
        // 2024-03-10 02:30 在 America/New_York 不存在（02:00 直接跳到 03:00），顺延为 03:30 EDT。
        let schedule = daily(2, 30, zone: "America/New_York")
        let reference = date(2024, 3, 10, 0, 0, zone: newYork)
        let next = WorkflowScheduleCalculator.nextFireDate(after: reference, schedule: schedule, deviceTimeZone: utc)
        let expected = date(2024, 3, 10, 7, 30, zone: utc)
        #expect(next == expected)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = newYork
        let components = calendar.dateComponents([.hour, .minute], from: next!)
        #expect(components.hour == 3)
        #expect(components.minute == 30)
    }

    @Test("夏令时重复的本地时间只在第一次出现时触发")
    func fallBackRepeatedTime() {
        // 2024-11-03 01:30 在 America/New_York 出现两次：先 EDT（05:30 UTC），后 EST（06:30 UTC）。
        let schedule = daily(1, 30, zone: "America/New_York")
        let reference = date(2024, 11, 3, 0, 0, zone: newYork)
        let first = WorkflowScheduleCalculator.nextFireDate(after: reference, schedule: schedule, deviceTimeZone: utc)
        #expect(first == date(2024, 11, 3, 5, 30, zone: utc))
        let second = WorkflowScheduleCalculator.nextFireDate(after: first!, schedule: schedule, deviceTimeZone: utc)
        #expect(second == date(2024, 11, 4, 6, 30, zone: utc))
    }

    // MARK: 错过策略

    @Test("错过的间隔时间点合并为最近一次并计数，超过上限截断")
    func evaluateIntervalMissed() {
        let schedule = interval(60)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let now = base.addingTimeInterval(3.5 * 3600)
        let evaluation = WorkflowScheduleCalculator.evaluate(
            schedule: schedule,
            nextFireAt: base,
            now: now,
            deviceTimeZone: utc,
        )
        #expect(evaluation.due == base.addingTimeInterval(3 * 3600))
        #expect(evaluation.missedBeforeDue == 3)
        #expect(evaluation.nextFireAt == base.addingTimeInterval(4 * 3600))
        #expect(!evaluation.truncated)

        let capped = WorkflowScheduleCalculator.evaluate(
            schedule: schedule,
            nextFireAt: base,
            now: now,
            deviceTimeZone: utc,
            maximumMissed: 2,
        )
        #expect(capped.due == base.addingTimeInterval(3 * 3600))
        #expect(capped.missedBeforeDue == 2)
        #expect(capped.truncated)
    }

    @Test("错过的每天时间点只补最近一次，并记录错过数量")
    func evaluateDailyMissed() {
        let schedule = daily(9, 0, zone: "Asia/Shanghai")
        let armed = date(2026, 12, 20, 9, 0, zone: shanghai)
        let now = date(2026, 12, 23, 10, 0, zone: shanghai)
        let evaluation = WorkflowScheduleCalculator.evaluate(
            schedule: schedule,
            nextFireAt: armed,
            now: now,
            deviceTimeZone: utc,
        )
        #expect(evaluation.due == date(2026, 12, 23, 9, 0, zone: shanghai))
        #expect(evaluation.missedBeforeDue == 3)
        #expect(evaluation.nextFireAt == date(2026, 12, 24, 9, 0, zone: shanghai))
        #expect(!evaluation.truncated)
    }

    @Test("未到时间时没有到期")
    func notDueYet() {
        let schedule = interval(30)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let evaluation = WorkflowScheduleCalculator.evaluate(
            schedule: schedule,
            nextFireAt: base,
            now: base.addingTimeInterval(-1),
            deviceTimeZone: utc,
        )
        #expect(evaluation.due == nil)
        #expect(evaluation.missedBeforeDue == 0)
        #expect(evaluation.nextFireAt == base)
    }

    @Test("首次启用只记录下一次时间，不从很久以前补跑")
    func plannerArmsFromNow() {
        let schedule = daily(9, 0, zone: "Asia/Shanghai")
        let def = definition(schedule: schedule)
        let now = date(2026, 12, 20, 10, 0, zone: shanghai)
        let plan = WorkflowSchedulePlanner.plan(
            definition: def,
            state: nil,
            now: now,
            deviceTimeZone: utc,
            hasUnfinishedRun: false,
        )
        #expect(plan.action == .arm)
        #expect(plan.nextFireAt == date(2026, 12, 21, 9, 0, zone: shanghai))
        #expect(plan.scheduledFor == nil)
    }

    @Test("到期时触发一次并记下错过的次数")
    func plannerTriggersWithMissed() {
        let schedule = daily(9, 0, zone: "Asia/Shanghai")
        let def = definition(schedule: schedule)
        let armed = date(2026, 12, 20, 9, 0, zone: shanghai)
        let state = WorkflowScheduleState(workflowID: def.id, schedule: schedule, nextFireAt: armed)
        let now = date(2026, 12, 23, 10, 0, zone: shanghai)
        let plan = WorkflowSchedulePlanner.plan(
            definition: def,
            state: state,
            now: now,
            deviceTimeZone: utc,
            hasUnfinishedRun: false,
        )
        #expect(plan.action == .trigger)
        #expect(plan.scheduledFor == date(2026, 12, 23, 9, 0, zone: shanghai))
        #expect(plan.missedOccurrences == 3)
        #expect(plan.nextFireAt == date(2026, 12, 24, 9, 0, zone: shanghai))
        #expect(plan.triggerNote?.contains("3") == true)

        // 游标推进后同一个时间点不会再次触发（不并发重复运行）。
        let advanced = WorkflowScheduleState(workflowID: def.id, schedule: schedule, nextFireAt: plan.nextFireAt)
        let again = WorkflowSchedulePlanner.plan(
            definition: def,
            state: advanced,
            now: now,
            deviceTimeZone: utc,
            hasUnfinishedRun: false,
        )
        #expect(again.action == .none)
    }

    @Test("已有未结束的运行（含等待审批）时跳过并记录，不并发启动第二次")
    func plannerSkipsWhileUnfinishedRunExists() throws {
        let schedule = interval(60)
        let def = definition(schedule: schedule)
        let base = date(2026, 12, 20, 9, 0, zone: shanghai)
        let state = WorkflowScheduleState(workflowID: def.id, schedule: schedule, nextFireAt: base)
        let now = base.addingTimeInterval(90 * 60)
        let plan = WorkflowSchedulePlanner.plan(
            definition: def,
            state: state,
            now: now,
            deviceTimeZone: utc,
            hasUnfinishedRun: true,
        )
        #expect(plan.action == .skipExistingRun)
        #expect(plan.scheduledFor == base.addingTimeInterval(60 * 60))
        #expect(plan.missedOccurrences == 1)
        #expect(plan.nextFireAt == base.addingTimeInterval(120 * 60))
        #expect(plan.triggerNote?.contains("已有未结束的运行") == true)

        // 等待审批的运行仍不是终态，因此同样阻止下一次定时运行。
        var run = try WorkflowEngine.start(definition: def, inputs: [:], now: base, trigger: .schedule, scheduledFor: base)
        _ = try WorkflowEngine.nextAction(run: &run, definition: def, now: base)
        let approval = WorkflowApproval(id: "a1", tool: "shell_run", reason: "需要批准", arguments: "{}")
        #expect(WorkflowEngine.requestApproval(run: &run, index: 0, approval: approval, now: base))
        #expect(run.status == .waitingForApproval)
        let blocked = WorkflowSchedulePlanner.plan(
            definition: def,
            state: state,
            now: now,
            deviceTimeZone: utc,
            hasUnfinishedRun: !run.status.isTerminal,
        )
        #expect(blocked.action == .skipExistingRun)
        // 等待审批时引擎不会自动推进或自动批准。
        let snapshot = run
        #expect(try WorkflowEngine.nextAction(run: &run, definition: def, now: now) == .complete)
        #expect(run == snapshot)
        #expect(run.steps[0].pendingApproval?.id == "a1")
    }

    @Test("缺少必填变量时跳过并记录，不启动运行")
    func plannerSkipsMissingRequiredInput() {
        let schedule = interval(15)
        let def = definition(
            schedule: schedule,
            inputs: [WorkflowInput(name: "topic", title: "主题", isRequired: true)],
        )
        let base = date(2026, 12, 20, 9, 0, zone: shanghai)
        let state = WorkflowScheduleState(workflowID: def.id, schedule: schedule, nextFireAt: base)
        let plan = WorkflowSchedulePlanner.plan(
            definition: def,
            state: state,
            now: base.addingTimeInterval(60),
            deviceTimeZone: utc,
            hasUnfinishedRun: false,
        )
        #expect(plan.action == .skipMissingInput("主题"))
        #expect(plan.triggerNote?.contains("缺少必填变量") == true)
    }

    // MARK: 持久化、重启恢复与兼容

    @Test("调度状态持久化后可按原游标恢复，重启后仍合并错过的时间点")
    func stateSurvivesRestartAndRecoversMissed() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try WorkflowStore(root: root, projectName: "demo")
        let schedule = daily(9, 0, zone: "Asia/Shanghai")
        let def = definition(schedule: schedule)
        try store.save(def)
        let armed = date(2026, 12, 20, 9, 0, zone: shanghai)
        try store.saveScheduleState(WorkflowScheduleState(
            workflowID: def.id,
            schedule: schedule,
            nextFireAt: armed,
            updatedAt: date(2026, 12, 19, 12, 0, zone: shanghai),
        ))

        // 模拟宿主进程重启：重新构造存储，从磁盘读取状态与定义。
        let reopened = try WorkflowStore(root: root, projectName: "demo")
        let loaded = try #require(reopened.scheduleState(workflowID: def.id))
        #expect(loaded.nextFireAt == armed)
        let loadedDefinition = try #require(reopened.definition(id: def.id))
        let now = date(2026, 12, 22, 11, 0, zone: shanghai)
        let plan = WorkflowSchedulePlanner.plan(
            definition: loadedDefinition,
            state: loaded,
            now: now,
            deviceTimeZone: utc,
            hasUnfinishedRun: false,
        )
        #expect(plan.action == .trigger)
        #expect(plan.scheduledFor == date(2026, 12, 22, 9, 0, zone: shanghai))
        #expect(plan.missedOccurrences == 2)
        #expect(plan.nextFireAt == date(2026, 12, 23, 9, 0, zone: shanghai))
    }

    @Test("旧定义没有 schedule 字段仍可解码，坏状态文件改名留档")
    func backwardCompatibleDefinitionAndBadStateFile() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try WorkflowStore(root: root, projectName: "demo")
        let legacy = definition()
        let encoded = try JSONEncoder().encode(legacy)
        let parsedLegacy = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        var object = try #require(parsedLegacy)
        object.removeValue(forKey: "schedule")
        let legacyData = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(WorkflowDefinition.self, from: legacyData)
        #expect(decoded.schedule == nil)
        #expect(decoded.steps.count == 1)

        let badState = WorkflowScheduleState(workflowID: UUID(), schedule: interval(10), nextFireAt: Date())
        try store.saveScheduleState(badState)
        let stateURL = store.projectDirectory
            .appendingPathComponent("schedules", isDirectory: true)
            .appendingPathComponent(badState.workflowID.uuidString.lowercased() + ".json")
        try Data("{not json".utf8).write(to: stateURL)
        #expect(store.scheduleStates().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: stateURL.path))
        let names = try FileManager.default.contentsOfDirectory(atPath: stateURL.deletingLastPathComponent().path)
        #expect(names.contains { $0.hasPrefix(badState.workflowID.uuidString.lowercased() + ".json.unreadable-") })
    }

    @Test("旧运行记录没有触发来源字段时按手动触发读取，跳过记录带说明")
    func backwardCompatibleRunAndSkippedRun() throws {
        let def = definition(schedule: interval(30))
        var run = try WorkflowEngine.start(definition: def, inputs: [:])
        #expect(run.effectiveTrigger == .manual)
        let encoded = try JSONEncoder().encode(run)
        let parsedRun = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        var object = try #require(parsedRun)
        for key in ["trigger", "scheduledFor", "coalescedOccurrences", "triggerNote"] {
            object.removeValue(forKey: key)
        }
        let legacyData = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(WorkflowRun.self, from: legacyData)
        #expect(decoded.effectiveTrigger == .manual)
        #expect(decoded.scheduledFor == nil)
        #expect(decoded.coalescedOccurrences == nil)
        #expect(decoded.triggerNote == nil)

        let scheduled = try WorkflowEngine.start(
            definition: def,
            inputs: [:],
            trigger: .schedule,
            scheduledFor: Date(timeIntervalSince1970: 1_800_000_000),
            coalescedOccurrences: 2,
            triggerNote: "错过 2 个计划时间",
        )
        #expect(scheduled.effectiveTrigger == .schedule)
        #expect(scheduled.coalescedOccurrences == 2)
        #expect(scheduled.scheduledFor != nil)
        #expect(scheduled.triggerNote == "错过 2 个计划时间")

        let skipped = WorkflowEngine.skippedRun(
            definition: def,
            reason: "已有未结束的运行，跳过本次定时触发",
            scheduledFor: Date(timeIntervalSince1970: 1_800_000_000),
            coalescedOccurrences: 1,
            triggerNote: "错过 1 个计划时间，已合并为最近一次",
        )
        #expect(skipped.status == .skipped)
        #expect(skipped.status.isTerminal)
        #expect(skipped.effectiveTrigger == .schedule)
        #expect(skipped.triggerNote?.contains("已有未结束的运行") == true)
        #expect(skipped.triggerNote?.contains("错过 1 个") == true)
        run.status = .succeeded
    }

    @Test("无效的定时配置在校验与保存时被拒绝")
    func validatesSchedule() throws {
        var def = definition(schedule: WorkflowSchedule(kind: .daily, hour: 25, minute: 0))
        #expect(throws: WorkflowValidationError.invalidSchedule("每天触发的时间无效，小时应在 0–23、分钟应在 0–59。")) {
            try WorkflowEngine.validate(def)
        }
        def.schedule = WorkflowSchedule(kind: .interval, intervalMinutes: 0)
        #expect(throws: WorkflowValidationError.invalidSchedule("间隔分钟数必须在 1 到 \(WorkflowSchedule.maximumIntervalMinutes) 之间。")) {
            try WorkflowEngine.validate(def)
        }
        def.schedule = WorkflowSchedule(kind: .daily, hour: 9, minute: 0, timeZoneID: "Nowhere/Nope")
        #expect(throws: WorkflowValidationError.invalidSchedule("时区标识「Nowhere/Nope」无效。")) {
            try WorkflowEngine.validate(def)
        }
        def.schedule = WorkflowSchedule(kind: .daily, hour: 9, minute: 30, timeZoneID: "Asia/Shanghai")
        try WorkflowEngine.validate(def)
    }
}
