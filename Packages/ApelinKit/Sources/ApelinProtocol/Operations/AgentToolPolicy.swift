import Foundation

/// 每个工具的独立权限策略（借鉴 Operit）：`ask` 每次询问（默认）、
/// `allow` 总是允许、`deny` 禁止。策略由 App 在会话的 open 与每条消息里
/// 下发，agent 按它判定，会话宿主对 `shell_run` 用同一份规则再核对一次。
///
/// 协议层只传字符串：判定用哪种语言写、用什么类型，属于两端各自的实现。
public struct AgentToolPolicy: Codable, Sendable, Hashable {
    /// 工具名：内置工具是 `AgentToolName` 的 rawValue，MCP 与代理扩展工具
    /// 按它们自己的名字。
    public var tool: String
    /// `ask`、`allow` 或 `deny`，见 ApelinAgent 的 `ToolPolicy`。
    public var policy: String
    /// 项目相对的路径前缀；空或缺失表示整个项目。
    public var scopes: [String]?

    public init(tool: String, policy: String, scopes: [String]? = nil) {
        self.tool = tool
        self.policy = policy
        self.scopes = scopes
    }

    private enum CodingKeys: String, CodingKey {
        case tool
        case policy
        case scopes
    }

    // persisted-read: 缺 scopes 的旧数据按默认读，坏条目不丢弃
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tool = try container.decode(String.self, forKey: .tool)
        policy = try container.decode(String.self, forKey: .policy)
        scopes = try container.decodeIfPresent([String].self, forKey: .scopes)
    }
}

/// 一次命令调用里算作「路径」的参数，两端读同一份规则：`--` 之后的每个
/// 参数、每个不以 `-` 开头的参数，以及每个 `--选项=值` 的值。可执行文件
/// 本身不算。`-o 文件` 这样分开写的值取不到，调用带路径作用域时因此退回
/// 询问，而不会误放行。
public enum ToolPolicyPathRule {
    public static func arguments(of argv: [String]) -> [String] {
        var paths: [String] = []
        var options = true
        for argument in argv.dropFirst() {
            if options, argument == "--" {
                options = false
                continue
            }
            if options, argument.hasPrefix("-"), argument != "-" {
                if let equals = argument.firstIndex(of: "=") {
                    let value = String(argument[argument.index(after: equals)...])
                    if !value.isEmpty {
                        paths.append(value)
                    }
                }
                continue
            }
            if argument != "-" {
                paths.append(argument)
            }
        }
        return paths
    }
}

/// 路径作用域前缀的读法，两端一致：去掉首尾空白、开头的 `./` 和结尾的
/// `/`，拒绝绝对路径、`~`、`.`、`..`、空组件和 NUL，按组件比较，
/// `Sources` 不覆盖 `Sources2`。
public enum ToolPolicyScopeRule {
    /// 前缀的组件；输入无法安全解释时 nil。
    public static func components(_ scope: String) -> [String]? {
        var text = scope.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.utf8.contains(0) else { return nil }
        while text.hasPrefix("./") {
            text.removeFirst(2)
        }
        while text.count > 1, text.hasSuffix("/") {
            text.removeLast()
        }
        guard !text.hasPrefix("/"), !text.hasPrefix("~") else { return nil }
        let parts = text.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty, !parts.contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        return parts
    }

    /// `path`（项目相对、已规范化）是否以某个作用域为前缀，按组件比较。
    public static func covers(_ path: String, scopes: [[String]]) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        return scopes.contains { scope in
            guard !scope.isEmpty, parts.count >= scope.count else { return false }
            return Array(parts.prefix(scope.count)) == scope
        }
    }
}