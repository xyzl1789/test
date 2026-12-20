import CryptoKit
import Darwin
import Foundation

/// 存放于应用数据目录，不在被操作的工作区内；持久化数据只保留项目身份和相对路径。
/// 所有修改持有项目级 flock，跨会话共用同一把锁；不提供直接覆盖工作区的接口。
public struct WorkspaceRollbackStore: Sendable {
    public enum FailurePoint: Sendable, Equatable {
        case afterSnapshotBeforeHistory
    }

    public let storageRoot: URL
    public let projectID: String
    private let failureInjector: (@Sendable (FailurePoint) throws -> Void)?
    public static let maximumEntries = 5000
    private static let maximumManifestBytes = 8 * 1024 * 1024

    public init(
        storageRoot: URL,
        projectID: String,
        failureInjector: (@Sendable (FailurePoint) throws -> Void)? = nil,
    ) {
        self.storageRoot = storageRoot
        self.projectID = projectID
        self.failureInjector = failureInjector
    }

    /// 只允许创建一次。重试可读取原边界，但不能把中断或损坏的记录清空重建。
    public func begin(sessionID: String, messageID: UUID) throws {
        try locked { directory in
            guard try loadTransaction(directory: directory) == nil else {
                throw Failure.refused("项目有未收尾的恢复事务，请先确认恢复或完成历史收尾")
            }
            var history = try loadHistory(directory: directory)
            if let saved = try load(directory, messageID: messageID) {
                try validate(saved, sessionID: sessionID, messageID: messageID)
                if !history.messages.contains(where: { $0.messageID == messageID && $0.sessionID == sessionID }) {
                    guard saved.complete, saved.entries.isEmpty, saved.unsupportedReasons.isEmpty else {
                        throw Failure.refused("消息快照缺少项目顺序记录且不是空的初始边界")
                    }
                    let retired = history.messages.count >= Self.maximumEntries ? history.messages.first : nil
                    let retiredSnapshot = try retired.map { try requiredSnapshot(directory: directory, sessionID: $0.sessionID, messageID: $0.messageID) }
                    if retired != nil { history.messages.removeFirst() }
                    history.messages.append(MessageBoundary(sessionID: sessionID, messageID: messageID))
                    history.revision = UUID()
                    try saveHistory(history, directory: directory)
                    if let retired {
                        if unlinkat(directory, Self.name(retired.messageID), 0) != 0, errno != ENOENT { throw Failure.io }
                        guard fsync(directory) == 0 else { throw Failure.io }
                        try collectUnusedObjects(candidates: Self.objectDigests(in: retiredSnapshot), history: history, directory: directory)
                    }
                }
                guard saved.complete else { throw Failure.refused("上次文件写入中断，快照未完成") }
                return
            }
            guard !history.messages.contains(where: { $0.messageID == messageID }) else {
                throw Failure.refused("项目日志中存在重复消息标识")
            }
            // 先保存不可变边界，再发布顺序；中断留下的孤立快照可安全补登。
            let snapshot = WorkspaceRollbackSnapshot(projectID: projectID, sessionID: sessionID, messageID: messageID)
            try save(snapshot, directory: directory)
            try failureInjector?(.afterSnapshotBeforeHistory)
            let retired = history.messages.count >= Self.maximumEntries ? history.messages.first : nil
            let retiredSnapshot = try retired.map { try requiredSnapshot(directory: directory, sessionID: $0.sessionID, messageID: $0.messageID) }
            if retired != nil { history.messages.removeFirst() }
            history.messages.append(MessageBoundary(sessionID: sessionID, messageID: messageID))
            history.revision = UUID()
            try saveHistory(history, directory: directory)
            if let retired {
                if unlinkat(directory, Self.name(retired.messageID), 0) != 0, errno != ENOENT { throw Failure.io }
                guard fsync(directory) == 0 else { throw Failure.io }
                try collectUnusedObjects(candidates: Self.objectDigests(in: retiredSnapshot), history: history, directory: directory)
            }
        }
    }

    public func snapshot(sessionID: String, messageID: UUID) throws -> WorkspaceRollbackSnapshot {
        try locked { directory in
            guard let snapshot = try load(directory, messageID: messageID) else {
                throw Failure.refused("这条消息没有受控文件快照")
            }
            try validate(snapshot, sessionID: sessionID, messageID: messageID)
            return snapshot
        }
    }

