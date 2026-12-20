import Foundation
import Testing
@testable import ApelinCore

@Suite("Workflow engine")
struct WorkflowEngineTests {
    private func step(
        _ title: String,
        _ prompt: String,
        condition: WorkflowStepCondition? = nil,
    ) -> WorkflowStep {
        WorkflowStep(title: title, prompt: prompt, condition: condition)
    }

    private func definition(
        project: String = "demo",
        name: String = "示例工作流",
        inputs: [WorkflowInput] = [],
        steps: [WorkflowStep]? = nil,
    ) -> WorkflowDefinition {
        WorkflowDefinition(
            projectName: project,
            name: name,
            inputs: inputs,
            steps: steps ?? [step("第一步", "处理 {{topic}}")],
        )
    }

    @Test("模板替换输入变量、上一步输出与指定步骤输出，未知占位符保留")
    func rendersTemplate() {
        let rendered = WorkflowEngine.render(
            "主题：{{topic}}；上一步：{{previous}}；首步：{{step1}}；未知：{{nobody}}；空：{{ }}；第二步：{{step2}}；越界：{{step3}}",
            inputs: ["topic": "工作流"],
            previous: "摘要",
            stepOutputs: ["结果一", nil],
        )
        #expect(rendered == "主题：工作流；上一步：摘要；首步：结果一；未知：{{nobody}}；空：{{ }}；第二步：；越界：{{step3}}")
    }

    @Test("按顺序执行步骤并替换变量，完成后运行成功")
    func runsStepsInOrder() throws {
        let steps = [
            step("第一步", "主题：{{topic}}"),
            step("第二步", "根据上一步：{{previous}}"),
            step("第三步", "第一步是 {{step1}}，输入是 {{extra}}"),
        ]
        let def = definition(
            inputs: [
                WorkflowInput(name: "topic", defaultValue: "默认"),
                WorkflowInput(name: "extra", title: "附加", isRequired: true),
            ],
            steps: steps,
        )
        var run = try WorkflowEngine.start(definition: def, inputs: ["topic": "发布", "extra": "是", "unknown": "忽略"])
        #expect(run.inputs["topic"] == "发布")
        #expect(run.inputs["extra"] == "是")
        #expect(run.inputs["unknown"] == nil)
        #expect(run.status == .running)
        #expect(run.steps.map(\.status) == [.pending, .pending, .pending])

        #expect(try WorkflowEngine.nextAction(run: &run, definition: def) == .run(stepIndex: 0, prompt: "主题：发布"))
        #expect(run.currentStepIndex == 0)
        #expect(WorkflowEngine.completeStep(run: &run, index: 0, output: "完成一"))
        #expect(run.steps[0].status == .succeeded)
        #expect(run.steps[0].output == "完成一")
        #expect(run.currentStepIndex == nil)

        #expect(try WorkflowEngine.nextAction(run: &run, definition: def) == .run(stepIndex: 1, prompt: "根据上一步：完成一"))
        #expect(WorkflowEngine.completeStep(run: &run, index: 1, output: "完成二"))

        #expect(try WorkflowEngine.nextAction(run: &run, definition: def) == .run(stepIndex: 2, prompt: "第一步是 完成一，输入是 是"))
        #expect(WorkflowEngine.completeStep(run: &run, index: 2, output: "完成三"))

        #expect(try WorkflowEngine.nextAction(run: &run, definition: def) == .complete)
        #expect(run.status == .succeeded)
        #expect(run.finishedAt != nil)
        #expect(run.steps.map(\.status) == [.succeeded, .succeeded, .succeeded])
    }

