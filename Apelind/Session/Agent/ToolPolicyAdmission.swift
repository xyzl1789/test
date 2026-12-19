import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

/// 宿主对「工具权限」的第二次判定：会话带来与 agent 相同的一份策略，命中
/// `shell_run` 的「总是允许」时，命令的每个路径都要 canonicalise 到作用域
/// 之内才放行；规则带了路径作用域而路径解析不出的调用，按询问处理。别的
/// 工具宿主本来不判，agent 的 gate 已经判过。
enum ToolPolicyAdmission {
    enum Verdict {
        case allow
        case deny
        /// 没有规则、规则是询问，或者作用域没有覆盖这次调用。
        case ask
    }

    static func verdict(
        _ policies: [AgentToolPolicy],
        tool: String,
        spec: RunCodeSpec,
        directory: String,
        project: String,
    ) -> Verdict {
        guard let rule = policies.last(where: { $0.tool == tool }) else { return .ask }
        switch rule.policy {
        case "allow":
            return allows(rule, spec: spec, directory: directory, project: project) ? .allow : .ask
        case "deny":
            return .deny
        default:
            return .ask
        }
    }

    static func allows(
        _ rule: AgentToolPolicy,
        spec: RunCodeSpec,
        directory: String,
        project: String,
    ) -> Bool {
        let scopes = rule.scopes ?? []
        guard !scopes.isEmpty else { return true }
        var normalized: [[String]] = []
        for scope in scopes {
            guard let components = ToolPolicyScopeRule.components(scope) else { return false }
            normalized.append(components)
        }
        // 脚本里可以出现任何路径：带作用域时不认。
        guard case let .argv(argv) = spec else { return false }
        return ToolPolicyPathRule.arguments(of: argv).allSatisfy { argument in
            guard let relative = relativePath(argument, directory: directory, project: project) else { return false }
            return ToolPolicyScopeRule.covers(relative, scopes: normalized)
        }
    }

    /// `argument` 从 `directory`（canonical、在项目内）读出时的项目相对规范
    /// 路径：最长的已存在前缀先 realpath，剩下只允许普通组件，`..` 逃逸、
    /// 越出项目与悬空链接都是 nil。
    private static func relativePath(_ argument: String, directory: String, project: String) -> String? {
        guard !argument.isEmpty, !argument.hasPrefix("~"), !CanonicalPath.containsNUL(argument) else { return nil }
        let joined = argument.hasPrefix("/") ? argument : directory + "/" + argument
        let parts = CanonicalPath.components(joined).map(String.init)
        for count in stride(from: parts.count, through: 0, by: -1) {
            let prefix = "/" + parts.prefix(count).joined(separator: "/")
            guard let real = CanonicalPath.resolve(prefix) else {
                var metadata = stat()
                if lstat(prefix, &metadata) == 0 {
                    return nil
                }
                continue
            }
            let remainder = Array(parts.dropFirst(count))
            if remainder.contains("..") {
                return nil
            }
            guard CanonicalPath.isCanonical(real, inside: project) else { return nil }
            let rebuilt = ([real] + remainder).joined(separator: "/")
            let rootCount = CanonicalPath.components(project).count
            let rebuiltParts = CanonicalPath.components(rebuilt).map(String.init)
            guard rebuiltParts.count >= rootCount else { return nil }
            let rest = rebuiltParts.dropFirst(rootCount)
            return rest.isEmpty ? "." : rest.joined(separator: "/")
        }
        return nil
    }
}