    /// Shell、插件或其他未接入受控写入的操作必须先登记，不能在命令失败时撤销证据。
    public func markUnsupported(sessionID: String, messageID: UUID, reason: String) throws {
        try locked { directory in
            guard try loadTransaction(directory: directory) == nil else {
                throw Failure.refused("项目正在恢复或等待历史收尾，未执行新的写入操作")
            }
            guard var snapshot = try load(directory, messageID: messageID) else {
                throw Failure.refused("缺少消息文件快照")
            }
            try validate(snapshot, sessionID: sessionID, messageID: messageID)
            guard snapshot.complete else { throw Failure.refused("快照含未完成写入") }
            if !snapshot.unsupportedReasons.contains(reason) { snapshot.unsupportedReasons.append(reason) }
            try invalidatePreview(directory: directory)
            try save(snapshot, directory: directory)
        }
    }

    /// 在同一项目锁内捕获旧字节、持久化写前记录、执行原有安全 writer、校验结果。
    /// 写入闭包抛错或进程退出时保持 complete=false，绝不把失败边界伪装成可恢复。
    public func performWrite(
        sessionID: String,
        messageID: UUID,
        workspace: URL,
        path: String,
        contents: Data,
        write: () throws -> Void,
    ) throws {
        guard WorkspaceRollbackJournalEntry.isSafeRelativePath(path) else {
            throw WorkspaceRollbackError.invalidPath(path)
        }
        try Self.validateText(contents)
        try locked { directory in
            guard try loadTransaction(directory: directory) == nil else {
                throw Failure.refused("项目正在恢复或等待历史收尾，未执行新的写入操作")
            }
            guard var snapshot = try load(directory, messageID: messageID) else {
                throw Failure.refused("缺少消息文件快照，未执行写入")
            }
            try validate(snapshot, sessionID: sessionID, messageID: messageID)
            guard snapshot.complete else { throw Failure.refused("快照含未完成写入，未执行新的文件写入") }
            let before = try Self.capture(workspace: workspace, path: path)
            if let data = before.data { try storeObject(data, directory: directory) }
            if let entry = snapshot.entries.first(where: { $0.path == path }), entry.after != before.state {
                throw Failure.refused("文件在本消息两次写入之间被其他来源修改：\(path)")
            }
            guard snapshot.entries.count < Self.maximumEntries || snapshot.entries.contains(where: { $0.path == path }) else {
                throw Failure.refused("本条消息的受控文件数量已达到上限")
            }
            snapshot.complete = false
            try invalidatePreview(directory: directory)
            try save(snapshot, directory: directory)
            try write()
            let after = try Self.capture(workspace: workspace, path: path)
            guard after.data == contents else { throw Failure.refused("写入后文件变化，快照保持未完成：\(path)") }
            try storeObject(contents, directory: directory)
            if let index = snapshot.entries.firstIndex(where: { $0.path == path }) {
                snapshot.entries[index].after = after.state
            } else {
                snapshot.entries.append(try WorkspaceRollbackJournalEntry(path: path, before: before.state, after: after.state))
            }
            snapshot.complete = true
            try save(snapshot, directory: directory)
        }
    }

    /// 预览绝不修改工作区；发现未完成事务时要求单独处理恢复。
    public func preview(sessionID: String, messageID: UUID, workspace: URL) throws -> WorkspaceRollbackPreview {
        try locked { directory in
            guard try loadTransaction(directory: directory) == nil else {
                throw Failure.refused("存在中断的工作区恢复事务；需要先审查事务备份，预览不会自动覆盖文件")
            }
            return try boundPreview(directory: directory, sessionID: sessionID, messageID: messageID, workspace: workspace)
        }
    }

