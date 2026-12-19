import enum ApelinCore.CanonicalPath
import enum ApelinProtocol.AgentToolName
import enum ApelinProtocol.ToolPolicyPathRule
import enum ApelinProtocol.ToolPolicyScopeRule
import Darwin
import Foundation

/// 单个工具的权限策略（借鉴 Operit）：默认每次询问，用户可把某个工具设为
/// 总是允许或禁止，并把「总是允许」限定到工作区的路径作用域。
///
/// 强制必问的调用（强推、删分支、重置到远端、丢弃路径、屏幕同意、root
/// 命令等）在 `ApprovalPolicy.evaluate` 里已经先判过，任何规则都不改变它们。
public enum ToolPolicy: String, Sendable, Hashable, Codable, CaseIterable {
    /// 维持原有行为：按模式和预设决定。
    case ask
    /// 总是允许，仍受路径作用域与强制必问清单约束。
    case allow
    /// 禁止，每种模式都拒绝。
    case deny
}

/// 一条工具权限规则。`tool` 是工具名：内置工具用 `AgentToolName`，MCP 与
/// 代理扩展工具按它们自己的名字。`scopes` 是项目相对的路径前缀，任意一个
/// 覆盖即可；空表示整个项目。
public struct ToolPolicyRule: Sendable, Hashable, Codable {
    public var tool: String
    public var policy: ToolPolicy
    public var scopes: [String]

    public init(tool: String, policy: ToolPolicy, scopes: [String] = []) {
        self.tool = tool
        self.policy = policy
        self.scopes = scopes
    }

    public init(tool: AgentToolName, policy: ToolPolicy, scopes: [String] = []) {
        self.init(tool: tool.rawValue, policy: policy, scopes: scopes)
    }

    /// 「总是允许」记进证据的名字，前缀说明来源是新策略，不是模板或摘要
    /// 批准，也不是命令预设。
    public static let evidencePrefix = "tool-policy:"

    public var evidenceName: String {
        Self.evidencePrefix + tool
    }

    private enum CodingKeys: String, CodingKey {
        case tool
        case policy
        case scopes
    }

    /// 缺 `scopes` 的 JSON 读作空作用域（整个项目），不抛错。
    // persisted-read: 只给旧数据缺的 scopes 一个默认值，坏条目不会被丢弃
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tool = try container.decode(String.self, forKey: .tool)
        policy = try container.decode(ToolPolicy.self, forKey: .policy)
        scopes = try container.decodeIfPresent([String].self, forKey: .scopes) ?? []
    }
}

extension ToolPolicyRule {
    /// 这条规则说的是不是 `name` 这个工具。
    public func matches(tool name: String) -> Bool {
        tool == name
    }

    /// 这次调用涉及的每个路径是否都落在作用域之内。
    ///
    /// 作用域为空时整个项目都算。有作用域时，任何解析不出来的路径——脚本、
    /// 越出项目、`..` 逃逸、悬空链接、取不到值的选项——都不算覆盖，调用退回
    /// 询问。每个路径先 canonicalise，再按组件与作用域前缀比较。
    func coversPaths(_ facts: InvocationFacts, root: ScopedRoot) -> Bool {
        guard !scopes.isEmpty else { return true }
        var normalized: [[String]] = []
        for scope in scopes {
            guard let components = ToolPolicyScopeRule.components(scope) else { return false }
            normalized.append(components)
        }
        var arguments = facts.paths ?? []
        if let command = facts.command {
            switch command {
            case let .argv(argv):
                arguments += ToolPolicyPathRule.arguments(of: argv)
            case .shell, .script:
                // A shell line or a script can name any path inside it.
                return false
            }
        }
        for argument in arguments {
            guard let relative = root.policyRelativePath(argument, from: facts.workingDirectory),
                  ToolPolicyScopeRule.covers(relative, scopes: normalized)
            else { return false }
        }
        return true
    }
}

extension ScopedRoot {
    /// `argument` 从 `directory`（项目相对）读出时的规范项目相对路径。
    /// `..` 逃逸、越出项目、悬空链接或 NUL 时 nil：最长的已存在前缀先
    /// canonicalise，剩下的部分只允许普通组件。
    func policyRelativePath(_ argument: String, from directory: String) -> String? {
        guard !argument.hasPrefix("~"), !CanonicalPath.containsNUL(argument) else { return nil }
        let trimmed = argument.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let base = directory.isEmpty ? "." : directory
        guard mayReach(base) else { return nil }
        let joined = trimmed.hasPrefix("/") ? trimmed : (base as NSString).appendingPathComponent(trimmed)
        let absolute = joined.hasPrefix("/") ? joined : (path as NSString).appendingPathComponent(joined)
        let parts = Self.split(absolute)
        for count in stride(from: parts.count, through: 0, by: -1) {
            let prefix = "/" + parts.prefix(count).joined(separator: "/")
            guard let real = CanonicalPath.resolve(prefix) else {
                var info = stat()
                if lstat(prefix, &info) == 0 {
                    // A name that exists but does not resolve is a dangling link.
                    return nil
                }
                continue
            }
            let remainder = Array(parts.dropFirst(count))
            if remainder.contains("..") {
                return nil
            }
            guard contains(real) else { return nil }
            return relative(([real] + remainder).joined(separator: "/"))
        }
        return nil
    }
}