    @Test("未提供的可选变量取默认值，必填变量为空时拒绝启动")
    func startValidatesInputs() throws {
        let def = definition(
            inputs: [
                WorkflowInput(name: "topic", defaultValue: "默认主题"),
                WorkflowInput(name: "extra", title: "附加", isRequired: true),
            ],
            steps: [step("一", "{{topic}} {{extra}}")],
        )
        var run = try WorkflowEngine.start(definition: def, inputs: ["extra": "值"])
        #expect(run.inputs["topic"] == "默认主题")
        #expect(run.inputs["extra"] == "值")
        #expect(throws: WorkflowValidationError.missingInput("附加")) {
            _ = try WorkflowEngine.start(definition: def, inputs: ["extra": "   "])
        }
        run.status = .succeeded
        #expect(!WorkflowEngine.resume(run: &run))
    }

    @Test("条件不满足的步骤跳过，后续步骤继续，previous 忽略跳过的步骤")
    func skipsStepsByCondition() throws {
        let steps = [
            step("构建", "构建项目"),
            step("失败时通知", "报告失败：{{previous}}", condition: WorkflowStepCondition(op: .contains, text: "失败")),
            step("收尾", "收尾：{{previous}}"),
        ]
        let def = definition(steps: steps)

        var skipped = try WorkflowEngine.start(definition: def, inputs: [:])
        #expect(try WorkflowEngine.nextAction(run: &skipped, definition: def) == .run(stepIndex: 0, prompt: "构建项目"))
        #expect(WorkflowEngine.completeStep(run: &skipped, index: 0, output: "构建成功"))
        #expect(try WorkflowEngine.nextAction(run: &skipped, definition: def) == .run(stepIndex: 2, prompt: "收尾：构建成功"))
        #expect(skipped.steps[1].status == .skipped)
        #expect(skipped.steps[1].output == nil)
        #expect(skipped.steps[1].finishedAt != nil)

        var matched = try WorkflowEngine.start(definition: def, inputs: [:])
        _ = try WorkflowEngine.nextAction(run: &matched, definition: def)
        _ = WorkflowEngine.completeStep(run: &matched, index: 0, output: "构建失败：编译错误")
        #expect(try WorkflowEngine.nextAction(run: &matched, definition: def)
            == .run(stepIndex: 1, prompt: "报告失败：构建失败：编译错误"))
        #expect(matched.steps[1].status == .running)

        #expect(WorkflowStepCondition(op: .notContains, text: "失败").passes(output: "成功"))
        #expect(!WorkflowStepCondition(op: .notContains, text: "失败").passes(output: "失败"))
        #expect(WorkflowStepCondition(op: .equals, text: "好").passes(output: " 好 "))
        #expect(WorkflowStepCondition(op: .notEquals, text: "好").passes(output: "坏"))
        #expect(WorkflowStepCondition(op: .contains, text: "x").passes(output: nil) == false)
    }

    @Test("步骤失败后停在失败步骤并保留记录，后续步骤不执行")
    func failureStopsAtStep() throws {
        let def = definition(steps: [step("一", "第一步"), step("二", "第二步"), step("三", "第三步")])
        var run = try WorkflowEngine.start(definition: def, inputs: [:])
        _ = try WorkflowEngine.nextAction(run: &run, definition: def)
        _ = WorkflowEngine.completeStep(run: &run, index: 0, output: "完成一")
        _ = try WorkflowEngine.nextAction(run: &run, definition: def)
        #expect(WorkflowEngine.failStep(run: &run, index: 1, reason: " 模型返回错误 "))
        #expect(run.status == .failed)
        #expect(run.failureStepIndex == 1)
        #expect(run.failureMessage == "模型返回错误")
        #expect(run.finishedAt != nil)
        #expect(run.steps.map(\.status) == [.succeeded, .failed, .pending])
        #expect(run.steps[0].output == "完成一")
        #expect(run.steps[1].failure == "模型返回错误")
        #expect(run.steps[2].output == nil)

        let snapshot = run
        #expect(try WorkflowEngine.nextAction(run: &run, definition: def) == .complete)
        #expect(run == snapshot)
        #expect(!WorkflowEngine.resume(run: &run))
        #expect(!WorkflowEngine.pause(run: &run))
        #expect(!WorkflowEngine.cancel(run: &run))
        #expect(run.status == .failed)
    }

    @Test("暂停中止当前步骤并可继续重跑，取消后不可继续")
    func pauseResumeCancel() throws {
        let def = definition(steps: [step("一", "第一步"), step("二", "第二步")])
        var run = try WorkflowEngine.start(definition: def, inputs: [:])
        _ = try WorkflowEngine.nextAction(run: &run, definition: def)
        #expect(WorkflowEngine.attachSession(run: &run, index: 0, sessionID: "s1", taskID: "t1"))
        #expect(WorkflowEngine.recordSeq(run: &run, index: 0, seq: 5))
        #expect(WorkflowEngine.recordSeq(run: &run, index: 0, seq: 3))
        #expect(run.steps[0].agentSessionID == "s1")
        #expect(run.steps[0].taskID == "t1")
        #expect(run.steps[0].lastSeq == 5)

        #expect(WorkflowEngine.pause(run: &run))
        #expect(run.status == .paused)
        #expect(run.currentStepIndex == nil)
        #expect(run.steps[0].status == .pending)
        #expect(run.steps[0].agentSessionID == nil)
        #expect(run.steps[0].taskID == nil)
        #expect(run.steps[0].lastSeq == 0)

        #expect(try WorkflowEngine.nextAction(run: &run, definition: def) == .complete)
        #expect(run.status == .paused)
        #expect(!WorkflowEngine.attachSession(run: &run, index: 0, sessionID: "s1", taskID: "t1"))

        #expect(WorkflowEngine.resume(run: &run))
        #expect(run.status == .running)
        #expect(try WorkflowEngine.nextAction(run: &run, definition: def) == .run(stepIndex: 0, prompt: "第一步"))
        #expect(WorkflowEngine.completeStep(run: &run, index: 0, output: "完成一"))
        #expect(try WorkflowEngine.nextAction(run: &run, definition: def) == .run(stepIndex: 1, prompt: "第二步"))

        #expect(WorkflowEngine.cancel(run: &run))
        #expect(run.status == .cancelled)
        #expect(run.steps[1].status == .cancelled)
        #expect(run.finishedAt != nil)
        #expect(!WorkflowEngine.resume(run: &run))
        #expect(!WorkflowEngine.cancel(run: &run))
        #expect(try WorkflowEngine.nextAction(run: &run, definition: def) == .complete)
    }

    @Test("中断保留记录，继续后从被打断的步骤重新执行")
    func interruptAndResume() throws {
        let def = definition(steps: [step("一", "第一步"), step("二", "第二步")])
        var run = try WorkflowEngine.start(definition: def, inputs: [:])
        _ = try WorkflowEngine.nextAction(run: &run, definition: def)
        _ = WorkflowEngine.completeStep(run: &run, index: 0, output: "完成一")
        _ = try WorkflowEngine.nextAction(run: &run, definition: def)
        #expect(WorkflowEngine.attachSession(run: &run, index: 1, sessionID: "s2", taskID: "t2"))
        #expect(WorkflowEngine.interrupt(run: &run))
        #expect(run.status == .interrupted)
        #expect(run.steps.map(\.status) == [.succeeded, .pending])
        #expect(run.steps[0].output == "完成一")
        #expect(run.steps[1].agentSessionID == nil)
        #expect(!WorkflowEngine.interrupt(run: &run))
        #expect(WorkflowEngine.resume(run: &run))
        #expect(try WorkflowEngine.nextAction(run: &run, definition: def) == .run(stepIndex: 1, prompt: "第二步"))
    }

    @Test("审批等待与解决改变运行状态，错误的审批编号被忽略")
    func approvalWaitsAndResolves() throws {
        let def = definition(steps: [step("发布", "发布项目")])
        var run = try WorkflowEngine.start(definition: def, inputs: [:])
        _ = try WorkflowEngine.nextAction(run: &run, definition: def)
        let approval = WorkflowApproval(
            id: "a1",
            tool: "git_push",
            reason: "推送需要批准",
            arguments: "{}",
            runsAsRoot: false,
            isQuestion: false,
        )
        #expect(WorkflowEngine.requestApproval(run: &run, index: 0, approval: approval))
        #expect(run.status == .waitingForApproval)
        #expect(run.steps[0].status == .waitingForApproval)
        #expect(run.steps[0].pendingApproval == approval)

        #expect(!WorkflowEngine.resolveApproval(run: &run, index: 0, approvalID: "other"))
        #expect(run.status == .waitingForApproval)
        #expect(WorkflowEngine.recordSeq(run: &run, index: 0, seq: 12))
        #expect(run.steps[0].lastSeq == 12)

        #expect(WorkflowEngine.resolveApproval(run: &run, index: 0, approvalID: "a1"))
        #expect(run.status == .running)
        #expect(run.steps[0].status == .running)
        #expect(run.steps[0].pendingApproval == nil)
        #expect(WorkflowEngine.completeStep(run: &run, index: 0, output: "已发布"))
        #expect(try WorkflowEngine.nextAction(run: &run, definition: def) == .complete)
        #expect(run.status == .succeeded)
    }

    @Test("定义校验拒绝空名称、空步骤、保留或重复变量名与重复步骤标识")
    func validatesDefinition() throws {
        #expect(throws: WorkflowValidationError.emptyName) {
            try WorkflowEngine.validate(definition(name: "  ", steps: [step("一", "提示")]))
        }
        #expect(throws: WorkflowValidationError.noSteps) {
            try WorkflowEngine.validate(definition(steps: []))
        }
        #expect(throws: WorkflowValidationError.emptyStepPrompt(1)) {
            try WorkflowEngine.validate(definition(steps: [step("一", "   ")]))
        }
        #expect(throws: WorkflowValidationError.emptyStepTitle(1)) {
            try WorkflowEngine.validate(definition(steps: [step("  ", "提示")]))
        }
        #expect(throws: WorkflowValidationError.reservedInputName("previous")) {
            try WorkflowEngine.validate(definition(inputs: [WorkflowInput(name: "previous")], steps: [step("一", "提示")]))
        }
        #expect(throws: WorkflowValidationError.reservedInputName("step2")) {
            try WorkflowEngine.validate(definition(inputs: [WorkflowInput(name: "step2")], steps: [step("一", "提示")]))
        }
        #expect(throws: WorkflowValidationError.invalidInputName("a b")) {
            try WorkflowEngine.validate(definition(inputs: [WorkflowInput(name: "a b")], steps: [step("一", "提示")]))
        }
        #expect(throws: WorkflowValidationError.duplicateInput("topic")) {
            try WorkflowEngine.validate(definition(
                inputs: [WorkflowInput(name: "topic"), WorkflowInput(name: "topic")],
                steps: [step("一", "提示")],
            ))
        }
        let shared = UUID()
        #expect(throws: WorkflowValidationError.duplicateStep(2)) {
            try WorkflowEngine.validate(definition(steps: [
                WorkflowStep(id: shared, title: "一", prompt: "甲"),
                WorkflowStep(id: shared, title: "二", prompt: "乙"),
            ]))
        }
        #expect(throws: WorkflowValidationError.invalidProjectName) {
            try WorkflowEngine.validate(definition(project: "../escape", steps: [step("一", "提示")]))
        }
        #expect(WorkflowEngine.isReservedInputName("step1"))
        #expect(!WorkflowEngine.isReservedInputName("step0"))
        #expect(!WorkflowEngine.isReservedInputName("steps"))
        #expect(!WorkflowEngine.isReservedInputName("step01"))
        try WorkflowEngine.validate(definition(
            inputs: [WorkflowInput(name: "主题")],
            steps: [step("一", "提示 {{主题}}")],
        ))
    }

    @Test("运行记录必须与工作流定义匹配")
    func rejectsMismatchedRun() throws {
        let def = definition(steps: [step("一", "第一步")])
        var run = try WorkflowEngine.start(definition: def, inputs: [:])
        var other = def
        other.id = UUID()
        #expect(throws: WorkflowValidationError.runMismatch("不是这份工作流的运行记录")) {
            _ = try WorkflowEngine.nextAction(run: &run, definition: other)
        }
        var foreign = definition(project: "other", steps: [step("一", "第一步")])
        foreign.id = def.id
        #expect(throws: WorkflowValidationError.runMismatch("项目不一致")) {
            _ = try WorkflowEngine.nextAction(run: &run, definition: foreign)
        }
        var longer = def
        longer.steps.append(step("二", "第二步"))
        #expect(throws: WorkflowValidationError.runMismatch("步骤数量已改变")) {
            _ = try WorkflowEngine.nextAction(run: &run, definition: longer)
        }
    }
}