    /// 应用用户已确认的预览。调用方必须把展示给用户的完整预览原样传回；
    /// 工作区任一受影响文件改变都会导致拒绝，不能把旧确认套到新状态上。
    public func apply(
        sessionID: String,
        messageID: UUID,
        workspace: URL,
        confirmedPreview: WorkspaceRollbackPreview,
    ) throws {
        try locked { directory in
            guard try loadTransaction(directory: directory) == nil else {
                throw Failure.refused("存在中断事务，不能复用旧确认继续恢复；请先审查备份")
            }
            let actualPreview = try boundPreview(directory: directory, sessionID: sessionID, messageID: messageID, workspace: workspace)
            guard actualPreview == confirmedPreview else { throw Failure.refused("工作区在确认后发生变化，请重新预览") }
            guard actualPreview.isSafeToApply else { throw Failure.refused("工作区存在冲突或不受支持的变更，未执行恢复") }
            guard !actualPreview.changes.isEmpty else { return }

            let transaction = Transaction(
                id: UUID(),
                messageID: messageID,
                phase: .applying,
                binding: actualPreview.binding!,
                changes: actualPreview.changes,
            )
            for change in transaction.changes {
                let currentFile = try Self.capture(workspace: workspace, path: change.path)
                if let data = currentFile.data { try storeObject(data, directory: directory) }
            }
            try saveTransaction(transaction, directory: directory)
            do {
                for change in transaction.changes.sorted(by: { $0.path < $1.path }) {
                    try apply(change: change, workspace: workspace, directory: directory)
                }
                var applied = transaction
                applied.phase = .applied
                try saveTransaction(applied, directory: directory)
            } catch {
                do {
                    try rollback(transaction: transaction, workspace: workspace, directory: directory)
                    try removeTransaction(directory: directory)
                } catch {
                    throw Failure.refused("恢复中断且自动回滚失败；事务已保留以便下次重试")
                }
                throw error
            }
        }
    }
    /// 对话已成功截断后退役同一项目日志中的对应消息后缀。
    /// applied 事务允许保留到 finish；applying 事务必须停下等待用户审查。
    public func retireSuffix(sessionID: String, messageID: UUID) throws {
        try locked { directory in
            if let transaction = try loadTransaction(directory: directory) {
                guard transaction.phase == .applied, transaction.binding.sessionID == sessionID,
                      transaction.messageID == messageID else {
                    throw Failure.refused("项目存在未完成的恢复事务，不能退役历史边界")
                }
            }
            var history = try loadHistory(directory: directory)
            guard let start = history.messages.firstIndex(where: { $0.sessionID == sessionID && $0.messageID == messageID }) else {
                return
            }
            let retired = Array(history.messages[start...])
            var candidates = Set<String>()
            for boundary in retired {
                let snapshot = try requiredSnapshot(directory: directory, sessionID: boundary.sessionID, messageID: boundary.messageID)
                candidates.formUnion(Self.objectDigests(in: snapshot))
            }
            history.messages = Array(history.messages[..<start])
            history.revision = UUID()
            try saveHistory(history, directory: directory)
            for boundary in retired {
                if unlinkat(directory, Self.name(boundary.messageID), 0) != 0, errno != ENOENT { throw Failure.io }
            }
            guard fsync(directory) == 0 else { throw Failure.io }
            try collectUnusedObjects(candidates: candidates, history: history, directory: directory)
        }
    }

    /// 文件恢复已完成后才由历史操作的调用方收尾。回执和原文件对象保留在归档中；
    /// 历史截断失败则不调用这里，重启后仍能单独预览并撤销文件恢复。
    public func finish(
        sessionID: String,
        messageID: UUID,
        workspace: URL,
        confirmedPreview: WorkspaceRollbackPreview,
    ) throws {
        try locked { directory in
            guard let transaction = try loadTransaction(directory: directory) else {
                guard confirmedPreview.changes.isEmpty, confirmedPreview.conflicts.isEmpty,
                      confirmedPreview.unsupportedReasons.isEmpty,
                      let binding = confirmedPreview.binding,
                      binding.projectID == projectID, binding.sessionID == sessionID,
                      binding.messageID == messageID else {
                    throw Failure.refused("恢复事务回执不存在")
                }
                var history = try loadHistory(directory: directory)
                guard let start = history.messages.firstIndex(where: { $0.messageID == messageID && $0.sessionID == sessionID }) else {
                    return
                }
                let current = try boundPreview(directory: directory, sessionID: sessionID, messageID: messageID, workspace: workspace)
                guard current == confirmedPreview else { throw Failure.refused("工作区在确认后发生变化，请重新预览") }
                let retired = Array(history.messages[start...])
                var candidates = Set<String>()
                for boundary in retired {
                    let snapshot = try requiredSnapshot(directory: directory, sessionID: boundary.sessionID, messageID: boundary.messageID)
                    candidates.formUnion(Self.objectDigests(in: snapshot))
                }
                history.messages = Array(history.messages[..<start])
                history.revision = UUID()
                try saveHistory(history, directory: directory)
                for boundary in retired {
                    if unlinkat(directory, Self.name(boundary.messageID), 0) != 0, errno != ENOENT { throw Failure.io }
                }
                guard fsync(directory) == 0 else { throw Failure.io }
                try collectUnusedObjects(candidates: candidates, history: history, directory: directory)
                return
            }
            guard transaction.phase == .applied, transaction.binding == confirmedPreview.binding,
                  confirmedPreview.conflicts.isEmpty, confirmedPreview.unsupportedReasons.isEmpty,
                  confirmedPreview.changes == transaction.changes,
                  transaction.binding.sessionID == sessionID, transaction.messageID == messageID else {
                throw Failure.refused("事务与历史收尾不匹配")
            }
            for change in transaction.changes {
                let current = try Self.capture(workspace: workspace, path: change.path).state
                guard current == change.to else { throw Failure.refused("文件恢复后又发生外部修改，未截断历史：\(change.path)") }
            }
            var history = try loadHistory(directory: directory)
            var candidates = Set(transaction.changes.flatMap { [$0.from.digest, $0.to.digest].compactMap { $0 } })
            if let start = history.messages.firstIndex(where: { $0.messageID == messageID && $0.sessionID == sessionID }) {
                let retired = Array(history.messages[start...])
                for boundary in retired {
                    let snapshot = try requiredSnapshot(directory: directory, sessionID: boundary.sessionID, messageID: boundary.messageID)
                    candidates.formUnion(Self.objectDigests(in: snapshot))
                }
                history.messages = Array(history.messages[..<start])
                history.revision = UUID()
                try saveHistory(history, directory: directory)
                for boundary in retired {
                    if unlinkat(directory, Self.name(boundary.messageID), 0) != 0, errno != ENOENT { throw Failure.io }
                }
                guard fsync(directory) == 0 else { throw Failure.io }
            }
            try removeTransaction(directory: directory)
            try collectUnusedObjects(candidates: candidates, history: history, directory: directory)
        }
    }

