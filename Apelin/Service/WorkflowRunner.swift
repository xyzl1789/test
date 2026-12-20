import ApelinCore
import ApelinProtocol
import Foundation
import UserNotifications

extension Notification.Name {
    /// 工作流定义或运行记录变了：工作流页面据此重新读取。
    static let workflowChanged = Notification.Name("com.xyzl.apelin.test.workflowChanged")
}

enum WorkflowRunnerError: Error, Equatable, LocalizedError {
    case missingDefinition
    case missingRun
    case invalidState
    case activeRun

    var errorDescription: String? {
        switch self {
        case .missingDefinition:
            return "工作流定义不存在或已被删除。"
        case .missingRun:
            return "运行记录不存在。"
        case .invalidState:
            return "当前运行状态不允许这个操作。"
        case .activeRun:
            return "这个工作流还有未结束的运行（运行中、暂停或中断），请先取消它再删除。"
        }
    }
}

/// 应用侧的工作流运行器：逐步打开无头智能体会话执行每个步骤，沿用现有审批模式与
/// 工具权限策略（绝不自动批准），把每一步的状态、输出与待审批请求持久化到项目作用域，
/// 并在应用重启后重新跟随仍在运行的任务或把无法跟随的运行标记为已中断。
@MainActor
final class WorkflowRunner {
    static let shared = WorkflowRunner()

    private let root: URL
    private var stores: [String: WorkflowStore] = [:]
    private var drives: [UUID: Task<Void, Never>] = [:]
    private var driveTokens: [UUID: UUID] = [:]
    private var didRestore = false
    private var settingsObservers: [NSObjectProtocol] = []

    init(root: URL = DataFolder.app.root.appendingPathComponent("Workflows", isDirectory: true)) {
        self.root = root
    }

    // MARK: 存储

    func storage(for projectName: String) -> WorkflowStore? {
        if let existing = stores[projectName] { return existing }
        guard let created = try? WorkflowStore(root: root, projectName: projectName) else { return nil }
        stores[projectName] = created
        return created
    }

    func definitions(for projectName: String) -> [WorkflowDefinition] {
        storage(for: projectName)?.definitions() ?? []
    }

    func saveDefinition(_ definition: WorkflowDefinition) throws {
        guard let store = storage(for: definition.projectName) else {
            throw WorkflowStoreError.invalidProject(definition.projectName)
        }
        let previous = store.definition(id: definition.id)
        var updated = definition
        updated.updatedAt = Date()
        try? store.ensureProjectDirectories()
        try store.save(updated)
        // 定时配置变了（包括关闭或编辑时间/时区）：旧的调度游标作废，宿主下一次
        // 检查时从保存时刻重新起算，不会按旧计划补跑。
        if previous?.schedule != updated.schedule {
            try? store.deleteScheduleState(workflowID: updated.id)
        }
        syncHostSettings()
        if updated.schedule?.isEnabled == true {
            wakeHost()
        }
        notify(projectName: updated.projectName)
    }

    /// 启用了定时的工作流需要会话宿主保持运行才能到点触发：发一个轻量请求唤醒它，
    /// 宿主启动后调度器会读取定义、记录下次触发时间并保持存活。
    private func wakeHost() {
        Task {
            _ = try? await ApelinService.app.send(AgentListRequest())
        }
    }

    func deleteDefinition(_ definition: WorkflowDefinition) throws {
        guard let store = storage(for: definition.projectName) else {
            throw WorkflowStoreError.invalidProject(definition.projectName)
        }
        let unfinished = store.runs(workflowID: definition.id).contains {
            $0.status.isActive || $0.status.canResume
        }
        if unfinished { throw WorkflowRunnerError.activeRun }
        try store.deleteDefinition(id: definition.id)
        // 工作流删掉后调度状态一并清掉，宿主不会再有可触发的工作流。
        try? store.deleteScheduleState(workflowID: definition.id)
        notify(projectName: definition.projectName)
    }

    /// 某个工作流的调度状态（由会话宿主持久化）：下次触发时间与最近一次触发。
    func scheduleState(workflowID: UUID, projectName: String) -> WorkflowScheduleState? {
        storage(for: projectName)?.scheduleState(workflowID: workflowID)
    }

    func runs(for projectName: String, workflowID: UUID? = nil) -> [WorkflowRun] {
        guard let store = storage(for: projectName) else { return [] }
        if let workflowID { return store.runs(workflowID: workflowID) }
        return store.runs()
    }

