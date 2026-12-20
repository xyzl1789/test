import ApelinCore
import Foundation
import XCTest

final class CharacterStoreTests: XCTestCase {
    private func makeRoot() throws -> URL {
        let root = try temporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testCreateUpdateDuplicateDeleteAndAvatarFiles() throws {
        let root = try makeRoot()
        let store = CharacterStore(root: root)

        let first = try store.create(name: "  小助手 ", persona: "你是耐心的助手。", model: "dp-model", avatarSymbol: "star.circle")
        XCTAssertEqual(first.name, "小助手")
        XCTAssertEqual(first.model, "dp-model")
        XCTAssertEqual(first.avatarSymbol, "star.circle")
        XCTAssertEqual(try store.list(), [first])

        // 重名被拒绝。
        XCTAssertThrowsError(try store.create(name: "小助手", persona: "")) {
            XCTAssertEqual($0 as? CharacterStoreError, .duplicateName("小助手"))
        }

        // 修改：保留 id 和创建时间，更新时间和字段。
        var changed = first
        changed.name = "助手二号"
        changed.persona = "新的设定"
        changed.model = "  "
        let updated = try store.update(changed)
        XCTAssertEqual(updated.id, first.id)
        XCTAssertEqual(updated.createdAt, first.createdAt)
        XCTAssertEqual(updated.name, "助手二号")
        XCTAssertEqual(updated.persona, "新的设定")
        XCTAssertNil(updated.model)

        // 复制：新 id、副本名称、内容一致。
        let copy = try store.duplicate(id: updated.id)
        XCTAssertNotEqual(copy.id, updated.id)
        XCTAssertEqual(copy.name, "助手二号 副本")
        XCTAssertEqual(copy.persona, updated.persona)
        let secondCopy = try store.duplicate(id: updated.id)
        XCTAssertEqual(secondCopy.name, "助手二号 副本 2")
        XCTAssertEqual(try store.list().count, 3)

        // 头像图片写入文件并记到卡片上。
        let withImage = try store.saveAvatarImage(id: updated.id, data: Data([0x89, 0x50, 0x4E, 0x47]), fileExtension: "png")
        XCTAssertEqual(withImage.avatarImage, updated.id + ".png")
        XCTAssertNil(withImage.avatarSymbol)
        let imageURL = try XCTUnwrap(store.avatarImageURL(for: withImage))
        XCTAssertTrue(FileManager.default.fileExists(atPath: imageURL.path))

        // 再复制时头像文件也会复制一份。
        let imageCopy = try store.duplicate(id: updated.id)
        XCTAssertNotEqual(imageCopy.avatarImage, withImage.avatarImage)
        let copiedURL = try XCTUnwrap(store.avatarImageURL(for: imageCopy))
        XCTAssertTrue(FileManager.default.fileExists(atPath: copiedURL.path))

        // 删除会移除卡片和自己的头像文件。
        try store.delete(id: imageCopy.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copiedURL.path))
        XCTAssertFalse(try store.list().contains { $0.id == imageCopy.id })
        XCTAssertThrowsError(try store.delete(id: "missing")) {
            XCTAssertEqual($0 as? CharacterStoreError, .notFound)
        }
    }

    func testBadEntriesArePreservedWhenOtherCardsAreSaved() throws {
        let root = try makeRoot()
        let store = CharacterStore(root: root)
        let good = try store.create(name: "可用角色", persona: "设定")

        // 往文件里插入一条坏条目（缺 name），再通过一次正常保存写回。
        let bad: JSONValue = .object(["id": .string("broken-id")])
        var raw = try JSONCoding.decode([JSONValue].self, from: Data(contentsOf: store.fileURL))
        raw.insert(bad, at: 0)
        try JSONCoding.encode(raw).write(to: store.fileURL, options: .atomic)

        XCTAssertEqual(try store.list(), [good])
        XCTAssertEqual(try store.unreadableCount(), 1)

        let added = try store.create(name: "新角色", persona: "另一个设定")
        XCTAssertEqual(try store.list().map(\.id), [good.id, added.id])
        let written = try JSONCoding.decode([JSONValue].self, from: Data(contentsOf: store.fileURL))
        XCTAssertEqual(written.count, 3)
        XCTAssertEqual(written.first?["id"]?.stringValue, "broken-id")
    }

    func testWholeFileThatDoesNotReadIsSetAsideNotOverwritten() throws {
        let root = try makeRoot()
        let store = CharacterStore(root: root)
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: store.fileURL)

