import Foundation

/// A file kind recorded at a message boundary. Only regular files are
/// restorable by the controlled workspace journal; everything else is explicit
/// evidence that the boundary cannot be restored safely.
public enum WorkspaceRollbackFileKind: String, Codable, Sendable, Equatable {
    case missing
    case regular
    case symbolicLink
    case directory
    case special
}

/// The small, immutable description used for conflict detection. `digest` is
/// supplied by the writer that read the bytes; rollback never guesses from a
/// path or modification date.
public struct WorkspaceRollbackFileState: Codable, Sendable, Equatable {
    public var kind: WorkspaceRollbackFileKind
    public var digest: String?
    public var size: Int64?
    public var mode: UInt32?

    public init(
        kind: WorkspaceRollbackFileKind,
        digest: String? = nil,
        size: Int64? = nil,
        mode: UInt32? = nil,
    ) {
        self.kind = kind
        self.digest = digest
        self.size = size
        self.mode = mode
    }

    public static let missing = Self(kind: .missing)
    public static let maximumFileBytes: Int64 = 512 * 1024

    public var isSupported: Bool {
        switch kind {
        case .missing:
            return digest == nil && size == nil && mode == nil
        case .regular:
            guard let digest, digest.utf8.count == 64,
                  digest.utf8.allSatisfy({ (48 ... 57).contains($0) || (97 ... 102).contains($0) }),
                  let size, size >= 0, size <= Self.maximumFileBytes,
                  let mode, mode <= 0o777 else { return false }
            return true
        case .symbolicLink, .directory, .special:
            return false
        }
    }
}

/// The source of a journaled change. Shell and external changes are retained
/// as evidence, but can never silently become rollbackable.
public enum WorkspaceRollbackChangeSource: String, Codable, Sendable, Equatable {
    case controlledFileTool
    case shell
    case external
}

/// One path touched by a message. `before` and `after` are both captured at
/// the boundary; the current file must still equal `after` before rollback can
/// change it.
public struct WorkspaceRollbackJournalEntry: Codable, Sendable, Equatable {
    public var path: String
    public var before: WorkspaceRollbackFileState
    public var after: WorkspaceRollbackFileState
    public var source: WorkspaceRollbackChangeSource
    public var unsupportedReason: String?

    public init(
        path: String,
        before: WorkspaceRollbackFileState,
        after: WorkspaceRollbackFileState,
        source: WorkspaceRollbackChangeSource = .controlledFileTool,
        unsupportedReason: String? = nil,
    ) throws {
        guard Self.isSafeRelativePath(path) else {
            throw WorkspaceRollbackError.invalidPath(path)
        }
        self.path = path
        self.before = before
        self.after = after
        self.source = source
        self.unsupportedReason = unsupportedReason
    }

    /// The path policy is deliberately stricter than a string prefix check.
    /// It rejects absolute paths, NUL, dot traversal and any `.git` component.
    public static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.utf8.contains(0), !path.hasPrefix("/") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty, !components.contains("."), !components.contains("..") else { return false }
        return !components.contains { String($0).caseInsensitiveCompare(".git") == .orderedSame }
    }
}

public struct WorkspaceRollbackSnapshot: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var version: Int
    public var projectID: String
    public var sessionID: String
    public var messageID: UUID
    public var complete: Bool
    public var entries: [WorkspaceRollbackJournalEntry]
    public var unsupportedReasons: [String]

    public init(
        projectID: String,
        sessionID: String,
        messageID: UUID,
        complete: Bool = true,
        entries: [WorkspaceRollbackJournalEntry] = [],
        unsupportedReasons: [String] = [],
        version: Int = Self.currentVersion,
    ) {
        self.version = version
        self.projectID = projectID
        self.sessionID = sessionID
        self.messageID = messageID
        self.complete = complete
        self.entries = entries
        self.unsupportedReasons = unsupportedReasons
    }
}

public enum WorkspaceRollbackOperation: String, Codable, Sendable, Equatable {
    case create
    case modify
    case delete
}