    func run(id: UUID, projectName: String) -> WorkflowRun? {
        storage(for: projectName)?.run(id: id)
    }

    // MARK: 运行控制

    @discardableResult
    func start(definition: WorkflowDefinition, inputs: [String: String]) throws -> WorkflowRun {
        guard let store = storage(for: definition.projectName) else {
            throw WorkflowStoreError.invalidProject(definition.projectName)
        }
        syncHostSettings()
        let run = try WorkflowEngine.start(definition: definition, inputs: inputs, now: Date(), trigger: .manual)
        try store.save(run)
        notify(projectName: run.projectName)
        drive(runID: run.id, projectName: run.projectName)
        return run
    }

    func resume(runID: UUID, projectName: String) throws {
        guard let store = storage(for: projectName), var run = store.run(id: runID) else {
            throw WorkflowRunnerError.missingRun
        }
        guard WorkflowEngine.resume(run: &run, now: Date()) else { throw WorkflowRunnerError.invalidState }
        try store.save(run)
        notify(projectName: projectName)
        // 定时触发的运行由会话宿主驱动；主应用只把状态改回运行中，宿主下一次
        // 检查会接手，避免两处同时驱动同一次运行。
        guard run.effectiveTrigger == .manual else { return }
        drive(runID: runID, projectName: projectName)
    }

    func pause(runID: UUID, projectName: String) throws {
        guard let store = storage(for: projectName), var run = store.run(id: runID) else {
            throw WorkflowRunnerError.missingRun
        }
        let active = activeTarget(in: run)
        guard WorkflowEngine.pause(run: &run, now: Date()) else { throw WorkflowRunnerError.invalidState }
        try store.save(run)
        stopDrive(runID: runID)
        disableSchedule(workflowID: run.workflowID, projectName: projectName)
        if let active { abort(sessionID: active.sessionID, taskID: active.taskID) }
        notify(projectName: projectName)
    }

    func cancel(runID: UUID, projectName: String) throws {
        guard let store = storage(for: projectName), var run = store.run(id: runID) else {
            throw WorkflowRunnerError.missingRun
        }
        let active = activeTarget(in: run)
        guard WorkflowEngine.cancel(run: &run, now: Date()) else { throw WorkflowRunnerError.invalidState }
        try store.save(run)
        stopDrive(runID: runID)
        disableSchedule(workflowID: run.workflowID, projectName: projectName)
        if let active { abort(sessionID: active.sessionID, taskID: active.taskID) }
        notify(projectName: projectName)
    }

    /// 暂停或取消运行后同步停止这个工作流的定时触发：把定义里的定时标记为暂停
    /// 并删掉调度状态，宿主下一次检查就不会再触发；编辑页可以重新开启。
    private func disableSchedule(workflowID: UUID, projectName: String) {
        guard let store = storage(for: projectName),
              var definition = store.definition(id: workflowID),
              var schedule = definition.schedule, schedule.isEnabled
        else { return }
        schedule.isEnabled = false
        definition.schedule = schedule
        definition.updatedAt = Date()
        try? store.save(definition)
        try? store.deleteScheduleState(workflowID: workflowID)
        syncHostSettings()
    }

    /// 把用户对某一步审批的决定交给会话宿主。工作流运行器从不替用户决定：
    /// 这里只转发界面上按下的批准或拒绝；以 root 运行的命令需要界面先通过设备所有者验证。
    func approve(
        runID: UUID,
        projectName: String,
        approvalID: String,
        decision: ApprovalDecision,
        ownerVerified: Bool? = nil,
        note: String? = nil,
    ) async throws {
        guard let store = storage(for: projectName), let run = store.run(id: runID) else {
            throw WorkflowRunnerError.missingRun
        }
        guard let index = run.currentStepIndex, run.steps.indices.contains(index),
              let sessionID = run.steps[index].agentSessionID
        else { throw WorkflowRunnerError.invalidState }
        try await ApelinService.app.agentApprove(
            sessionID: sessionID,
            approvalID: approvalID,
            decision: decision,
            scope: .once,
            ownerVerified: ownerVerified,
            note: note,
        )
    }