        XCTAssertEqual(try store.list(), [])
        let names = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("characters.json.unreadable-") })

        _ = try store.create(name: "重新开始", persona: "设定")
        XCTAssertEqual(try store.list().map(\.name), ["重新开始"])
    }

    func testDecodingAcceptsMissingOptionalFieldsAndIgnoresUnknownKeys() throws {
        let json = """
        [{"id":"old-card","name":"旧角色","persona":"旧设定","unknownField":123}]
        """
        let cards = try JSONCoding.decode(PreservedList<CharacterCard>.self, from: Data(json.utf8))
        XCTAssertEqual(cards.items.count, 1)
        let card = cards.items[0]
        XCTAssertEqual(card.id, "old-card")
        XCTAssertEqual(card.name, "旧角色")
        XCTAssertEqual(card.persona, "旧设定")
        XCTAssertNil(card.model)
        XCTAssertNil(card.avatarSymbol)
        XCTAssertNil(card.avatarImage)
        XCTAssertEqual(card.createdAt, Date(timeIntervalSince1970: 0))
        XCTAssertEqual(card.updatedAt, Date(timeIntervalSince1970: 0))
    }

    func testValidationRejectsInvalidFields() throws {
        let root = try makeRoot()
        let store = CharacterStore(root: root)
        XCTAssertThrowsError(try store.create(name: "  ", persona: "")) {
            XCTAssertEqual($0 as? CharacterStoreError, .emptyName)
        }
        XCTAssertThrowsError(try store.create(name: "换行\n名字", persona: "")) {
            XCTAssertEqual($0 as? CharacterStoreError, .invalidName)
        }
        XCTAssertThrowsError(try store.create(name: "角色", persona: "", model: "带 空格")) {
            XCTAssertEqual($0 as? CharacterStoreError, .invalidModel)
        }
        XCTAssertThrowsError(try store.create(name: "角色", persona: "", avatarSymbol: "not.a.symbol")) {
            XCTAssertEqual($0 as? CharacterStoreError, .invalidAvatar)
        }
    }

    func testRoutingMentionsParticipantsDefaultAndPromptIndependence() {
        let a = CharacterCard(id: "a", name: "小明", persona: "性格活泼", model: "m-a")
        let b = CharacterCard(id: "b", name: "小明同学", persona: "沉稳", model: nil)
        let c = CharacterCard(id: "c", name: "旁白", persona: "只做旁白")
        let cards = [a, b, c]

        // 最长匹配 + 边界：@小明同学 匹配 b，不会拆成 a。
        XCTAssertEqual(CharacterRouter.mentions(in: "请 @小明同学 和 @旁白 一起说", cards: cards), ["b", "c"])
        XCTAssertEqual(CharacterRouter.mentions(in: "@小明同学你好", cards: cards), [])
        XCTAssertEqual(CharacterRouter.mentions(in: "重复 @小明 @小明", cards: cards), ["a"])
        XCTAssertEqual(CharacterRouter.mentions(in: "没有点名", cards: cards), [])

        // 点名优先于参与者列表与默认角色。
        let binding = CharacterChatBinding(defaultCharacterID: "c", participantIDs: ["a", "b"])
        let mentioned = CharacterRouter.routes(in: "@小明 发言", cards: cards, binding: binding)
        XCTAssertEqual(mentioned.map(\.id), ["a"])
        XCTAssertEqual(mentioned.map(\.model), ["m-a"])

        // 没有点名时用参与者列表（多个角色）。
        let group = CharacterRouter.routes(in: "大家好", cards: cards, binding: binding)
        XCTAssertEqual(group.map(\.id), ["a", "b"])

        // 只有默认角色时用默认角色。
        let single = CharacterRouter.routes(in: "大家好", cards: cards, binding: CharacterChatBinding(defaultCharacterID: "c"))
        XCTAssertEqual(single.map(\.id), ["c"])

        // 没有任何设置时不加角色，行为与原来一致。
        XCTAssertTrue(CharacterRouter.routes(in: "大家好", cards: cards, binding: nil).isEmpty)
        XCTAssertTrue(CharacterRouter.routes(in: "大家好", cards: cards, binding: CharacterChatBinding(defaultCharacterID: "missing")).isEmpty)

        // 带标记的提示词可以还原出角色名与正文。
        let route = CharacterRoute(card: a)
        let marked = CharacterPrompt.promptText("你好呀", for: route)
        let parsed = CharacterPrompt.parsePromptText(marked)
        XCTAssertEqual(parsed.name, "小明")
        XCTAssertEqual(parsed.body, "你好呀")
        XCTAssertNil(CharacterPrompt.parsePromptText("没有标记的文本").name)
        XCTAssertEqual(CharacterPrompt.parsePromptText("没有标记的文本").body, "没有标记的文本")

        // 每个角色的系统提示词各自独立，并保留原有注入内容。
        let routeB = CharacterRoute(card: b)
        let promptA = CharacterPrompt.systemPrompt(base: "基础设定", for: route)
        let promptB = CharacterPrompt.systemPrompt(base: "基础设定", for: routeB)
        XCTAssertTrue(promptA.hasPrefix("基础设定"))
        XCTAssertTrue(promptA.contains("性格活泼"))
        XCTAssertFalse(promptA.contains("沉稳"))
        XCTAssertTrue(promptB.contains("沉稳"))
        XCTAssertFalse(promptB.contains("性格活泼"))
        XCTAssertNotEqual(promptA, promptB)
        XCTAssertEqual(CharacterPrompt.systemPrompt(base: "", for: routeB), "# 当前角色：小明同学\n你现在以角色「小明同学」的身份发言，始终保持该角色的设定。以下是角色设定：\n沉稳")
    }
}
