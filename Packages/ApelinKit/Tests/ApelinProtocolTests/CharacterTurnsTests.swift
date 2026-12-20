import ApelinCore
@testable import ApelinProtocol
import XCTest

final class CharacterTurnsTests: XCTestCase {
    private let permission = CharacterTurnPermission(
        approvalMode: .confirm,
        asksBeforeScreen: true,
        allowsUnlock: false,
        runMode: .plan,
        toolPolicies: [AgentToolPolicy(tool: "shell_run", policy: "ask", scopes: ["tmp"])],
    )

    func testNoCharacterKeepsTheOriginalSingleTurn() {
        let cards = [CharacterCard(id: "a", name: "甲", persona: "甲的设定")]
        let turns = CharacterTurnPlanner.plan(
            text: "原始消息",
            cards: cards,
            binding: nil,
            basePromptInjection: "基础",
            permission: permission,
        )
        XCTAssertEqual(turns.count, 1)
        XCTAssertNil(turns[0].character)
        XCTAssertEqual(turns[0].promptText, "原始消息")
        XCTAssertEqual(turns[0].promptInjection, "基础")
        XCTAssertNil(turns[0].model)
        XCTAssertEqual(turns[0].permission, permission)
    }

    func testSingleDefaultCharacterWrapsTextAndInjectionWithoutChangingPermission() {
        let card = CharacterCard(id: "a", name: "甲", persona: "甲的设定", model: "model-a")
        let turns = CharacterTurnPlanner.plan(
            text: "帮我写一段话",
            cards: [card],
            binding: CharacterChatBinding(defaultCharacterID: "a"),
            basePromptInjection: "基础",
            permission: permission,
        )
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turns[0].character?.id, "a")
        XCTAssertEqual(turns[0].promptText, "【角色：甲】\n帮我写一段话")
        XCTAssertTrue(turns[0].promptInjection.contains("基础"))
        XCTAssertTrue(turns[0].promptInjection.contains("甲的设定"))
        XCTAssertEqual(turns[0].model, "model-a")
        XCTAssertEqual(turns[0].permission, permission)
    }

    func testMultipleMentionedCharactersGetIndependentTurnsAndSharedPermission() {
        let a = CharacterCard(id: "a", name: "甲", persona: "设定甲", model: "model-a")
        let b = CharacterCard(id: "b", name: "乙", persona: "设定乙", model: nil)
        let turns = CharacterTurnPlanner.plan(
            text: "@甲 @乙 讨论一下",
            cards: [a, b],
            binding: CharacterChatBinding(defaultCharacterID: "b"),
            basePromptInjection: "基础",
            permission: permission,
        )
        XCTAssertEqual(turns.map(\.character?.id), ["a", "b"])
        XCTAssertNotEqual(turns[0].promptInjection, turns[1].promptInjection)
        XCTAssertTrue(turns[0].promptInjection.contains("设定甲"))
        XCTAssertFalse(turns[0].promptInjection.contains("设定乙"))
        XCTAssertTrue(turns[1].promptInjection.contains("设定乙"))
        XCTAssertEqual(turns[0].model, "model-a")
        XCTAssertNil(turns[1].model)
        // 跨角色发言的权限设置与原来完全一致，角色卡不能放宽审批或工具策略。
        for turn in turns {
            XCTAssertEqual(turn.permission, permission)
            XCTAssertEqual(turn.permission.approvalMode, .confirm)
            XCTAssertEqual(turn.permission.toolPolicies, permission.toolPolicies)
        }
    }

    func testUnknownMentionFallsBackToDefaultCharacter() {
        let card = CharacterCard(id: "a", name: "甲", persona: "设定甲")
        let turns = CharacterTurnPlanner.plan(
            text: "@不存在 你好",
            cards: [card],
            binding: CharacterChatBinding(defaultCharacterID: "a"),
            basePromptInjection: "",
            permission: permission,
        )
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turns[0].character?.id, "a")
        // 没有基础注入时提示词只包含该角色的一节。
        XCTAssertFalse(turns[0].promptInjection.hasPrefix("\n"))
    }
}