    /// 中断恢复也必须先预览并取得新的明确同意。不会在普通预览中写文件。
    public func recoveryPreview(sessionID: String, messageID: UUID, workspace: URL) throws -> WorkspaceRollbackPreview {
        try locked { directory in
            let transaction = try ownedTransaction(directory: directory, sessionID: sessionID, messageID: messageID)
            return try makeRecoveryPreview(transaction: transaction, directory: directory, workspace: workspace)
        }
    }

    public func recover(
        sessionID: String,
        messageID: UUID,
        workspace: URL,
        confirmedPreview: WorkspaceRollbackPreview,
    ) throws {
        try locked { directory in
            let transaction = try ownedTransaction(directory: directory, sessionID: sessionID, messageID: messageID)
            let preview = try makeRecoveryPreview(transaction: transaction, directory: directory, workspace: workspace)
            guard preview == confirmedPreview, preview.isSafeToApply else {
                throw Failure.refused("中断恢复确认已过期或存在外部编辑")
            }
            try rollback(transaction: transaction, workspace: workspace, directory: directory)
            try invalidatePreview(directory: directory)
            try removeTransaction(directory: directory)
        }
    }

    private func ownedTransaction(directory: Int32, sessionID: String, messageID: UUID) throws -> Transaction {
        guard let transaction = try loadTransaction(directory: directory),
              transaction.binding.sessionID == sessionID, transaction.messageID == messageID else {
            throw Failure.refused("没有属于该消息的中断事务")
        }
        return transaction
    }

    private func makeRecoveryPreview(transaction: Transaction, directory: Int32, workspace: URL) throws -> WorkspaceRollbackPreview {
        let history = try loadHistory(directory: directory)
        var preview = WorkspaceRollbackPreview(binding: WorkspaceRollbackBinding(
            projectID: projectID, sessionID: transaction.binding.sessionID,
            messageID: transaction.messageID, journalRevision: history.revision
        ))
        for change in transaction.changes {
            let actual = try Self.capture(workspace: workspace, path: change.path).state
            if actual == change.from { continue }
            if actual != change.to {
                preview.conflicts.append(WorkspaceRollbackConflict(path: change.path, expected: change.to, actual: actual))
            } else {
                preview.changes.append(WorkspaceRollbackPlannedChange(
                    path: change.path,
                    operation: change.from.kind == .missing ? .delete : (actual.kind == .missing ? .create : .modify),
                    from: actual, to: change.from
                ))
            }
        }
        preview.diffs = try makeDiffs(preview.changes, directory: directory)
        return preview
    }

    /// 通过逐级目录描述符读取工作区，不跟随任何一级链接；ENOENT 才表示缺失。
    public static func inspect(workspace: URL, path: String) throws -> WorkspaceRollbackFileState {
        try capture(workspace: workspace, path: path).state
    }

    private struct MessageBoundary: Codable {
        var sessionID: String
        var messageID: UUID
    }

    private struct History: Codable {
        var revision: UUID
        var messages: [MessageBoundary]
    }

    private func loadHistory(directory: Int32) throws -> History {
        let fd = openat(directory, "history.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return History(revision: UUID(), messages: []) }
            throw Failure.io
        }
        defer { close(fd) }
        let history = try JSONDecoder().decode(History.self, from: Self.readRegular(fd, maximum: Self.maximumManifestBytes))
        guard history.messages.count <= Self.maximumEntries,
              Set(history.messages.map(\.messageID)).count == history.messages.count else {
            throw Failure.refused("项目消息顺序日志损坏")
        }
        return history
    }

    private func saveHistory(_ history: History, directory: Int32) throws {
        try Self.atomic(try JSONEncoder().encode(history), name: "history.json", at: directory)
    }

