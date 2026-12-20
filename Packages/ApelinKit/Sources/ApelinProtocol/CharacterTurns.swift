import ApelinCore
import Foundation

/// 一次发送里不变的权限设置：审批模式、屏幕/解锁授权、运行模式和单工具策略。
/// 角色只决定提示词与可选的绑定模型，这份权限对每一轮原样复制，绝不被角色改写。
public struct CharacterTurnPermission: Equatable, Sendable {
    public var approvalMode: ApprovalMode
    public var asksBeforeScreen: Bool
    public var allowsUnlock: Bool
    public var runMode: AgentRunMode
    public var toolPolicies: [AgentToolPolicy]

    public init(
        approvalMode: ApprovalMode,
        asksBeforeScreen: Bool,
        allowsUnlock: Bool,
        runMode: AgentRunMode,
        toolPolicies: [AgentToolPolicy] = [],
    ) {
        self.approvalMode = approvalMode
        self.asksBeforeScreen = asksBeforeScreen
        self.allowsUnlock = allowsUnlock
        self.runMode = runMode
        self.toolPolicies = toolPolicies
    }
}

/// 一轮要发出去的发言：角色（无角色时为 nil）、文本、系统提示词与可选模型。
public struct CharacterTurn: Equatable, Sendable {
    public var character: CharacterRoute?
    public var promptText: String
    public var promptInjection: String
    /// 只有角色卡绑定了模型时才非空；nil 表示沿用会话当前模型。
    public var model: String?
    public var permission: CharacterTurnPermission

    public init(
        character: CharacterRoute?,
        promptText: String,
        promptInjection: String,
        model: String?,
        permission: CharacterTurnPermission,
    ) {
        self.character = character
        self.promptText = promptText
        self.promptInjection = promptInjection
        self.model = model
        self.permission = permission
    }
}

/// 把用户消息和角色卡合成为发送计划。没有角色时只生成一轮，文本、提示词与
/// 权限都和原来完全一致，保证无角色/单角色会话的行为不变。
public enum CharacterTurnPlanner {
    public static func plan(
        text: String,
        cards: [CharacterCard],
        binding: CharacterChatBinding?,
        basePromptInjection: String,
        permission: CharacterTurnPermission,
    ) -> [CharacterTurn] {
        let routes = CharacterRouter.routes(in: text, cards: cards, binding: binding)
        guard !routes.isEmpty else {
            return [CharacterTurn(
                character: nil,
                promptText: text,
                promptInjection: basePromptInjection,
                model: nil,
                permission: permission,
            )]
        }
        return routes.map { route in
            CharacterTurn(
                character: route,
                promptText: CharacterPrompt.promptText(text, for: route),
                promptInjection: CharacterPrompt.systemPrompt(base: basePromptInjection, for: route),
                model: route.model,
                // 权限来自调用方同一份设置，不读取角色卡的任何字段。
                permission: permission,
            )
        }
    }
}
