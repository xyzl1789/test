import Foundation
import UIKit

/// iSH 的最小兼容入口。它只打开隔离目录并把配置显示给终端，
/// 不把系统 shell 冒充 Alpine，也不执行未经验证的 guest runtime。
enum IshTerminalPresenter {
    static func open(settings: IshSettings, from presenter: UIViewController) {
        var bootError: NSError?
        let booted = IshRuntimeBoot(
            DataFolder.app.ishRootfs.path,
            DataFolder.app.ish.path,
            &bootError
        )
        guard booted else {
            let message = bootError?.localizedDescription ?? IshRuntimeBootStatusMessage()
            let alert = UIAlertController(title: "iSH guest 启动失败", message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "确定", style: .default))
            presenter.present(alert, animated: true)
            return
        }
        let root = URL(fileURLWithPath: settings.dataDirectory.isEmpty ? IshSettings.defaultDataDirectory : settings.dataDirectory, isDirectory: true)
        let command = settings.startupCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "/bin/sh"
            : settings.startupCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        let workingDirectory = settings.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "/root"
            : settings.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let shellQuote: (String) -> String = { value in
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        let launch = "cd -- \(shellQuote(workingDirectory)) && exec \(command)"
        let pty = IshRuntimeGuestPTY()
        var startError: NSError?
        guard pty.startCommand(
            ["/bin/sh", "-c", launch],
            environment: settings.environment,
            columns: 80,
            rows: 24,
            onExit: nil,
            error: &startError
        ) else {
            let alert = UIAlertController(title: "iSH guest PTY 启动失败", message: startError?.localizedDescription, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "确定", style: .default))
            presenter.present(alert, animated: true)
            return
        }
        TerminalPresenter.open(directory: root, from: presenter, nativePTY: pty)
    }
}