    private func invalidatePreview(directory: Int32) throws {
        var history = try loadHistory(directory: directory)
        history.revision = UUID()
        try saveHistory(history, directory: directory)
    }

    private func boundPreview(
        directory: Int32,
        sessionID: String,
        messageID: UUID,
        workspace: URL,
    ) throws -> WorkspaceRollbackPreview {
        let history = try loadHistory(directory: directory)
        guard let start = history.messages.firstIndex(where: { $0.sessionID == sessionID && $0.messageID == messageID }) else {
            throw Failure.refused("这条消息没有可验证的项目顺序边界")
        }
        var snapshots: [WorkspaceRollbackSnapshot] = []
        for boundary in history.messages[start...] {
            snapshots.append(try requiredSnapshot(directory: directory, sessionID: boundary.sessionID, messageID: boundary.messageID))
        }
        let combined = WorkspaceRollbackPlanner.mergeSuffix(snapshots, projectID: projectID, sessionID: sessionID, messageID: messageID)
        let current = try currentStates(snapshot: combined, workspace: workspace)
        var preview = WorkspaceRollbackPlanner.preview(snapshot: combined, current: current)
        preview.binding = WorkspaceRollbackBinding(projectID: projectID, sessionID: sessionID, messageID: messageID, journalRevision: history.revision)
        preview.diffs = try makeDiffs(preview.changes, directory: directory)
        return preview
    }

    private func makeDiffs(_ changes: [WorkspaceRollbackPlannedChange], directory: Int32) throws -> [WorkspaceRollbackDiff] {
        var result: [WorkspaceRollbackDiff] = []
        var budget = 48 * 1024
        for change in changes {
            guard budget > 0 else { break }
            let old = try text(for: change.from, directory: directory)
            let new = try text(for: change.to, directory: directory)
            var lines = ["--- current/\(change.path)", "+++ restored/\(change.path)"]
            lines += old.components(separatedBy: "\n").filter { !$0.isEmpty }.map { "-" + $0 }
            lines += new.components(separatedBy: "\n").filter { !$0.isEmpty }.map { "+" + $0 }
            var rendered = lines.joined(separator: "\n")
            if rendered.utf8.count > 12 * 1024 {
                rendered = String(rendered.prefix(12 * 1024)) + "\n… 差异已截断（单文件上限 12 KiB）"
            }
            let data = rendered.data(using: .utf8) ?? Data()
            if data.count > budget {
                rendered = String(rendered.prefix(budget / 2)) + "\n… 其余差异未显示（预览上限 48 KiB）"
            }
            budget -= min(budget, rendered.utf8.count)
            result.append(WorkspaceRollbackDiff(path: change.path, text: rendered))
        }
        if result.count < changes.count {
            result.append(WorkspaceRollbackDiff(path: "…", text: "预览总量达到 48 KiB，后续文件差异未显示。完整路径清单仍列在上方。"))
        }
        return result
    }

    private func text(for state: WorkspaceRollbackFileState, directory: Int32) throws -> String {
        guard state.kind != .missing else { return "" }
        guard state.kind == .regular, let digest = state.digest else { throw Failure.refused("差异预览遇到不支持的文件状态") }
        let data = try readObject(digest: digest, directory: directory)
        guard let text = String(data: data, encoding: .utf8) else { throw Failure.refused("差异预览遇到非 UTF-8 文件") }
        return text
    }

    private enum TransactionPhase: String, Codable {
        case applying
        case applied
    }

    private struct Transaction: Codable {
        var id: UUID
        var messageID: UUID
        var phase: TransactionPhase
        var binding: WorkspaceRollbackBinding
        var changes: [WorkspaceRollbackPlannedChange]
    }

    private static let transactionName = "transaction.json"

    private func requiredSnapshot(directory: Int32, sessionID: String, messageID: UUID) throws -> WorkspaceRollbackSnapshot {
        guard let snapshot = try load(directory, messageID: messageID) else {
            throw Failure.refused("这条消息没有受控文件快照")
        }
        try validate(snapshot, sessionID: sessionID, messageID: messageID)
        guard snapshot.complete else { throw Failure.refused("快照含未完成写入，未执行恢复") }
        return snapshot
    }

    private static func objectDigests(in snapshot: WorkspaceRollbackSnapshot?) -> Set<String> {
        guard let snapshot else { return [] }
        return Set(snapshot.entries.flatMap { [$0.before.digest, $0.after.digest].compactMap { $0 } })
    }