public struct WorkspaceRollbackPlannedChange: Codable, Sendable, Equatable {
    public var path: String
    public var operation: WorkspaceRollbackOperation
    public var from: WorkspaceRollbackFileState
    public var to: WorkspaceRollbackFileState

    public init(
        path: String,
        operation: WorkspaceRollbackOperation,
        from: WorkspaceRollbackFileState,
        to: WorkspaceRollbackFileState,
    ) {
        self.path = path
        self.operation = operation
        self.from = from
        self.to = to
    }
}

public struct WorkspaceRollbackConflict: Codable, Sendable, Equatable {
    public var path: String
    public var expected: WorkspaceRollbackFileState
    public var actual: WorkspaceRollbackFileState

    public init(path: String, expected: WorkspaceRollbackFileState, actual: WorkspaceRollbackFileState) {
        self.path = path
        self.expected = expected
        self.actual = actual
    }
}

public struct WorkspaceRollbackBinding: Codable, Sendable, Equatable {
    public var projectID: String
    public var sessionID: String
    public var messageID: UUID
    public var version: Int
    public var journalRevision: UUID

    public init(projectID: String, sessionID: String, messageID: UUID, journalRevision: UUID) {
        self.projectID = projectID
        self.sessionID = sessionID
        self.messageID = messageID
        self.version = WorkspaceRollbackSnapshot.currentVersion
        self.journalRevision = journalRevision
    }
}

public struct WorkspaceRollbackDiff: Codable, Sendable, Equatable {
    public var path: String
    public var text: String

    public init(path: String, text: String) {
        self.path = path
        self.text = text
    }
}

public struct WorkspaceRollbackPreview: Codable, Sendable, Equatable {
    /// 确认仅对这份项目日志版本和目标消息有效；不是授权布尔值。
    public var binding: WorkspaceRollbackBinding?
    public var changes: [WorkspaceRollbackPlannedChange]
    public var diffs: [WorkspaceRollbackDiff]?
    public var conflicts: [WorkspaceRollbackConflict]
    public var unsupportedReasons: [String]

    public init(
        binding: WorkspaceRollbackBinding? = nil,
        changes: [WorkspaceRollbackPlannedChange] = [],
        diffs: [WorkspaceRollbackDiff] = [],
        conflicts: [WorkspaceRollbackConflict] = [],
        unsupportedReasons: [String] = [],
    ) {
        self.binding = binding
        self.changes = changes
        self.diffs = diffs
        self.conflicts = conflicts
        self.unsupportedReasons = unsupportedReasons
    }

    public var isSafeToApply: Bool {
        conflicts.isEmpty && unsupportedReasons.isEmpty
    }
}

public enum WorkspaceRollbackError: Error, Equatable, LocalizedError, Sendable {
    case invalidPath(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidPath(path): "工作区回滚路径不安全：\(path)"
        }
    }
}

