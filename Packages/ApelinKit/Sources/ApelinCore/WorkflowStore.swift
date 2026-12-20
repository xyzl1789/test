import Darwin
import Foundation

/// 写入文件后要归属的用户与组。会话宿主以 root 写入主应用的共享工作流目录时
/// 使用 mobile（501:501），这样主应用仍能改写或删除这些文件。
public struct WorkflowFileOwner: Sendable, Equatable {
    public var uid: UInt32
    public var gid: UInt32

    public init(uid: UInt32, gid: UInt32) {
        self.uid = uid
        self.gid = gid
    }
}

public enum WorkflowStoreError: Error, Equatable, LocalizedError, Sendable {
    case invalidProject(String)
    case wrongProject
    case invalidDefinition(WorkflowValidationError)
    case invalidRun
    case tooLarge
    case io

    public var errorDescription: String? {
        switch self {
        case let .invalidProject(name):
            return "项目名「\(name)」无效，工作流无法保存。"
        case .wrongProject:
            return "这份记录属于其他项目，当前项目的存储拒绝读写。"
        case let .invalidDefinition(error):
            return error.errorDescription ?? "工作流定义无效。"
        case .invalidRun:
            return "运行记录无效。"
        case .tooLarge:
            return "工作流记录超过大小上限。"
        case .io:
            return "无法读写工作流记录。"
        }
    }
}

/// 按项目隔离的工作流存储：`<root>/<项目文件夹名>/definitions/<id>.json`
/// 与 `<root>/<项目文件夹名>/runs/<id>.json`。一个项目的存储只能读写
/// `projectName` 相同的定义与运行记录，别的项目同名文件不会被读到，也不会被改写。
///
/// 读不出来的单个文件会改名留档（`UnreadableFile.setAside`），不会让下一次保存
/// 用空内容覆盖它；其他可读的记录照常返回。
public struct WorkflowStore: Sendable {
    public static let maximumDefinitionBytes = 512 * 1024
    public static let maximumRunBytes = 4 * 1024 * 1024
    public static let maximumRunsPerWorkflow = 50

    public let root: URL
    public let projectName: String
    public let fileOwner: WorkflowFileOwner?

    public init(root: URL, projectName: String, fileOwner: WorkflowFileOwner? = nil) throws {
        guard ProjectName.validate(projectName) == nil else {
            throw WorkflowStoreError.invalidProject(projectName)
        }
        self.root = root
        self.projectName = projectName
        self.fileOwner = fileOwner
    }

    public var projectDirectory: URL {
        root.appendingPathComponent(projectName, isDirectory: true)
    }

    private var definitionsDirectory: URL {
        projectDirectory.appendingPathComponent("definitions", isDirectory: true)
    }

    private var runsDirectory: URL {
        projectDirectory.appendingPathComponent("runs", isDirectory: true)
    }

    private var schedulesDirectory: URL {
        projectDirectory.appendingPathComponent("schedules", isDirectory: true)
    }

    /// 主应用保存定时配置前调用，提前建好本项目的作用域目录（含调度状态目录），
    /// 让会话宿主之后写入运行记录与调度状态时不必自己新建目录。
    public func ensureProjectDirectories() throws {
        try ensureDirectory(definitionsDirectory)
        try ensureDirectory(runsDirectory)
        try ensureDirectory(schedulesDirectory)
    }

    // MARK: 定义

