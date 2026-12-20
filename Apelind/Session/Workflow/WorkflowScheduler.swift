import ApelinCore
import ApelinProtocol
import Foundation

/// 会话宿主里的工作流定时调度器：在应用未打开时也按计划触发工作流，
/// 用与手动运行相同的运行记录、审批与工具权限策略驱动每一步。
///
/// - 调度游标保存在 `<Workflows>/<项目>/schedules/<工作流 id>.json`，宿主进程重启后
///   从这里恢复，不会重新起算也不会无限补跑；
/// - 错过的多个时间点合并成最近一次运行，其余记在运行记录的
///   `coalescedOccurrences` 与 `triggerNote` 里；
/// - 同一个工作流已有未结束的运行（运行中、等待审批、暂停、中断）时，到点只写
///   一条 `skipped` 运行记录，不并发启动第二次运行；
/// - 定时触发的会话按主应用同步来的设置快照打开（缺失时用严格默认值），
///   需要审批时只记录待审批并通知用户，绝不自动批准。
actor WorkflowScheduler {
    private let root: URL
    private let owner: WorkflowFileOwner
    private let poster: NoticePoster?
    private var drives: [UUID: Task<Void, Never>] = [:]
    private var driveTokens: [UUID: UUID] = [:]
    private var driveProjects: [UUID: String] = [:]

    init(root: URL, owner: WorkflowFileOwner) {
        self.root = root
        self.owner = owner
        poster = NoticePoster()
    }

    private func makeStore(for projectName: String) -> WorkflowStore? {
        try? WorkflowStore(root: root, projectName: projectName, fileOwner: owner)
    }

    // MARK: 定时检查

    /// 由会话宿主的周期任务调用（每 2 秒一次）。返回是否仍有定时任务或调度中的
    /// 运行需要宿主保持存活。
    func tick(host: SessionHost) async -> Bool {
        let now = Date()
        var holds = false
        let projects = WorkflowStore.projectNames(root: root)
        for projectName in projects {
            guard let store = makeStore(for: projectName) else { continue }
            let definitions = store.definitions()
            var definitionsByID: [UUID: WorkflowDefinition] = [:]
            for definition in definitions {
                definitionsByID[definition.id] = definition
            }
            let states = store.scheduleStates()
            var statesByID: [UUID: WorkflowScheduleState] = [:]
            for state in states {
                statesByID[state.workflowID] = state
            }
            // 工作流被删除或关闭定时后，旧的调度游标一并清掉。
            for state in states where definitionsByID[state.workflowID] == nil {
                try? store.deleteScheduleState(workflowID: state.workflowID)
            }
            for definition in definitions {
                guard let schedule = definition.schedule, schedule.isEnabled else {
                    if statesByID[definition.id] != nil {
                        try? store.deleteScheduleState(workflowID: definition.id)
                    }
                    continue
                }
                holds = true
                let state = statesByID[definition.id]
                let unfinished = store.runs(workflowID: definition.id).contains { !$0.status.isTerminal }
                let plan = WorkflowSchedulePlanner.plan(
                    definition: definition,
                    state: state,
                    now: now,
                    deviceTimeZone: .current,
                    hasUnfinishedRun: unfinished,
                )
                switch plan.action {
                case .none:
                    break
                case .arm:
                    saveState(
                        workflowID: definition.id,
                        schedule: schedule,
                        nextFireAt: plan.nextFireAt,
                        now: now,
                        lastRunID: state?.lastRunID,
                        lastTriggeredAt: state?.lastTriggeredAt,
                        store: store,
                    )
                case .trigger:
                    do {
                        let run = try WorkflowEngine.start(
                            definition: definition,
                            inputs: [:],
                            now: now,
                            trigger: .schedule,
                            scheduledFor: plan.scheduledFor,
                            coalescedOccurrences: plan.missedOccurrences,
                            triggerNote: plan.triggerNote,
                        )
                        try store.save(run)
                        saveState(
                            workflowID: definition.id,
                            schedule: schedule,
                            nextFireAt: plan.nextFireAt,
                            now: now,
                            lastRunID: run.id,
                            lastTriggeredAt: now,
                            store: store,
                        )
                        drive(runID: run.id, projectName: projectName, host: host)
                    } catch {
                        let run = WorkflowEngine.skippedRun(
                            definition: definition,
                            reason: error.localizedDescription,
                            now: now,
                            scheduledFor: plan.scheduledFor,
                            coalescedOccurrences: plan.missedOccurrences,
                            triggerNote: plan.triggerNote,
                        )
                        try? store.save(run)
                        saveState(
                            workflowID: definition.id,
                            schedule: schedule,
                            nextFireAt: plan.nextFireAt,
                            now: now,
                            lastRunID: run.id,
                            lastTriggeredAt: now,
                            store: store,
                        )
                    }
                case .skipExistingRun:
                    let run = WorkflowEngine.skippedRun(
                        definition: definition,
                        reason: "已有未结束的运行，跳过本次定时触发",
                        now: now,
                        scheduledFor: plan.scheduledFor,
                        coalescedOccurrences: plan.missedOccurrences,
                        triggerNote: plan.triggerNote,
                    )
                    try? store.save(run)
                    saveState(
                        workflowID: definition.id,
                        schedule: schedule,
                        nextFireAt: plan.nextFireAt,
                        now: now,
                        lastRunID: run.id,
                        lastTriggeredAt: now,
                        store: store,
                    )
                case let .skipMissingInput(title):
                    let run = WorkflowEngine.skippedRun(
                        definition: definition,
                        reason: "缺少必填变量「\(title)」，跳过本次定时触发",
                        now: now,
                        scheduledFor: plan.scheduledFor,
                        coalescedOccurrences: plan.missedOccurrences,
                        triggerNote: plan.triggerNote,
                    )
                    try? store.save(run)
                    saveState(
                        workflowID: definition.id,
                        schedule: schedule,
                        nextFireAt: plan.nextFireAt,
                        now: now,
                        lastRunID: run.id,
                        lastTriggeredAt: now,
                        store: store,
                    )
                }
            }
            // 宿主重启后恢复仍在运行或等待审批的定时运行；应用只负责手动运行。
            for run in store.runs() where run.effectiveTrigger == .schedule && run.status.isActive {
                holds = true
                if drives[run.id] == nil {
                    drive(runID: run.id, projectName: projectName, host: host)
                }
            }
        }
        // 运行已经暂停、取消、结束或被删除：停掉对应的驱动任务。
        for (runID, projectName) in Array(driveProjects) {
            guard let store = makeStore(for: projectName), let run = store.run(id: runID), run.status.isActive else {
                stopDrive(runID: runID)
                continue
            }
            holds = true
        }
        return holds || !drives.isEmpty
    }

    private func saveState(
        workflowID: UUID,
        schedule: WorkflowSchedule,
        nextFireAt: Date?,
        now: Date,
        lastRunID: UUID?,
        lastTriggeredAt: Date?,
        store: WorkflowStore,
    ) {
        let state = WorkflowScheduleState(
            workflowID: workflowID,
            schedule: schedule,
            nextFireAt: nextFireAt,
            updatedAt: now,
            lastRunID: lastRunID,
            lastTriggeredAt: lastTriggeredAt,
        )
        try? store.saveScheduleState(state)
    }

    // MARK: 驱动

    private enum StepOutcome: Equatable {
        case finished
        case stopped
        case failed(String)
    }

    private func drive(runID: UUID, projectName: String, host: SessionHost) {
        guard drives[runID] == nil else { return }
        let token = UUID()
        driveTokens[runID] = token
        driveProjects[runID] = projectName
        drives[runID] = Task { [weak self, host] in
            guard let self else { return }
            await self.loop(runID: runID, projectName: projectName, host: host)
            await self.driveEnded(runID: runID, token: token)
        }
    }

    private func driveEnded(runID: UUID, token: UUID) {
        guard driveTokens[runID] == token else { return }
        drives[runID] = nil
        driveTokens[runID] = nil
        driveProjects[runID] = nil
    }

    private func stopDrive(runID: UUID) {
        drives[runID]?.cancel()
        drives[runID] = nil
        driveTokens[runID] = nil
        driveProjects[runID] = nil
    }

    @discardableResult
    private func persist(_ run: WorkflowRun, store: WorkflowStore) -> Bool {
        do {
            try store.save(run)
            return true
        } catch {
            return false
        }
    }

    private func loop(runID: UUID, projectName: String, host: SessionHost) async {
        guard let store = makeStore(for: projectName) else { return }
        while !Task.isCancelled {
            guard var run = store.run(id: runID), run.status.isActive,
                  run.effectiveTrigger == .schedule
            else { return }
            guard let definition = store.definition(id: run.workflowID), definition.projectName == projectName else {
                if WorkflowEngine.failRun(run: &run, reason: "工作流定义已被删除或不属于这个项目。", now: Date()) {
                    _ = persist(run, store: store)
                }
                return
            }
            if let index = run.currentStepIndex {
                guard run.steps.indices.contains(index), run.steps[index].status.isActive else {
                    if WorkflowEngine.interrupt(run: &run, now: Date()) {
                        _ = persist(run, store: store)
                    }
                    return
                }
                guard let sessionID = run.steps[index].agentSessionID, let taskID = run.steps[index].taskID else {
                    if WorkflowEngine.interrupt(run: &run, now: Date()) {
                        _ = persist(run, store: store)
                    }
                    return
                }
                let outcome = await follow(
                    runID: runID,
                    projectName: projectName,
                    index: index,
                    sessionID: sessionID,
                    taskID: TaskID(taskID),
                    from: EventSeq(run.steps[index].lastSeq),
                    host: host,
                )
                if outcome == .stopped { return }
                continue
            }
            guard run.status == .running else {
                if WorkflowEngine.interrupt(run: &run, now: Date()) {
                    _ = persist(run, store: store)
                }
                return
            }
            let action: WorkflowAction
            do {
                action = try WorkflowEngine.nextAction(run: &run, definition: definition, now: Date())
            } catch {
                if WorkflowEngine.failRun(run: &run, reason: error.localizedDescription, now: Date()) {
                    _ = persist(run, store: store)
                }
                return
            }
            guard case let .run(index, prompt) = action else {
                _ = persist(run, store: store)
                return
            }
            guard persist(run, store: store) else { return }
            let title = "\(run.workflowName) · \(run.steps[index].title)"
            switch await openAndFollow(
                runID: runID,
                projectName: projectName,
                index: index,
                prompt: prompt,
                title: title,
                host: host,
            ) {
            case .stopped:
                return
            case let .failed(message):
                if var latest = store.run(id: runID), latest.status.isActive {
                    _ = WorkflowEngine.failStep(run: &latest, index: index, reason: message, now: Date())
                    _ = persist(latest, store: store)
                }
                return
            case .finished:
                continue
            }
        }
    }

    /// 读取主应用同步的设置快照；缺失或读不出来时退回严格默认值。
    private func readHostSettings() -> WorkflowHostSettings {
        let url = root.appendingPathComponent(".host-settings.json")
        guard let data = try? Data(contentsOf: url) else { return .strictDefault }
        guard let settings = try? JSONDecoder().decode(WorkflowHostSettings.self, from: data) else {
            return .strictDefault
        }
        return settings
    }

    /// 按与手动运行相同的审批模式、屏幕询问与工具权限策略打开一步的无头会话。
    private func openAndFollow(
        runID: UUID,
        projectName: String,
        index: Int,
        prompt: String,
        title: String,
        host: SessionHost,
    ) async -> StepOutcome {
        guard let store = makeStore(for: projectName) else { return .stopped }
        let settings = readHostSettings()
        let request = AgentOpenRequest(
            projectName: projectName,
            provider: settings.provider,
            accountID: settings.accountID,
            model: settings.model,
            modelDefaults: settings.modelDefaults,
            approvalMode: settings.approvalMode,
            asksBeforeScreen: settings.asksBeforeScreen,
            allowsUnlock: settings.allowsUnlock,
            reasoningEffort: settings.reasoningEffort,
            serviceTier: settings.serviceTier,
            modelParameters: settings.modelParameters,
            promptInjection: settings.promptInjection,
            mcpServers: settings.mcpServers,
            modelLimits: settings.modelLimits,
            prompt: prompt,
            runMode: .build,
            closeWhenFinished: true,
            title: title,
            toolPolicies: settings.toolPoliciesWire,
        )
        let wire: WireRequest
        do {
            wire = try WireRequest(request)
        } catch {
            return .failed(error.localizedDescription)
        }
        let reply = await Dispatcher.handle(
            HostRequest(request: wire, descriptors: [], caller: .app),
            host: host,
        )
        let opened: AgentOpenResponse
        switch reply.0.result {
        case let .success(data):
            do {
                opened = try JSONCoding.decode(AgentOpenResponse.self, from: data)
            } catch {
                return .failed("无法读取会话打开结果。")
            }
        case let .failure(error):
            if Task.isCancelled { return .stopped }
            return .failed(error.message)
        }
        guard var run = store.run(id: runID), run.status == .running, run.currentStepIndex == index,
              WorkflowEngine.attachSession(
                  run: &run,
                  index: index,
                  sessionID: opened.sessionID,
                  taskID: opened.task.taskID.rawValue,
                  now: Date(),
              )
        else {
            await abort(sessionID: opened.sessionID, taskID: opened.task.taskID, host: host)
            return .stopped
        }
        guard persist(run, store: store) else {
            await abort(sessionID: opened.sessionID, taskID: opened.task.taskID, host: host)
            return .stopped
        }
        return await follow(
            runID: runID,
            projectName: projectName,
            index: index,
            sessionID: opened.sessionID,
            taskID: opened.task.taskID,
            from: .start,
            host: host,
        )
    }

    private func abort(sessionID: String, taskID: TaskID, host: SessionHost) async {
        guard let wire = try? WireRequest(AgentAbortRequest(sessionID: sessionID, expectedTask: taskID)) else { return }
        _ = await Dispatcher.handle(
            HostRequest(request: wire, descriptors: [], caller: .app),
            host: host,
        )
    }

    /// 跟随一步的会话任务：只读事件、记录待审批与游标；审批决定仍由用户在应用里给出。
    private func follow(
        runID: UUID,
        projectName: String,
        index: Int,
        sessionID: String,
        taskID: TaskID,
        from start: EventSeq,
        host: SessionHost,
    ) async -> StepOutcome {
        guard let store = makeStore(for: projectName) else { return .stopped }
        var cursor = start
        var lastOutput: String?
        if let savedRun = store.run(id: runID), savedRun.steps.indices.contains(index) {
            lastOutput = savedRun.steps[index].output
        }
        var errorMessage: String?
        var pending: [String: WorkflowApproval] = [:]
        if let run = store.run(id: runID), run.steps.indices.contains(index),
           let saved = run.steps[index].pendingApproval
        {
            pending[saved.id] = saved
        }
        var finalState: TaskState = .running

        while !Task.isCancelled {
            guard let current = store.run(id: runID), current.status.isActive else { return .stopped }
            guard current.currentStepIndex == index, current.steps.indices.contains(index),
                  current.steps[index].agentSessionID == sessionID
            else { return .stopped }
            let batch: TaskEventBatch
            do {
                batch = try await host.registry.attach(
                    taskID,
                    as: .agentAttach,
                    afterSeq: cursor,
                    waitMilliseconds: 15000,
                )
            } catch let error as ApelinError where error.code == .notFound {
                if var run = store.run(id: runID), run.status.isActive {
                    if WorkflowEngine.interrupt(run: &run, now: Date()) {
                        _ = persist(run, store: store)
                    }
                }
                return .stopped
            } catch is CancellationError {
                return .stopped
            } catch {
                if Task.isCancelled { return .stopped }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            if Task.isCancelled { return .stopped }

            finalState = batch.state
            if batch.lastSeq > cursor { cursor = batch.lastSeq }
            for event in batch.events {
                switch event.kind {
                case "message":
                    if let text = event.payload?["text"]?.stringValue, !text.isEmpty {
                        lastOutput = text
                    }
                case "error":
                    if let message = event.payload?["message"]?.stringValue, !message.isEmpty {
                        errorMessage = message
                    }
                case "approvalRequested":
                    if let approval = Self.approval(from: event.payload) {
                        pending[approval.id] = approval
                    }
                case "approvalResolved":
                    if let id = event.payload?["approvalID"]?.stringValue {
                        pending.removeValue(forKey: id)
                    }
                default:
                    break
                }
            }

            guard var current = store.run(id: runID), current.status.isActive,
                  current.currentStepIndex == index, current.steps.indices.contains(index),
                  current.steps[index].agentSessionID == sessionID
            else { return .stopped }
            let before = current
            _ = WorkflowEngine.recordSeq(run: &current, index: index, seq: cursor.rawValue, now: Date())
            if let output = lastOutput, current.steps[index].output != output {
                current.steps[index].output = output
            }
            if let existing = current.steps[index].pendingApproval, pending[existing.id] == nil {
                _ = WorkflowEngine.resolveApproval(run: &current, index: index, approvalID: existing.id, now: Date())
            }
            let hadApproval = current.steps[index].pendingApproval != nil
            if current.steps[index].pendingApproval == nil,
               let next = pending.values.sorted(by: { $0.id < $1.id }).first
            {
                _ = WorkflowEngine.requestApproval(run: &current, index: index, approval: next, now: Date())
            }
            let newlyWaiting = !hadApproval ? current.steps[index].pendingApproval : nil
            if current != before {
                _ = persist(current, store: store)
                if let newlyWaiting {
                    postApprovalNotice(run: current, approval: newlyWaiting, sessionID: sessionID)
                }
            }
            if batch.finished { break }
        }
        guard !Task.isCancelled else { return .stopped }
        guard var run = store.run(id: runID),
              run.status.isActive, run.currentStepIndex == index, run.steps.indices.contains(index),
              run.steps[index].agentSessionID == sessionID
        else { return .stopped }
        switch finalState {
        case .succeeded:
            let output = (lastOutput ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            _ = WorkflowEngine.completeStep(run: &run, index: index, output: output, now: Date())
        case .failed:
            _ = WorkflowEngine.failStep(
                run: &run,
                index: index,
                reason: errorMessage ?? "智能体运行失败。",
                now: Date(),
            )
        case .cancelled:
            _ = WorkflowEngine.failStep(run: &run, index: index, reason: "智能体会话已被取消。", now: Date())
        case .interrupted:
            _ = WorkflowEngine.failStep(run: &run, index: index, reason: "智能体会话已中断。", now: Date())
        default:
            _ = WorkflowEngine.failStep(run: &run, index: index, reason: "智能体会话意外结束。", now: Date())
        }
        _ = persist(run, store: store)
        return .finished
    }

    private func postApprovalNotice(run: WorkflowRun, approval: WorkflowApproval, sessionID: String) {
        let tool = approval.tool.isEmpty ? "操作" : approval.tool
        let reason = approval.reason.isEmpty ? "需要你的审批" : approval.reason
        let notice = AgentNotice(
            identifier: "workflow.\(run.id.uuidString.lowercased()).\(approval.id)",
            sessionID: sessionID,
            title: .verbatim("工作流等待审批：\(run.workflowName)"),
            subtitle: .verbatim(tool),
            body: .verbatim(reason),
        )
        poster?.post(notice)
    }

    private static func approval(from payload: JSONValue?) -> WorkflowApproval? {
        guard let payload, let id = payload["approvalID"]?.stringValue, !id.isEmpty else { return nil }
        let tool = payload["tool"]?.stringValue ?? ""
        let reason = payload["reason"]?.stringValue ?? ""
        let arguments = payload["arguments"]?.stringValue ?? ""
        let root = AgentApprovals.isRootRequest(payload)
        let asksQuestion = payload["detail"]?[AgentQuestionRules.detailKey] != nil
            || payload["detail"]?[AgentRunModeRules.detailKey] != nil
        return WorkflowApproval(
            id: id,
            tool: tool,
            reason: reason,
            arguments: arguments,
            runsAsRoot: root,
            isQuestion: asksQuestion,
        )
    }
}