/// Builds the complete user-facing impact preview without touching the file
/// system. Only journal entries are considered, so unrelated manual files and
/// untracked files remain outside the rollback scope.
public enum WorkspaceRollbackPlanner {
    /// 输入按项目日志顺序排列，从目标消息开始，包含其他会话以识别交错写入。
    /// 逆序合并同一会话的后缀，保留最早写前状态和最后写后状态。
    public static func mergeSuffix(
        _ suffix: [WorkspaceRollbackSnapshot],
        projectID: String,
        sessionID: String,
        messageID: UUID,
    ) -> WorkspaceRollbackSnapshot {
        var merged = WorkspaceRollbackSnapshot(projectID: projectID, sessionID: sessionID, messageID: messageID)
        guard let first = suffix.first, first.messageID == messageID, first.sessionID == sessionID else {
            merged.complete = false
            merged.unsupportedReasons = ["目标消息不在受控日志边界中"]
            return merged
        }
        var byPath: [String: WorkspaceRollbackJournalEntry] = [:]
        var foreignPaths = Set<String>()
        var seenMessages = Set<UUID>()
        for snapshot in suffix.reversed() {
            guard snapshot.projectID == projectID, snapshot.version == WorkspaceRollbackSnapshot.currentVersion,
                  snapshot.complete, seenMessages.insert(snapshot.messageID).inserted else {
                merged.complete = false
                merged.unsupportedReasons.append("后续消息含损坏、重复或未完成的快照")
                continue
            }
            merged.unsupportedReasons += snapshot.unsupportedReasons
            if snapshot.sessionID != sessionID {
                foreignPaths.formUnion(snapshot.entries.map(\.path))
                continue
            }
            var seenPaths = Set<String>()
            for entry in snapshot.entries {
                guard WorkspaceRollbackJournalEntry.isSafeRelativePath(entry.path),
                      seenPaths.insert(entry.path).inserted, entry.before.isSupported, entry.after.isSupported else {
                    merged.unsupportedReasons.append("快照含损坏的路径或文件状态")
                    continue
                }
                if var later = byPath[entry.path] {
                    if entry.after != later.before {
                        merged.unsupportedReasons.append("\(entry.path) 的连续写入之间存在人工或外部修改")
                    }
                    later.before = entry.before
                    if entry.source != .controlledFileTool { later.source = entry.source }
                    later.unsupportedReason = later.unsupportedReason ?? entry.unsupportedReason
                    byPath[entry.path] = later
                } else {
                    byPath[entry.path] = entry
                }
            }
        }
        for path in foreignPaths.intersection(byPath.keys) {
            merged.unsupportedReasons.append("\(path) 存在其他会话写入，默认不覆盖")
        }
        merged.entries = byPath.values.sorted { $0.path < $1.path }
        return merged
    }

    public static func preview(
        snapshot: WorkspaceRollbackSnapshot,
        current: [String: WorkspaceRollbackFileState],
    ) -> WorkspaceRollbackPreview {
        var changes: [WorkspaceRollbackPlannedChange] = []
        var conflicts: [WorkspaceRollbackConflict] = []
        var unsupported = snapshot.unsupportedReasons

        guard snapshot.version == WorkspaceRollbackSnapshot.currentVersion else {
            unsupported.append("快照版本不受支持")
            return WorkspaceRollbackPreview(unsupportedReasons: unsupported)
        }
        guard snapshot.complete else {
            unsupported.append("快照未完整写入")
            return WorkspaceRollbackPreview(unsupportedReasons: unsupported)
        }

        var seen = Set<String>()
        for entry in snapshot.entries.sorted(by: { $0.path < $1.path }) {
            // 解码和可变属性都能绕过初始化器，恢复前必须重新验证。
            guard WorkspaceRollbackJournalEntry.isSafeRelativePath(entry.path), seen.insert(entry.path).inserted else {
                unsupported.append("快照含不安全或重复路径：\(entry.path)")
                continue
            }
            guard entry.before.isSupported, entry.after.isSupported else {
                unsupported.append("\(entry.path) 的文件种类、哈希或大小不受支持")
                continue
            }
            guard entry.source == .controlledFileTool, entry.unsupportedReason == nil else {
                unsupported.append(entry.unsupportedReason ?? "\(entry.path) 不是受控文件工具写入")
                continue
            }
            guard let actual = current[entry.path] else {
                unsupported.append("\(entry.path) 尚未完成当前文件检查")
                continue
            }
            guard actual.isSupported else {
                unsupported.append("\(entry.path) 的当前文件不受支持")
                continue
            }
            guard actual == entry.after else {
                conflicts.append(WorkspaceRollbackConflict(path: entry.path, expected: entry.after, actual: actual))
                continue
            }
            guard actual != entry.before else { continue }
            let operation: WorkspaceRollbackOperation
            switch (actual.kind, entry.before.kind) {
            case (_, .missing): operation = .delete
            case (.missing, _): operation = .create
            default: operation = .modify
            }
            changes.append(WorkspaceRollbackPlannedChange(
                path: entry.path,
                operation: operation,
                from: actual,
                to: entry.before,
            ))
        }

        return WorkspaceRollbackPreview(
            changes: changes,
            conflicts: conflicts,
            unsupportedReasons: Array(Set(unsupported)).sorted(),
        )
    }
}
