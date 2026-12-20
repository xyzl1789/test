import Foundation
import Testing
@testable import ApelinCore

@Suite("Workspace rollback planner")
struct WorkspaceRollbackTests {
    private let before = WorkspaceRollbackFileState(kind: .regular, digest: String(repeating: "a", count: 64), size: 3, mode: 0o644)
    private let after = WorkspaceRollbackFileState(kind: .regular, digest: String(repeating: "b", count: 64), size: 3, mode: 0o644)

    private func entry(
        path: String = "Sources/Tweak.m",
        before: WorkspaceRollbackFileState? = nil,
        after: WorkspaceRollbackFileState? = nil,
        source: WorkspaceRollbackChangeSource = .controlledFileTool,
        unsupportedReason: String? = nil,
    ) throws -> WorkspaceRollbackJournalEntry {
        try WorkspaceRollbackJournalEntry(
            path: path,
            before: before ?? self.before,
            after: after ?? self.after,
            source: source,
            unsupportedReason: unsupportedReason,
        )
    }

    @Test("only the journaled path is planned")
    func onlyJournaledPathIsPlanned() throws {
        let snapshot = WorkspaceRollbackSnapshot(
            projectID: "p",
            sessionID: "s",
            messageID: UUID(uuidString: "00000000-0000-4000-8000-000000000001")!,
            entries: [try entry()],
        )
        let preview = WorkspaceRollbackPlanner.preview(
            snapshot: snapshot,
            current: [
                "Sources/Tweak.m": after,
                "manual.txt": WorkspaceRollbackFileState(kind: .regular, digest: "manual", size: 6),
            ],
        )
        #expect(preview.isSafeToApply)
        #expect(preview.changes.count == 1)
        #expect(preview.changes[0].path == "Sources/Tweak.m")
        #expect(preview.changes[0].operation == .modify)
    }

    @Test("manual or cross session edits become conflicts")
    func manualEditsBecomeConflicts() throws {
        let snapshot = WorkspaceRollbackSnapshot(
            projectID: "p",
            sessionID: "s",
            messageID: UUID(),
            entries: [try entry()],
        )
        let preview = WorkspaceRollbackPlanner.preview(
            snapshot: snapshot,
            current: ["Sources/Tweak.m": WorkspaceRollbackFileState(kind: .regular, digest: String(repeating: "c", count: 64), size: 12, mode: 0o644)],
        )
        #expect(preview.changes.isEmpty)
        #expect(preview.conflicts.count == 1)
        #expect(!preview.isSafeToApply)
    }

    @Test("created and deleted paths are explicit operations")
    func createdAndDeletedPaths() throws {
        let created = try entry(
            path: "new.txt",
            before: .missing,
            after: after,
        )
        let deleted = try entry(
            path: "gone.txt",
            before: before,
            after: .missing,
        )
        let snapshot = WorkspaceRollbackSnapshot(projectID: "p", sessionID: "s", messageID: UUID(), entries: [created, deleted])
        let preview = WorkspaceRollbackPlanner.preview(snapshot: snapshot, current: ["new.txt": created.after, "gone.txt": .missing])
        #expect(preview.changes.map(\.operation) == [.create, .delete])
        #expect(preview.changes.map(\.path) == ["gone.txt", "new.txt"])
    }

    @Test("unknown shell writes are never safe")
    func shellWritesAreUnsupported() throws {
        let snapshot = WorkspaceRollbackSnapshot(
            projectID: "p",
            sessionID: "s",
            messageID: UUID(),
            entries: [try entry(source: .shell)],
        )
        let preview = WorkspaceRollbackPlanner.preview(snapshot: snapshot, current: ["Sources/Tweak.m": after])
        #expect(preview.changes.isEmpty)
        #expect(preview.unsupportedReasons.count == 1)
        #expect(!preview.isSafeToApply)
    }

    @Test("incomplete and corrupt version boundaries are refused")
    func incompleteAndUnknownVersionsAreRefused() throws {
        let incomplete = WorkspaceRollbackSnapshot(projectID: "p", sessionID: "s", messageID: UUID(), complete: false)
        #expect(!WorkspaceRollbackPlanner.preview(snapshot: incomplete, current: [:]).isSafeToApply)

        let unknown = WorkspaceRollbackSnapshot(projectID: "p", sessionID: "s", messageID: UUID(), version: 99)
        #expect(!WorkspaceRollbackPlanner.preview(snapshot: unknown, current: [:]).isSafeToApply)
    }

    @Test("连续消息同路径写入、创建修改、创建删除按逆序合并")
    func mergesSuffixInReverse() throws {
        let first = UUID()
        let second = UUID()
        let third = UUID()
        let middle = WorkspaceRollbackFileState(kind: .regular, digest: String(repeating: "c", count: 64), size: 4, mode: 0o644)
        let one = WorkspaceRollbackSnapshot(projectID: "p", sessionID: "s", messageID: first, entries: [
            try entry(path: "edit", before: before, after: middle),
            try entry(path: "created", before: .missing, after: middle),
            try entry(path: "net-zero", before: .missing, after: middle),
        ])
        let two = WorkspaceRollbackSnapshot(projectID: "p", sessionID: "s", messageID: second, entries: [
            try entry(path: "edit", before: middle, after: after),
            try entry(path: "created", before: middle, after: after),
        ])
        let three = WorkspaceRollbackSnapshot(projectID: "p", sessionID: "s", messageID: third, entries: [
            try entry(path: "net-zero", before: middle, after: .missing),
        ])
        let merged = WorkspaceRollbackPlanner.mergeSuffix([one, two, three], projectID: "p", sessionID: "s", messageID: first)
        let preview = WorkspaceRollbackPlanner.preview(snapshot: merged, current: ["edit": after, "created": after, "net-zero": .missing])
        #expect(preview.isSafeToApply)
        #expect(preview.changes.map(\.path) == ["created", "edit"])
        #expect(preview.changes.map(\.operation) == [.delete, .modify])
        #expect(preview.changes.last?.to == before)
    }

    @Test("其他会话同路径写入与连续链中的人工修改均拒绝")
    func refusesForeignAndBrokenChains() throws {
        let id = UUID()
        let one = WorkspaceRollbackSnapshot(projectID: "p", sessionID: "s", messageID: id, entries: [try entry()])
        let foreign = WorkspaceRollbackSnapshot(projectID: "p", sessionID: "other", messageID: UUID(), entries: [try entry(before: after, after: before)])
        let merged = WorkspaceRollbackPlanner.mergeSuffix([one, foreign], projectID: "p", sessionID: "s", messageID: id)
        #expect(!merged.unsupportedReasons.isEmpty)
        let broken = WorkspaceRollbackSnapshot(projectID: "p", sessionID: "s", messageID: UUID(), entries: [try entry()])
        let chain = WorkspaceRollbackPlanner.mergeSuffix([one, broken], projectID: "p", sessionID: "s", messageID: id)
        #expect(!chain.unsupportedReasons.isEmpty)
    }

    @Test("absolute traversal git and NUL paths are rejected")
    func unsafePathsAreRejected() {
        for path in ["/tmp/x", "../x", "Sources/../x", "Sources/.git/config", "Sources/.GIT/config", "bad\0path", ""] {
            #expect(throws: (any Error).self) {
                try WorkspaceRollbackJournalEntry(path: path, before: .missing, after: .missing)
            }
        }
        #expect(WorkspaceRollbackJournalEntry.isSafeRelativePath("Sources/ok.swift"))
    }
}
