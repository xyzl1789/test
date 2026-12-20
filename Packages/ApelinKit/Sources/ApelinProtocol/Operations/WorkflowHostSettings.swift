import ApelinCore
import Foundation

/// 主应用同步给会话宿主的运行设置快照：定时触发在应用未打开时也要按与手动运行
/// 相同的审批模式、屏幕询问、工具权限策略与模型选择打开无头会话。
///
/// 快照由主应用写成 `<数据目录>/Workflows/host-settings.json`；会话宿主只读取，
/// 不写回。快照缺失或读不出来时使用 `strictDefault`（严格模式、屏幕逐次询问、
/// 不允许自动解锁、没有工具放行规则），绝不会因为缺少快照而放宽审批。
public struct WorkflowHostSettings: Codable, Sendable {
    public var approvalMode: ApprovalMode
    public var asksBeforeScreen: Bool
    public var allowsUnlock: Bool
    public var toolPolicies: PreservedList<AgentToolPolicy>
    public var provider: AgentProvider?
    public var accountID: String?
    public var model: String?
    public var modelDefaults: AgentModelDefaults?
    public var reasoningEffort: AgentReasoningEffort?
    public var serviceTier: AgentServiceTier?
    public var modelParameters: AgentModelParameters?
    public var modelLimits: AgentModelLimits?
    public var promptInjection: String?
    public var mcpServers: [MCPConnection]?
    public var updatedAt: Date

    public init(
        approvalMode: ApprovalMode = .confirm,
        asksBeforeScreen: Bool = true,
        allowsUnlock: Bool = false,
        toolPolicies: PreservedList<AgentToolPolicy> = PreservedList(),
        provider: AgentProvider? = nil,
        accountID: String? = nil,
        model: String? = nil,
        modelDefaults: AgentModelDefaults? = nil,
        reasoningEffort: AgentReasoningEffort? = nil,
        serviceTier: AgentServiceTier? = nil,
        modelParameters: AgentModelParameters? = nil,
        modelLimits: AgentModelLimits? = nil,
        promptInjection: String? = nil,
        mcpServers: [MCPConnection]? = nil,
        updatedAt: Date = Date(),
    ) {
        self.approvalMode = approvalMode
        self.asksBeforeScreen = asksBeforeScreen
        self.allowsUnlock = allowsUnlock
        self.toolPolicies = toolPolicies
        self.provider = provider
        self.accountID = accountID
        self.model = model
        self.modelDefaults = modelDefaults
        self.reasoningEffort = reasoningEffort
        self.serviceTier = serviceTier
        self.modelParameters = modelParameters
        self.modelLimits = modelLimits
        self.promptInjection = promptInjection
        self.mcpServers = mcpServers
        self.updatedAt = updatedAt
    }

    /// 没有快照时用的最严格默认值。
    public static let strictDefault = WorkflowHostSettings()

    /// 工具权限策略交给协议层；空表返回 nil，表示全部按默认的每次询问。
    public var toolPoliciesWire: [AgentToolPolicy]? {
        let items = toolPolicies.items
        return items.isEmpty ? nil : items
    }
}
