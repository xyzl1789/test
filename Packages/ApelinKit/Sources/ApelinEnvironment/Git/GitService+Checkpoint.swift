import ApelinCore
import ApelinGit
import ApelinProtocol
import Foundation

/// Checkpoint & Rewind's code half (`GitCheckpoint`): the work tree saved
/// before a message's run, and put back.
extension GitService {
    func checkpointSave(_ request: GitCheckpointSaveRequest) throws -> GitCheckpointSaveResponse {
        let repository = try open(request.projectID).repository
        let author = checkpointAuthor(repository)
        let commit = try mapped {
            try repository.saveCheckpoint(
                at: GitCheckpointRules.reference(for: request.messageID),
                message: "Checkpoint before message \(request.messageID.uuidString.lowercased())\n\nSaved by Apelin: every file the repository does not ignore, as it was before the run.\n",
                author: author,
                maximumFiles: GitCheckpointRules.maximumFiles,
                maximumBytes: GitCheckpointRules.maximumBytes,
            )
        }
        return GitCheckpointSaveResponse(commit: commit)
    }

    func checkpointRestore(_ request: GitCheckpointRestoreRequest) throws -> GitCheckpointRestoreResponse {
        let (project, _) = try open(request.projectID)
        guard let sessionID = request.sessionID else {
            throw ApelinError(.conflict, "受控工作区恢复需要创建快照的会话身份")
        }
        let store = WorkspaceRollbackStore(storageRoot: layout.data.root, projectID: request.projectID)
        switch request.action {
        case .recoveryPreview:
            let preview = try store.recoveryPreview(sessionID: sessionID, messageID: request.messageID, workspace: project.root)
            return GitCheckpointRestoreResponse(backupBranch: nil, written: 0, removed: 0, workspacePreview: preview)
        case .recover, .finish:
            guard let confirmed = request.confirmedPreview else { throw ApelinError(.conflict, "事务操作缺少确认清单") }
            if request.action == .finish {
                try store.finish(sessionID: sessionID, messageID: request.messageID, workspace: project.root, confirmedPreview: confirmed)
            } else {
                try store.recover(sessionID: sessionID, messageID: request.messageID, workspace: project.root, confirmedPreview: confirmed)
            }
            return GitCheckpointRestoreResponse(backupBranch: nil, written: 0, removed: 0)
        case .retire:
            try store.retireSuffix(sessionID: sessionID, messageID: request.messageID)
            return GitCheckpointRestoreResponse(backupBranch: nil, written: 0, removed: 0)
        case nil:
            break
        }
        if request.preview == true {
            let preview = try store.preview(sessionID: sessionID, messageID: request.messageID, workspace: project.root)
            return GitCheckpointRestoreResponse(backupBranch: nil, written: 0, removed: 0, workspacePreview: preview)
        }
        guard let confirmed = request.confirmedPreview else {
            throw ApelinError(.conflict, "恢复工作区前必须先展示并确认完整影响清单")
        }
        try store.apply(
            sessionID: sessionID,
            messageID: request.messageID,
            workspace: project.root,
            confirmedPreview: confirmed,
        )
        return GitCheckpointRestoreResponse(
            backupBranch: nil,
            written: confirmed.changes.filter { $0.operation != .delete }.count,
            removed: confirmed.changes.filter { $0.operation == .delete }.count,
            workspacePreview: confirmed,
        )
    }

    /// The author Settings ▸ Git names, else the repository's, else
    /// Apelin's own: a checkpoint is on no branch, and a missing author
    /// must not cost the reader the code they would go back to.
    private func checkpointAuthor(_ repository: GitRepository) -> GitSignature {
        (try? author(name: nil, email: nil, repository: repository))
            ?? GitSignature(name: "Apelin", email: "apelin@localhost")
    }
}
