import AppKit

/// Commit and Update for Subversion working copies: the same Changes list and commit box as a Git repository,
/// with `svn commit` (whole files, straight to the server) and `svn update` behind them.
extension AppStore {
    func commitSubversion(in project: Project) {
        let message = project.commitMessage
        let targets = project.includedChanges
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showToast(L("Write a commit message first", "先写提交说明"))
            focusCommitMessage()
            return
        }
        guard !targets.isEmpty else {
            showToast(L("Tick the files to commit", "先勾选要提交的文件"))
            return
        }
        if targets.contains(where: { project.excludedLines[$0.path]?.isEmpty == false }) {
            showToast(L("Subversion commits whole files · tick the lines left out back in first",
                        "SVN 只能整文件提交 · 请先把取消勾选的行重新勾上"))
            return
        }
        if targets.contains(where: { $0.kind == .conflicted }) {
            showToast(L("Resolve the conflicts first", "请先解决冲突"))
            return
        }
        guard viewer.saveEdits() else { return }
        project.isCommitting = true
        Task { @MainActor [weak self, weak project] in
            guard let self, let project else { return }
            defer { project.isCommitting = false }
            do {
                let result = try await SVN.commit(message: message, changes: targets, in: project.url)
                if project.commitMessage == message { project.commitMessage = "" }
                self.afterHistoryChanged(project)
                let files = result.fileCount == 1 ? L("1 file", "1 个文件") : L("\(result.fileCount) files", "\(result.fileCount) 个文件")
                let revision = result.revision.isEmpty ? "" : " · r\(result.revision)"
                self.showToast(L("Committed \(files)\(revision)", "已提交 \(files)\(revision)"))
            } catch {
                project.refresh()
                self.showFailure(L("Commit failed", "提交失败"), error)
            }
        }
    }

    func updateSubversion(in project: Project) {
        guard viewer.saveEdits() else { return }
        runActivity(L("Updating…", "正在更新…"), in: project) { [weak self] in
            do {
                let summary = try await SVN.update(in: project.url)
                guard let self else { return }
                self.afterBranchesChanged(project)
                await project.refreshAndWait()
                if project.status.conflictCount > 0 {
                    self.showToast(L("Updated · \(project.status.conflictCount) conflicted · resolve them in Changes",
                                     "已更新 · \(project.status.conflictCount) 个冲突 · 请在变更列表中处理"))
                } else {
                    self.showToast(summary.isEmpty ? L("Updated", "已更新") : summary)
                }
            } catch {
                guard let self else { return }
                project.refresh()
                self.showFailure(L("Update failed", "更新失败"), error)
            }
        }
    }
}