    private func collectUnusedObjects(candidates: Set<String>, history: History, directory: Int32) throws {
        guard !candidates.isEmpty else { return }
        var retained = Set<String>()
        for boundary in history.messages {
            guard let snapshot = try load(directory, messageID: boundary.messageID) else {
                throw Failure.refused("日志引用的快照缺失；为保护恢复数据停止对象回收")
            }
            try validate(snapshot, sessionID: boundary.sessionID, messageID: boundary.messageID)
            retained.formUnion(Self.objectDigests(in: snapshot))
        }
        if let transaction = try loadTransaction(directory: directory) {
            retained.formUnion(transaction.changes.flatMap { [$0.from.digest, $0.to.digest].compactMap { $0 } })
        }
        let objects = try Self.directory("objects", at: directory)
        defer { close(objects) }
        for digest in candidates.subtracting(retained) {
            guard digest.utf8.count == 64,
                  digest.utf8.allSatisfy({ (48 ... 57).contains($0) || (97 ... 102).contains($0) }) else {
                throw Failure.refused("对象清理遇到无效哈希")
            }
            if unlinkat(objects, digest, 0) != 0, errno != ENOENT { throw Failure.io }
        }
        guard fsync(objects) == 0 else { throw Failure.io }
    }

    private func currentStates(
        snapshot: WorkspaceRollbackSnapshot,
        workspace: URL,
    ) throws -> [String: WorkspaceRollbackFileState] {
        var result: [String: WorkspaceRollbackFileState] = [:]
        for entry in snapshot.entries {
            result[entry.path] = try Self.capture(workspace: workspace, path: entry.path).state
        }
        return result
    }

    private func loadTransaction(directory: Int32) throws -> Transaction? {
        let fd = openat(directory, Self.transactionName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw Failure.io
        }
        defer { close(fd) }
        let transaction = try JSONDecoder().decode(Transaction.self, from: Self.readRegular(fd, maximum: Self.maximumManifestBytes))
        guard transaction.binding.projectID == projectID,
              transaction.binding.messageID == transaction.messageID,
              transaction.binding.version == WorkspaceRollbackSnapshot.currentVersion,
              transaction.changes.count <= Self.maximumEntries else { throw Failure.refused("事务归属或大小无效") }
        var seen = Set<String>()
        for change in transaction.changes {
            guard WorkspaceRollbackJournalEntry.isSafeRelativePath(change.path), seen.insert(change.path).inserted,
                  change.from.isSupported, change.to.isSupported else { throw Failure.refused("事务含损坏的文件记录") }
        }
        return transaction
    }

    private func saveTransaction(_ transaction: Transaction, directory: Int32) throws {
        try Self.atomic(try JSONEncoder().encode(transaction), name: Self.transactionName, at: directory)
    }

    private func removeTransaction(directory: Int32) throws {
        if unlinkat(directory, Self.transactionName, 0) != 0, errno != ENOENT { throw Failure.io }
        guard fsync(directory) == 0 else { throw Failure.io }
    }

    private func apply(
        change: WorkspaceRollbackPlannedChange,
        workspace: URL,
        directory: Int32,
        verifyFrom: Bool = true,
    ) throws {
        if verifyFrom {
            let current = try Self.capture(workspace: workspace, path: change.path)
            guard current.state == change.from else { throw Failure.refused("恢复期间文件发生变化：\(change.path)") }
        }
        switch change.to.kind {
        case .missing:
            try removeRegular(workspace: workspace, path: change.path)
        case .regular:
            guard let digest = change.to.digest else { throw Failure.refused("恢复对象缺少哈希：\(change.path)") }
            let data = try readObject(digest: digest, directory: directory)
            try writeRegular(workspace: workspace, path: change.path, data: data, mode: change.to.mode ?? 0o644)
        case .symbolicLink, .directory, .special:
            throw Failure.refused("恢复目标文件种类不受支持：\(change.path)")
        }
    }

    private func rollback(transaction: Transaction, workspace: URL, directory: Int32) throws {
        for change in transaction.changes.sorted(by: { $0.path < $1.path }) {
            let current = try Self.capture(workspace: workspace, path: change.path).state
            if current == change.from { continue }
            guard current == change.to else {
                throw Failure.refused("事务回滚发现外部修改：\(change.path)")
            }
            let inverse = WorkspaceRollbackPlannedChange(
                path: change.path,
                operation: change.from.kind == .missing ? .delete : .modify,
                from: change.to,
                to: change.from,
            )
            try apply(change: inverse, workspace: workspace, directory: directory, verifyFrom: false)
        }
    }

    private func readObject(digest: String, directory: Int32) throws -> Data {
        guard digest.utf8.count == 64 else { throw Failure.refused("恢复对象哈希无效") }
        let objects = try Self.directory("objects", at: directory)
        defer { close(objects) }
        let fd = openat(objects, digest, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.refused("恢复对象缺失：\(digest)") }
        defer { close(fd) }
        let data = try Self.readRegular(fd, maximum: Int(WorkspaceRollbackFileState.maximumFileBytes))
        guard Self.digest(data) == digest else { throw Failure.refused("恢复对象校验失败：\(digest)") }
        return data
    }

