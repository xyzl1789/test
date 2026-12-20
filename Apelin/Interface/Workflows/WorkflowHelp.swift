import UIKit

/// 工作流页面上手帮助的共用文案与弹窗：面向第一次使用的读者，说明每一步是什么、
/// 变量怎么写、结果去哪里看，以及审批与项目范围。
@MainActor
enum WorkflowHelp {
    static let points: [String] = [
        "工作流就是把几步 AI 任务按顺序自动做：每一步都是这个项目里的一个独立会话，不是同一段对话。",
        "提示词里可以用 {{变量名}} 引用输入变量；变量在启动前填写，有默认值可以不填。没加变量就别写 {{}}。",
        "上一步的结果用 {{previous}} 引用，第 N 步的结果用 {{step1}}、{{step2}}… 引用。",
        "每一步的结果和失败原因都在运行记录里，点开步骤就能看到。",
        "运行中可以暂停；暂停或中断后点「继续运行」从被打断的步骤继续；失败后可以改提示词再运行。",
        "需要审批或回答的操作会停下来等你决定，工作流不会替你批准，也不会跳过。",
        "工作流只属于当前项目，定时触发也只在当前项目里运行。",
        "编辑工作流可以设置每天或间隔定时；错过多个时间点只补最近一次，已有未结束的运行时会跳过并记录；暂停或取消运行会同步停止定时。",
    ]

    static var message: String {
        points.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n\n")
    }

    static func present(from controller: UIViewController, title: String = "工作流怎么用") {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "知道了", style: .cancel))
        controller.present(alert, animated: true)
    }
}
