import Foundation
import Testing
@testable import ApelinCore

@Suite("Workspace rollback planner")
struct WorkspaceRollbackTests {
    private let before = WorkspaceRollbackFileState(kind: .regular, digest: "before", size: 3, mode: 0o644)
    private let after = WorkspaceRollbackFileState(kind: .regular, digest: "after", size: 3, mode: 0o644)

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
            current: ["Sources/Tweak.m": WorkspaceRollbackFileState(kind: .regular, digest: "someone-else", size: 12)],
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
            after: WorkspaceRollbackFileState(kind: .regular, digest: "new", size: 3),
        )
        let deleted = try entry(
            path: "gone.txt",
            before: WorkspaceRollbackFileState(kind: .regular, digest: "old", size: 3),
            after: .missing,
        )
        let snapshot = WorkspaceRollbackSnapshot(projectID: "p", sessionID: "s", messageID: UUID(), entries: [created, deleted])
        let preview = WorkspaceRollbackPlanner.preview(snapshot: snapshot, current: ["new.txt": created.after])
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