    /// 应用启动时恢复：对所有项目里仍处于活动状态的手动运行重新跟随其会话任务。
    /// 定时触发的运行由会话宿主驱动，主应用不重复跟随。
    func restore() {
        guard !didRestore else { return }
        didRestore = true
        installSettingsObservers()
        syncHostSettings()
        for projectName in WorkflowStore.projectNames(root: root) {
            guard let store = storage(for: projectName) else { continue }
            for run in store.activeRuns() where run.effectiveTrigger == .manual {
                drive(runID: run.id, projectName: projectName)
            }
        }
        // 应用启动时如果有启用的定时工作流，唤醒宿主接管调度；
        // 全部关闭时宿主会在空闲后自行退出。
        let hasEnabledSchedule = WorkflowStore.projectNames(root: root).contains { projectName in
            storage(for: projectName)?.definitions().contains { $0.schedule?.isEnabled == true } ?? false
        }
        if hasEnabledSchedule {
            wakeHost()
        }
    }

    /// 页面打开时调用：确保仍在活动的手动运行有跟随任务。
    func ensureDriving(runID: UUID, projectName: String) {
        guard let store = storage(for: projectName), let run = store.run(id: runID),
              run.status.isActive, run.effectiveTrigger == .manual
        else { return }
        drive(runID: runID, projectName: projectName)
    }

