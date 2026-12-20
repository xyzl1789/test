import Foundation
import Testing
@testable import ApelinCore

@Suite("Workspace rollback store")
struct WorkspaceRollbackStoreTests {
    @Test("records a controlled write and preserves the before image")
    func recordsControlledWrite() throws {
        let root = try temporaryDirectory()
        let dataRoot = root.appendingPathComponent("data", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let file = workspace.appendingPathComponent("Sources/Tweak.m")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("before".utf8).write(to: file)

        let message = UUID()
        let store = WorkspaceRollbackStore(storageRoot: dataRoot, projectID: "project")
        try store.begin(sessionID: "session", messageID: message)
        try store.performWrite(
            sessionID: "session",
            messageID: message,
            workspace: workspace,
            path: "Sources/Tweak.m",
            contents: Data("after".utf8),
        ) {
            try Data("after".utf8).write(to: file)
        }

        let snapshot = try store.snapshot(sessionID: "session", messageID: message)
        #expect(snapshot.complete)
        #expect(snapshot.entries.count == 1)
        #expect(snapshot.entries[0].before.digest != snapshot.entries[0].after.digest)
        #expect(try WorkspaceRollbackStore.inspect(workspace: workspace, path: "Sources/Tweak.m") == snapshot.entries[0].after)
        let preview = try store.preview(sessionID: "session", messageID: message, workspace: workspace)
        #expect(preview.isSafeToApply)
        #expect(preview.changes[0].operation == .modify)
        try store.apply(sessionID: "session", messageID: message, workspace: workspace, confirmedPreview: preview)
        try store.finish(sessionID: "session", messageID: message, workspace: workspace, confirmedPreview: preview)
        #expect(try String(contentsOf: file) == "before")
        #expect(throws: (any Error).self) {
            try store.preview(sessionID: "session", messageID: message, workspace: workspace)
        }
    }

    @Test("失败在快照后索引前，重试可补登且不会重复边界")
    func retriesSnapshotPublishedBeforeHistory() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let dataRoot = root.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        let message = UUID()
        let failing = WorkspaceRollbackStore(storageRoot: dataRoot, projectID: "project") { point in
            if point == .afterSnapshotBeforeHistory { throw WorkspaceRollbackStore.Failure.io }
        }
        #expect(throws: (any Error).self) { try failing.begin(sessionID: "session", messageID: message) }
        let retry = WorkspaceRollbackStore(storageRoot: dataRoot, projectID: "project")
        try retry.begin(sessionID: "session", messageID: message)
        try retry.begin(sessionID: "session", messageID: message)
        #expect(try retry.snapshot(sessionID: "session", messageID: message).complete)
    }

    @Test("a failed write leaves an incomplete boundary")
    func failedWriteLeavesIncompleteBoundary() throws {
        let root = try temporaryDirectory()
        let dataRoot = root.appendingPathComponent("data", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let file = workspace.appendingPathComponent("file.txt")
        try Data("before".utf8).write(to: file)

        let message = UUID()
        let store = WorkspaceRollbackStore(storageRoot: dataRoot, projectID: "project")
        try store.begin(sessionID: "session", messageID: message)
        #expect(throws: (any Error).self) {
            try store.performWrite(
                sessionID: "session",
                messageID: message,
                workspace: workspace,
                path: "file.txt",
                contents: Data("after".utf8),
            ) {
                throw WorkspaceRollbackStore.Failure.io
            }
        }
        #expect(!(try store.snapshot(sessionID: "session", messageID: message)).complete)
    }

    @Test("conversation truncation retires the project journal suffix")
    func retireSuffixAfterConversationRewind() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let dataRoot = root.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        let store = WorkspaceRollbackStore(storageRoot: dataRoot, projectID: "project")
        let first = UUID()
        let second = UUID()
        try store.begin(sessionID: "session", messageID: first)
        try store.begin(sessionID: "session", messageID: second)
        try store.retireSuffix(sessionID: "session", messageID: first)
        #expect(throws: (any Error).self) { try store.snapshot(sessionID: "session", messageID: first) }
        #expect(throws: (any Error).self) { try store.snapshot(sessionID: "session", messageID: second) }
    }

    @Test("后续消息写入全部恢复，旧确认与跨目标确认失效")
    func suffixAndStaleConfirmation() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let data = root.appendingPathComponent("data")
        let workspace = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let file = workspace.appendingPathComponent("edit")
        try Data("one".utf8).write(to: file)
        let store = WorkspaceRollbackStore(storageRoot: data, projectID: "p")
        let first = UUID()
        try store.begin(sessionID: "s", messageID: first)
        try store.performWrite(sessionID: "s", messageID: first, workspace: workspace, path: "edit", contents: Data("two".utf8)) {
            try Data("two".utf8).write(to: file)
        }
        let stale = try store.preview(sessionID: "s", messageID: first, workspace: workspace)
        let second = UUID()
        try store.begin(sessionID: "s", messageID: second)
        try store.performWrite(sessionID: "s", messageID: second, workspace: workspace, path: "edit", contents: Data("three".utf8)) {
            try Data("three".utf8).write(to: file)
        }
        #expect(throws: (any Error).self) {
            try store.apply(sessionID: "s", messageID: first, workspace: workspace, confirmedPreview: stale)
        }
        #expect(try String(contentsOf: file) == "three")
        let latest = try store.preview(sessionID: "s", messageID: first, workspace: workspace)
        #expect(latest.binding?.messageID == first)
        #expect(latest.binding?.journalRevision != stale.binding?.journalRevision)
        #expect(throws: (any Error).self) {
            try store.apply(sessionID: "s", messageID: second, workspace: workspace, confirmedPreview: latest)
        }
        try store.apply(sessionID: "s", messageID: first, workspace: workspace, confirmedPreview: latest)
        #expect(try String(contentsOf: file) == "one")
    }

    @Test("store refuses binary and symlink boundaries")
    func refusesUnsupportedFiles() throws {
        let root = try temporaryDirectory()
        let dataRoot = root.appendingPathComponent("data", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let binary = workspace.appendingPathComponent("binary")
        try Data([0, 1, 2]).write(to: binary)
        let store = WorkspaceRollbackStore(storageRoot: dataRoot, projectID: "project")
        #expect(throws: (any Error).self) {
            try WorkspaceRollbackStore.inspect(workspace: workspace, path: "binary")
        }
        let outside = root.appendingPathComponent("outside")
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("link"), withDestinationURL: outside)
        #expect(throws: (any Error).self) {
            try WorkspaceRollbackStore.inspect(workspace: workspace, path: "link")
        }
        _ = store
    }
}
