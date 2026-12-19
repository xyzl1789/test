import CryptoKit
import Darwin
import Foundation

/// 存放于应用数据目录，不在被操作的工作区内；持久化数据只保留项目身份和相对路径。
/// 所有修改持有项目级 flock，跨会话共用同一把锁；不提供直接覆盖工作区的接口。
public struct WorkspaceRollbackStore: Sendable {
    public let storageRoot: URL
    public let projectID: String
    public static let maximumEntries = 5000
    private static let maximumManifestBytes = 8 * 1024 * 1024

    public init(storageRoot: URL, projectID: String) {
        self.storageRoot = storageRoot
        self.projectID = projectID
    }

    /// 只允许创建一次。重试可读取原边界，但不能把中断或损坏的记录清空重建。
    public func begin(sessionID: String, messageID: UUID) throws {
        try locked { directory in
            if let saved = try load(directory, messageID: messageID) {
                try validate(saved, sessionID: sessionID, messageID: messageID)
                guard saved.complete else { throw Failure.refused("上次文件写入中断，快照未完成") }
                return
            }
            let snapshot = WorkspaceRollbackSnapshot(projectID: projectID, sessionID: sessionID, messageID: messageID)
            try save(snapshot, directory: directory)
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
            guard var snapshot = try load(directory, messageID: messageID) else {
                throw Failure.refused("缺少消息文件快照")
            }
            try validate(snapshot, sessionID: sessionID, messageID: messageID)
            guard snapshot.complete else { throw Failure.refused("快照含未完成写入") }
            if !snapshot.unsupportedReasons.contains(reason) { snapshot.unsupportedReasons.append(reason) }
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

    /// 通过逐级目录描述符读取工作区，不跟随任何一级链接；ENOENT 才表示缺失。
    public static func inspect(workspace: URL, path: String) throws -> WorkspaceRollbackFileState {
        try capture(workspace: workspace, path: path).state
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