    /// 把最新的权限、工具策略与模型选择写成宿主可读的快照，供定时触发使用。
    func syncHostSettings() {
        let selection = ComposerModelSelection.current
        let settings = WorkflowHostSettings(
            approvalMode: AgentPermissions.mode,
            asksBeforeScreen: AgentPermissions.asksBeforeScreen,
            allowsUnlock: AgentPermissions.allowsUnlock,
            toolPolicies: AgentPermissions.toolPolicyStorageSnapshot,
            provider: selection?.provider,
            accountID: selection?.storeID,
            model: selection?.model,
            modelDefaults: Preferences.DefaultModels.wire,
            reasoningEffort: selection?.effort,
            serviceTier: selection?.tier,
            modelParameters: ModelParameters.values(
                for: selection?.provider,
                storeID: selection?.storeID,
                model: selection?.model,
            ).wire,
            modelLimits: selection?.limits,
            promptInjection: Preferences.PromptInjection.wire(for: selection?.model),
            mcpServers: Preferences.MCPServers.wire,
            updatedAt: Date(),
        )
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(settings)
            // 以点开头：ProjectName 拒绝前导点，目录枚举不会把它当成项目作用域。
            try data.write(to: root.appendingPathComponent(".host-settings.json"), options: .atomic)
        } catch {
            // 快照写不出去时宿主会退回严格默认值，不会放宽审批。
        }
    }

    private func installSettingsObservers() {
        guard settingsObservers.isEmpty else { return }
        let names: [Notification.Name] = [
            UserDefaults.didChangeNotification,
            .composerModelSelectionChanged,
            Preferences.DefaultModels.changed,
        ]
        for name in names {
            let observer = NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main,
            ) { [weak self] _ in
                Task { @MainActor in self?.syncHostSettings() }
            }
            settingsObservers.append(observer)
        }
    }

    // MARK: 驱动

    private enum StepOutcome: Equatable {
        /// 步骤已有结论（成功或失败已写入记录），外层循环继续下一步。
        case finished
        /// 被暂停、取消、中断，或任务已不存在；外层循环结束。
        case stopped
        /// 打开会话失败，需要把当前步骤记为失败。
        case failed(String)
    }

    private func drive(runID: UUID, projectName: String) {
        guard drives[runID] == nil else { return }
        let token = UUID()
        driveTokens[runID] = token
        drives[runID] = Task { [weak self] in
            await self?.loop(runID: runID, projectName: projectName)
            guard let self else { return }
            if driveTokens[runID] == token {
                drives[runID] = nil
                driveTokens[runID] = nil
            }
        }
    }

    private func stopDrive(runID: UUID) {
        drives[runID]?.cancel()
        drives[runID] = nil
        driveTokens[runID] = nil
    }

    private func activeTarget(in run: WorkflowRun) -> (sessionID: String, taskID: TaskID)? {
        guard let index = run.currentStepIndex, run.steps.indices.contains(index),
              let sessionID = run.steps[index].agentSessionID,
              let taskID = run.steps[index].taskID
        else { return nil }
        return (sessionID, TaskID(taskID))
    }

    private func abort(sessionID: String, taskID: TaskID) {
        Task {
            try? await ApelinService.app.agentAbort(sessionID: sessionID, expectedTask: taskID)
        }
    }

    private func notify(projectName: String) {
        NotificationCenter.default.post(
            name: .workflowChanged,
            object: nil,
            userInfo: ["projectName": projectName],
        )
    }

    @discardableResult
    private func persist(_ run: WorkflowRun, store: WorkflowStore, projectName: String) -> Bool {
        do {
            try store.save(run)
        } catch {
            notify(projectName: projectName)
            return false
        }
        notify(projectName: projectName)
        return true
    }

    private func loop(runID: UUID, projectName: String) async {
        guard let store = storage(for: projectName) else { return }
        while !Task.isCancelled {
            guard var run = store.run(id: runID), run.status.isActive,
                  run.effectiveTrigger == .manual
            else { return }
            guard let definition = store.definition(id: run.workflowID), definition.projectName == projectName else {
                if WorkflowEngine.failRun(run: &run, reason: "工作流定义已被删除或不属于这个项目。", now: Date()) {
                    _ = persist(run, store: store, projectName: projectName)
                }
                return
            }
            // 当前步骤已经打开了会话任务（重启后恢复，或正在等待审批）：重新跟随它。
            if let index = run.currentStepIndex {
                guard run.steps.indices.contains(index), run.steps[index].status.isActive else {
                    if WorkflowEngine.interrupt(run: &run, now: Date()) {
                        _ = persist(run, store: store, projectName: projectName)
                    }
                    return
                }
                guard let sessionID = run.steps[index].agentSessionID, let taskID = run.steps[index].taskID else {
                    // 在打开会话前被打断：记录为已中断，等用户继续时重新执行这一步。
                    if WorkflowEngine.interrupt(run: &run, now: Date()) {
                        _ = persist(run, store: store, projectName: projectName)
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
                )
                if outcome == .stopped { return }
                continue
            }
            guard run.status == .running else {
                // 等待审批却没有活动步骤，记录不自洽：标记中断让用户继续。
                if WorkflowEngine.interrupt(run: &run, now: Date()) {
                    _ = persist(run, store: store, projectName: projectName)
                }
                return
            }
            let action: WorkflowAction
            do {
                action = try WorkflowEngine.nextAction(run: &run, definition: definition, now: Date())
            } catch {
                if WorkflowEngine.failRun(run: &run, reason: error.localizedDescription, now: Date()) {
                    _ = persist(run, store: store, projectName: projectName)
                }
                return
            }
            guard case let .run(index, prompt) = action else {
                _ = persist(run, store: store, projectName: projectName)
                return
            }
            guard persist(run, store: store, projectName: projectName) else { return }
            let title = "\(run.workflowName) · \(run.steps[index].title)"
            switch await openAndFollow(runID: runID, projectName: projectName, index: index, prompt: prompt, title: title) {
            case .stopped:
                return
            case let .failed(message):
                if var latest = store.run(id: runID), latest.status.isActive {
                    _ = WorkflowEngine.failStep(run: &latest, index: index, reason: message, now: Date())
                    _ = persist(latest, store: store, projectName: projectName)
                }
                return
            case .finished:
                continue
            }
        }
    }

    /// 为一步打开无头会话（运行结束即关闭，不进入侧栏对话列表），沿用当前权限模式、
    /// 工具权限策略与模型选择，然后跟随它的任务事件直到这一步结束。
    private func openAndFollow(
        runID: UUID,
        projectName: String,
        index: Int,
        prompt: String,
        title: String,
    ) async -> StepOutcome {
        let selection = ComposerModelSelection.current
        let request = AgentOpenRequest(
            projectName: projectName,
            provider: selection?.provider,
            accountID: selection?.storeID,
            model: selection?.model,
            modelDefaults: Preferences.DefaultModels.wire,
            approvalMode: AgentPermissions.mode,
            asksBeforeScreen: AgentPermissions.asksBeforeScreen,
            allowsUnlock: AgentPermissions.allowsUnlock,
            reasoningEffort: selection?.effort,
            serviceTier: selection?.tier,
            modelParameters: ModelParameters.values(
                for: selection?.provider,
                storeID: selection?.storeID,
                model: selection?.model,
            ).wire,
            promptInjection: Preferences.PromptInjection.wire(for: selection?.model, project: projectName),
            mcpServers: Preferences.MCPServers.wire,
            modelLimits: selection?.limits,
            prompt: prompt,
            runMode: .build,
            closeWhenFinished: true,
            title: title,
            toolPolicies: AgentPermissions.toolPoliciesWire,
        )
        let opened: AgentOpenResponse
        do {
            opened = try await ApelinService.app.agentOpen(request)
        } catch {
            if Task.isCancelled { return .stopped }
            return .failed(error.readableMessage)
        }
        guard let store = storage(for: projectName), var run = store.run(id: runID) else {
            try? await ApelinService.app.agentAbort(sessionID: opened.sessionID, expectedTask: opened.task.taskID)
            return .stopped
        }
        guard run.status == .running, run.currentStepIndex == index,
              WorkflowEngine.attachSession(
                  run: &run,
                  index: index,
                  sessionID: opened.sessionID,
                  taskID: opened.task.taskID.rawValue,
                  now: Date(),
              )
        else {
            try? await ApelinService.app.agentAbort(sessionID: opened.sessionID, expectedTask: opened.task.taskID)
            return .stopped
        }
        guard persist(run, store: store, projectName: projectName) else {
            try? await ApelinService.app.agentAbort(sessionID: opened.sessionID, expectedTask: opened.task.taskID)
            return .stopped
        }
        return await follow(
            runID: runID,
            projectName: projectName,
            index: index,
            sessionID: opened.sessionID,
            taskID: opened.task.taskID,
            from: .start,
        )
    }

    /// 跟随一步的会话任务：读事件、记下待审批、保存游标；任务结束后把结果写回运行记录。
    private func follow(
        runID: UUID,
        projectName: String,
        index: Int,
        sessionID: String,
        taskID: TaskID,
        from start: EventSeq,
    ) async -> StepOutcome {
        guard let store = storage(for: projectName) else { return .stopped }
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
                batch = try await ApelinService.app.agentAttach(AgentAttachRequest(
                    taskID: taskID,
                    afterSeq: cursor,
                    waitMilliseconds: 15000,
                ))
            } catch let error as ApelinError where error.code == .notFound {
                // 会话任务已不存在（宿主重启或进程退出）：把运行标记为已中断，等用户继续。
                if var run = store.run(id: runID), run.status.isActive {
                    if WorkflowEngine.interrupt(run: &run, now: Date()) {
                        _ = persist(run, store: store, projectName: projectName)
                    }
                }
                return .stopped
            } catch is CancellationError {
                return .stopped
            } catch {
                if Task.isCancelled { return .stopped }
                // 连接暂时断开不结束步骤：等一会儿再试。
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
            if current.steps[index].pendingApproval == nil, let next = pending.values.sorted(by: { $0.id < $1.id }).first {
                _ = WorkflowEngine.requestApproval(run: &current, index: index, approval: next, now: Date())
            }
            let newlyWaiting = !hadApproval ? current.steps[index].pendingApproval : nil
            if current != before {
                _ = persist(current, store: store, projectName: projectName)
                if let newlyWaiting {
                    postApprovalNotice(workflowName: current.workflowName, approval: newlyWaiting, sessionID: sessionID)
                }
            }
            if batch.finished { break }
        }
        guard !Task.isCancelled else { return .stopped }
        guard let store = storage(for: projectName), var run = store.run(id: runID),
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
        _ = persist(run, store: store, projectName: projectName)
        return .finished
    }

    /// 工作流进入等待审批时通知用户：审批仍由用户在界面决定，不会被自动处理。
    private func postApprovalNotice(workflowName: String, approval: WorkflowApproval, sessionID: String) {
        ConversationNotices.shared.requestAuthorizationIfNeeded()
        let content = UNMutableNotificationContent()
        content.title = "工作流等待审批：\(workflowName)"
        let tool = approval.tool.isEmpty ? "操作" : approval.tool
        let reason = approval.reason.isEmpty ? "需要你的审批" : approval.reason
        content.body = "\(tool)：\(reason)"
        content.sound = .default
        content.threadIdentifier = sessionID
        content.userInfo = [
            ConversationNotices.linkKey: "com.xyzl.apelin.test.link://conversation/\(sessionID)",
        ]
        let identifier = "workflow.\(sessionID).\(approval.id)"
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: identifier, content: content, trigger: nil),
        ) { _ in }
    }

    /// 从 `approvalRequested` 事件的载荷取出要展示、要等用户决定的审批内容。
    private static func approval(from payload: JSONValue?) -> WorkflowApproval? {
        guard let payload, let id = payload["approvalID"]?.stringValue, !id.isEmpty else { return nil }
        let tool = payload["tool"]?.stringValue ?? ""
        let reason = payload["reason"]?.stringValue ?? ""
        let arguments = payload["arguments"]?.stringValue ?? ""
        let root = ApprovalCardText.isRoot(payload)
        let asksQuestion = ApprovalCardText.question(payload) != nil
            || ApprovalCardText.runModeSwitch(payload) != nil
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