    /// 这个项目里所有可读的工作流定义，最近修改的在前。
    public func definitions() -> [WorkflowDefinition] {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: definitionsDirectory.path) else { return [] }
        var result: [WorkflowDefinition] = []
        for name in names.sorted() where name.hasSuffix(".json") {
            let url = definitionsDirectory.appendingPathComponent(name)
            guard let definition = readDefinition(at: url) else { continue }
            result.append(definition)
        }
        return result.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.name < rhs.name
        }
    }

    public func definition(id: UUID) -> WorkflowDefinition? {
        let url = definitionsDirectory.appendingPathComponent(Self.fileName(id))
        return readDefinition(at: url)
    }

    public func save(_ definition: WorkflowDefinition) throws {
        guard definition.projectName == projectName else { throw WorkflowStoreError.wrongProject }
        do {
            try WorkflowEngine.validate(definition)
        } catch let error as WorkflowValidationError {
            throw WorkflowStoreError.invalidDefinition(error)
        } catch {
            throw WorkflowStoreError.io
        }
        try ensureDirectory(definitionsDirectory)
        let data: Data
        do {
            data = try JSONEncoder().encode(definition)
        } catch {
            throw WorkflowStoreError.io
        }
        guard data.count <= Self.maximumDefinitionBytes else { throw WorkflowStoreError.tooLarge }
        let url = definitionsDirectory.appendingPathComponent(Self.fileName(definition.id))
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw WorkflowStoreError.io
        }
        applyOwner(to: url)
    }

    public func deleteDefinition(id: UUID) throws {
        let url = definitionsDirectory.appendingPathComponent(Self.fileName(id))
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw WorkflowStoreError.io
        }
    }

    private func readDefinition(at url: URL) -> WorkflowDefinition? {
        guard let data = try? Data(contentsOf: url) else {
            UnreadableFile.setAside(url)
            return nil
        }
        guard data.count <= Self.maximumDefinitionBytes,
              let definition = try? JSONDecoder().decode(WorkflowDefinition.self, from: data),
              definition.projectName == projectName,
              definition.id.uuidString.lowercased() == url.deletingPathExtension().lastPathComponent.lowercased()
        else {
            UnreadableFile.setAside(url)
            return nil
        }
        return definition
    }

    // MARK: 运行记录

    /// 这个项目里所有可读的运行记录，最新创建的在前。
    public func runs() -> [WorkflowRun] {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: runsDirectory.path) else { return [] }
        var result: [WorkflowRun] = []
        for name in names.sorted() where name.hasSuffix(".json") {
            let url = runsDirectory.appendingPathComponent(name)
            guard let run = readRun(at: url) else { continue }
            result.append(run)
        }
        return result.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    public func runs(workflowID: UUID) -> [WorkflowRun] {
        runs().filter { $0.workflowID == workflowID }
    }

    public func activeRuns() -> [WorkflowRun] {
        runs().filter { $0.status.isActive }
    }

    public func run(id: UUID) -> WorkflowRun? {
        readRun(at: runsDirectory.appendingPathComponent(Self.fileName(id)))
    }

    public func save(_ run: WorkflowRun) throws {
        guard run.projectName == projectName else { throw WorkflowStoreError.wrongProject }
        guard run.version == WorkflowRun.currentVersion,
              run.steps.count <= WorkflowEngine.maximumSteps
        else { throw WorkflowStoreError.invalidRun }
        try ensureDirectory(runsDirectory)
        let data: Data
        do {
            data = try JSONEncoder().encode(run)
        } catch {
            throw WorkflowStoreError.io
        }
        guard data.count <= Self.maximumRunBytes else { throw WorkflowStoreError.tooLarge }
        let url = runsDirectory.appendingPathComponent(Self.fileName(run.id))
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw WorkflowStoreError.io
        }
        applyOwner(to: url)
        pruneRuns(workflowID: run.workflowID)
    }

    public func deleteRun(id: UUID) throws {
        let url = runsDirectory.appendingPathComponent(Self.fileName(id))
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw WorkflowStoreError.io
        }
    }

    private func readRun(at url: URL) -> WorkflowRun? {
        guard let data = try? Data(contentsOf: url) else {
            UnreadableFile.setAside(url)
            return nil
        }
        guard data.count <= Self.maximumRunBytes,
              let run = try? JSONDecoder().decode(WorkflowRun.self, from: data),
              run.projectName == projectName,
              run.version == WorkflowRun.currentVersion,
              run.steps.count <= WorkflowEngine.maximumSteps,
              run.id.uuidString.lowercased() == url.deletingPathExtension().lastPathComponent.lowercased()
        else {
            UnreadableFile.setAside(url)
            return nil
        }
        return run
    }

    /// 同一个工作流只保留最近 `maximumRunsPerWorkflow` 条记录；只清理已结束的旧记录，
    /// 正在运行、暂停或中断的记录不清理。
    private func pruneRuns(workflowID: UUID) {
        let all = runs(workflowID: workflowID)
        guard all.count > Self.maximumRunsPerWorkflow else { return }
        let excess = all.count - Self.maximumRunsPerWorkflow
        let removable = all.filter { $0.status.isTerminal }.sorted { $0.createdAt < $1.createdAt }
        for run in removable.prefix(excess) {
            let url = runsDirectory.appendingPathComponent(Self.fileName(run.id))
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: 调度状态

    /// 这个项目里所有可读的定时调度状态。
    public func scheduleStates() -> [WorkflowScheduleState] {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: schedulesDirectory.path) else { return [] }
        var result: [WorkflowScheduleState] = []
        for name in names.sorted() where name.hasSuffix(".json") {
            let url = schedulesDirectory.appendingPathComponent(name)
            guard let state = readScheduleState(at: url) else { continue }
            result.append(state)
        }
        return result
    }

    public func scheduleState(workflowID: UUID) -> WorkflowScheduleState? {
        readScheduleState(at: schedulesDirectory.appendingPathComponent(Self.fileName(workflowID)))
    }

    public func saveScheduleState(_ state: WorkflowScheduleState) throws {
        try ensureDirectory(schedulesDirectory)
        let data: Data
        do {
            data = try JSONEncoder().encode(state)
        } catch {
            throw WorkflowStoreError.io
        }
        guard data.count <= Self.maximumDefinitionBytes else { throw WorkflowStoreError.tooLarge }
        let url = schedulesDirectory.appendingPathComponent(Self.fileName(state.workflowID))
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw WorkflowStoreError.io
        }
        applyOwner(to: url)
    }

    public func deleteScheduleState(workflowID: UUID) throws {
        let url = schedulesDirectory.appendingPathComponent(Self.fileName(workflowID))
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw WorkflowStoreError.io
        }
    }

    private func readScheduleState(at url: URL) -> WorkflowScheduleState? {
        guard let data = try? Data(contentsOf: url) else {
            UnreadableFile.setAside(url)
            return nil
        }
        guard data.count <= Self.maximumRunBytes,
              let state = try? JSONDecoder().decode(WorkflowScheduleState.self, from: data),
              state.workflowID.uuidString.lowercased() == url.deletingPathExtension().lastPathComponent.lowercased()
        else {
            UnreadableFile.setAside(url)
            return nil
        }
        return state
    }

    // MARK: 目录

    /// `root` 下已有的项目作用域目录名（已通过项目名校验），供启动时逐项目恢复。
    public static func projectNames(root: URL) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        return names.filter { ProjectName.validate($0) == nil }.sorted()
    }

    private func ensureDirectory(_ url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: nil)
        } catch {
            throw WorkflowStoreError.io
        }
        applyOwnerToLevels(endingAt: url)
    }

    /// 给 `root` 到 `url` 的每一级目录设置属主；只在配置了 `fileOwner` 时执行。
    private func applyOwnerToLevels(endingAt url: URL) {
        guard let owner = fileOwner else { return }
        let rootPath = root.standardizedFileURL.path
        let targetPath = url.standardizedFileURL.path
        guard targetPath == rootPath || targetPath.hasPrefix(rootPath + "/") else { return }
        var current = rootPath
        _ = chown(current, uid_t(owner.uid), gid_t(owner.gid))
        guard targetPath != rootPath else { return }
        let suffix = String(targetPath.dropFirst(rootPath.count + 1))
        for component in suffix.split(separator: "/") {
            current += "/" + component
            _ = chown(current, uid_t(owner.uid), gid_t(owner.gid))
        }
    }

    private func applyOwner(to url: URL) {
        guard let owner = fileOwner else { return }
        _ = chown(url.path, uid_t(owner.uid), gid_t(owner.gid))
    }

    private static func fileName(_ id: UUID) -> String {
        id.uuidString.lowercased() + ".json"
    }
}
