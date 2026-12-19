import ApelinProtocol
import Foundation

/// Two device-wide choices, the mode and Ask Before Using the Screen,
/// synchronized to the receiving session on every send.
enum AgentPermissions {
    static var mode: ApprovalMode {
        get {
            UserDefaults.standard.string(forKey: "agent.permissionMode")
                .flatMap(ApprovalMode.init(rawValue:)) ?? .relaxed
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "agent.permissionMode") }
    }

    /// Ask Before Using the Screen (owner, 2026-10-30): on unless the reader
    /// turned it off. While on, the agent asks before every UI tree read,
    /// UI action and icli command, in every mode, and the host holds it to
    /// that (`ScreenConsent`).
    static var asksBeforeScreen: Bool {
        get { UserDefaults.standard.object(forKey: "agent.asksBeforeScreen") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "agent.asksBeforeScreen") }
    }

    /// 关闭逐次屏幕询问时，只有显式开启此项才允许智能体解锁；旧设置默认关闭。
    static var allowsUnlock: Bool {
        get { UserDefaults.standard.object(forKey: "agent.allowsUnlock") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "agent.allowsUnlock") }
    }

    /// 工具权限（设置 ▸ 权限模式 ▸ 工具权限）：每个工具的总是允许 / 每次询问 /
    /// 禁止，以及「总是允许」的路径作用域。以 JSON 存在设置里，随会话的 open
    /// 与每条消息下发给 agent；空表示全部按默认的每次询问。
    static var toolPolicies: [AgentToolPolicy] {
        get {
            guard let data = UserDefaults.standard.data(forKey: "agent.toolPolicies"),
                  let rules = try? JSONDecoder().decode([AgentToolPolicy].self, from: data)
            else { return [] }
            return rules
        }
        set {
            guard !newValue.isEmpty else {
                UserDefaults.standard.removeObject(forKey: "agent.toolPolicies")
                return
            }
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            UserDefaults.standard.set(data, forKey: "agent.toolPolicies")
        }
    }

    /// 一张策略表交给协议层随请求下发；空表返回 nil，表示不改动。
    static var toolPoliciesWire: [AgentToolPolicy]? {
        let rules = toolPolicies
        return rules.isEmpty ? nil : rules
    }

    static func title(for mode: ApprovalMode) -> String {
        switch mode {
        case .confirm: String(localized: "Strict")
        case .relaxed: String(localized: "Relaxed")
        case .full: String(localized: "Full")
        }
    }

    static var explanation: String {
        String(localized: "Strict: asks before commands and sensitive changes.\n\nRelaxed: runs these operations without asking, within the app’s permissions, but asks before any command that runs as root.\n\nFull: runs commands as root without asking too.")
    }
}