    private func writeRegular(workspace: URL, path: String, data: Data, mode: UInt32) throws {
        try Self.validateText(data)
        try Self.withParent(workspace: workspace, path: path, makeParents: true) { parent, name in
            let temporary = ".rollback-" + UUID().uuidString.lowercased()
            let fd = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(mode))
            guard fd >= 0 else { throw Failure.io }
            defer { close(fd); unlinkat(parent, temporary, 0) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            try handle.write(contentsOf: data)
            guard fchmod(fd, mode_t(mode)) == 0, fsync(fd) == 0,
                  renameat(parent, temporary, parent, name) == 0,
                  fsync(parent) == 0 else { throw Failure.io }
        }
    }

    private func removeRegular(workspace: URL, path: String) throws {
        let current = try Self.capture(workspace: workspace, path: path)
        guard current.state.kind != .missing else { return }
        guard current.state.kind == .regular else { throw Failure.refused("不会删除非普通文件：\(path)") }
        try Self.withParent(workspace: workspace, path: path, makeParents: false) { parent, name in
            let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw Failure.refused("删除目标已变化：\(path)") }
            defer { close(fd) }
            var metadata = stat()
            guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
                throw Failure.refused("删除目标已变为非普通文件：\(path)")
            }
            // 删除前再复核目录项仍指向同一 inode；任何不一致都中止，绝不删除未经复核的文件。
            // 目录项级的竞态无法完全消除（平台没有 compare-and-unlink），缩小而非消灭窗口。
            let check = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard check >= 0 else { throw Failure.refused("删除前复核失败：\(path)") }
            var recheck = stat()
            let same = fstat(check, &recheck) == 0
                && recheck.st_dev == metadata.st_dev
                && recheck.st_ino == metadata.st_ino
                && recheck.st_mode & S_IFMT == S_IFREG
            close(check)
            guard same else { throw Failure.refused("删除前目标被替换，已中止删除：\(path)") }
            guard unlinkat(parent, name, 0) == 0, fsync(parent) == 0 else { throw Failure.io }
        }
    }

    private static func withParent<T>(
        workspace: URL,
        path: String,
        makeParents: Bool,
        _ body: (Int32, String) throws -> T,
    ) throws -> T {
        guard WorkspaceRollbackJournalEntry.isSafeRelativePath(path), let root = CanonicalPath.resolve(workspace.path) else {
            throw Failure.refused("工作区或相对路径无效")
        }
        let components = path.split(separator: "/").map(String.init)
        var parent = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw Failure.io }
        defer { close(parent) }
        for part in components.dropLast() {
            var child = openat(parent, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if child < 0, makeParents, errno == ENOENT {
                guard mkdirat(parent, part, 0o755) == 0 || errno == EEXIST else { throw Failure.io }
                child = openat(parent, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard child >= 0 else { throw Failure.refused("父目录不是可写的真实目录：\(path)") }
            close(parent)
            parent = child
        }
        return try body(parent, components.last!)
    }
    private static func capture(workspace: URL, path: String) throws -> (state: WorkspaceRollbackFileState, data: Data?) {
        guard WorkspaceRollbackJournalEntry.isSafeRelativePath(path), let root = CanonicalPath.resolve(workspace.path) else {
            throw Failure.refused("工作区或相对路径无效")
        }
        let components = path.split(separator: "/").map(String.init)
        var parent = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw Failure.io }
        defer { close(parent) }
        for part in components.dropLast() {
            let child = openat(parent, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if child < 0 {
                if errno == ENOENT { return (.missing, nil) }
                throw Failure.refused("父目录不是可读取的真实目录：\(path)")
            }
            close(parent)
            parent = child
        }
        let fd = openat(parent, components.last!, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return (.missing, nil) }
            throw Failure.refused("不能读取文件或文件是符号链接：\(path)")
        }
        defer { close(fd) }
        let data = try readRegular(fd, maximum: Int(WorkspaceRollbackFileState.maximumFileBytes))
        try validateText(data)
        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else { throw Failure.io }
        let mode = UInt32(metadata.st_mode & 0o7777)
        let state = WorkspaceRollbackFileState(kind: .regular, digest: digest(data), size: Int64(data.count), mode: mode)
        guard state.isSupported else { throw Failure.refused("文件权限不受工作区回滚支持：\(path)") }
        return (state, data)
    }

    private static func validateText(_ data: Data) throws {
        guard data.count <= Int(WorkspaceRollbackFileState.maximumFileBytes) else {
            throw Failure.refused("首版工作区回滚仅支持不超过 512 KiB 的受控文件")
        }
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil else {
            throw Failure.refused("首版工作区回滚不支持二进制或非 UTF-8 文件")
        }
    }

    private func validate(_ snapshot: WorkspaceRollbackSnapshot, sessionID: String, messageID: UUID) throws {
        guard snapshot.version == WorkspaceRollbackSnapshot.currentVersion,
              snapshot.projectID == projectID, snapshot.sessionID == sessionID, snapshot.messageID == messageID,
              snapshot.entries.count <= Self.maximumEntries else { throw Failure.refused("快照版本、归属或大小无效") }
        var seen = Set<String>()
        for entry in snapshot.entries {
            guard WorkspaceRollbackJournalEntry.isSafeRelativePath(entry.path), seen.insert(entry.path).inserted,
                  entry.before.isSupported, entry.after.isSupported else { throw Failure.refused("快照含不安全或损坏的文件记录") }
        }
    }

    private func locked<T>(_ body: (Int32) throws -> T) throws -> T {
        guard let root = CanonicalPath.resolve(storageRoot.path) else { throw Failure.refused("快照存储目录不存在") }
        let base = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard base >= 0 else { throw Failure.io }
        defer { close(base) }
        let rollbacks = try Self.directory("WorkspaceRollbacks", at: base)
        defer { close(rollbacks) }
        let project = try Self.directory(Self.digest(Data(projectID.utf8)), at: rollbacks)
        defer { close(project) }
        let lock = openat(project, "journal.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw Failure.io }
        defer { close(lock) }
        var metadata = stat()
        guard fstat(lock, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1,
              flock(lock, LOCK_EX) == 0 else { throw Failure.io }
        defer { flock(lock, LOCK_UN) }
        return try body(project)
    }

    private func load(_ directory: Int32, messageID: UUID) throws -> WorkspaceRollbackSnapshot? {
        let fd = openat(directory, Self.name(messageID), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw Failure.io
        }
        defer { close(fd) }
        // 损坏记录原地保留并向上传播错误，绝不返回空状态再覆盖。
        return try JSONDecoder().decode(WorkspaceRollbackSnapshot.self, from: Self.readRegular(fd, maximum: Self.maximumManifestBytes))
    }

    private func save(_ snapshot: WorkspaceRollbackSnapshot, directory: Int32) throws {
        let data = try JSONEncoder().encode(snapshot)
        guard data.count <= Self.maximumManifestBytes else { throw Failure.refused("快照清单超过大小上限") }
        try Self.atomic(data, name: Self.name(snapshot.messageID), at: directory)
    }

    private func storeObject(_ data: Data, directory: Int32) throws {
        let objects = try Self.directory("objects", at: directory)
        defer { close(objects) }
        let name = Self.digest(data)
        let existing = openat(objects, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if existing >= 0 {
            defer { close(existing) }
            guard try Self.readRegular(existing, maximum: Int(WorkspaceRollbackFileState.maximumFileBytes)) == data else {
                throw Failure.refused("快照对象损坏，未覆盖原对象")
            }
        } else {
            guard errno == ENOENT else { throw Failure.io }
            try Self.atomic(data, name: name, at: objects)
        }
    }

    private static func directory(_ name: String, at parent: Int32) throws -> Int32 {
        if mkdirat(parent, name, 0o700) != 0, errno != EEXIST { throw Failure.io }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.io }
        return fd
    }

    private static func readRegular(_ fd: Int32, maximum: Int) throws -> Data {
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
              before.st_size >= 0, before.st_size <= maximum else { throw Failure.refused("文件类型、硬链接或大小不受支持") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try handle.read(upToCount: maximum + 1) ?? Data()
        var after = stat()
        guard fstat(fd, &after) == 0, data.count == before.st_size,
              before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw Failure.refused("读取期间文件发生变化") }
        return data
    }

    private static func atomic(_ data: Data, name: String, at directory: Int32) throws {
        let temporary = ".pending-" + UUID().uuidString.lowercased()
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.io }
        defer { close(fd); unlinkat(directory, temporary, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: data)
        guard fsync(fd) == 0, renameat(directory, temporary, directory, name) == 0, fsync(directory) == 0 else { throw Failure.io }
    }

    private static func name(_ id: UUID) -> String { id.uuidString.lowercased() + ".json" }
    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    public enum Failure: Error, LocalizedError {
        case refused(String)
        case io

        public var errorDescription: String? {
            switch self {
            case let .refused(reason): reason
            case .io: "无法读写工作区回滚日志；为保护原文件已停止操作"
            }
        }
    }
}
