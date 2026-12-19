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
        let current = try WorkspaceRollbackStore.inspect(workspace: workspace, path: "Sources/Tweak.m")
        let preview = WorkspaceRollbackPlanner.preview(snapshot: snapshot, current: ["Sources/Tweak.m": current])
        #expect(preview.isSafeToApply)
        #expect(preview.changes[0].operation == .modify)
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
