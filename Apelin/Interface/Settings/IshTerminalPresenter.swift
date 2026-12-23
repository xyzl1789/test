import Foundation
import UIKit

/// iSH 的最小兼容入口。它只打开隔离目录并把配置显示给终端，
/// 不把系统 shell 冒充 Alpine，也不执行未经验证的 guest runtime。
enum IshTerminalPresenter {
    static func open(settings: IshSettings, from presenter: UIViewController) {
        let root = URL(fileURLWithPath: settings.dataDirectory.isEmpty ? IshSettings.defaultDataDirectory : settings.dataDirectory, isDirectory: true)
        let command = settings.startupCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "/bin/sh"
            : settings.startupCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = "printf '\\n[iSH] runtime adapter 未安装；未启动 Alpine guest。\\n[iSH] 已保存启动命令: %s\\n' '\(command.replacingOccurrences(of: "'", with: "'\\''"))'\n"
        TerminalPresenter.open(directory: root, from: presenter, initialInput: message)
    }
}
