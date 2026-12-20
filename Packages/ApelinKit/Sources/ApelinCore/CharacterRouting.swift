import Foundation

/// 一个会话与角色卡的关系：默认角色，以及可选的多角色参与者。
/// 两项都为空时，会话保持原有行为（不注入任何角色提示词）。
public struct CharacterChatBinding: Codable, Equatable, Sendable {
    public var defaultCharacterID: String?
    public var participantIDs: [String]?

    public init(defaultCharacterID: String? = nil, participantIDs: [String]? = nil) {
        self.defaultCharacterID = defaultCharacterID
        self.participantIDs = participantIDs
    }

    public var isEmpty: Bool {
        defaultCharacterID == nil && (participantIDs?.isEmpty ?? true)
    }
}

/// 一条已经选定角色的发言路线：只携带角色身份与提示词，不携带任何权限。
public struct CharacterRoute: Equatable, Sendable {
    public let id: String
    public let name: String
    public let persona: String
    public let model: String?

    public init(id: String, name: String, persona: String, model: String? = nil) {
        self.id = id
        self.name = name
        self.persona = persona
        self.model = model
    }

    /// 从角色卡生成路线。
    public init(card: CharacterCard) {
        self.init(id: card.id, name: card.name, persona: card.persona, model: card.model)
    }
}

/// 角色发言在消息文本里的归属标记，例如 `【角色：小助手】\n正文`。
/// 标记随提示词一起进入会话历史，回放时也能认出是哪位角色在说话。
public enum CharacterPrompt {
    public static let markerPrefix = "【角色："
    public static let markerSuffix = "】"

    public static func marker(_ name: String) -> String {
        markerPrefix + name + markerSuffix + "\n"
    }

    /// 带角色归属标记的消息文本。
    public static func promptText(_ text: String, for route: CharacterRoute) -> String {
        marker(route.name) + text
    }

    /// 拆出开头的角色标记：返回角色名与去掉标记后的正文；没有标记时名字为 nil。
    public static func parsePromptText(_ text: String) -> (name: String?, body: String) {
        guard text.hasPrefix(markerPrefix) else { return (nil, text) }
        let searchStart = text.index(text.startIndex, offsetBy: markerPrefix.count)
        guard let end = text.range(of: markerSuffix, range: searchStart..<text.endIndex) else {
            return (nil, text)
        }
        let name = String(text[searchStart..<end.lowerBound])
        guard !name.isEmpty, !name.contains("\n") else { return (nil, text) }
        var body = String(text[end.upperBound...])
        if body.hasPrefix("\n") { body.removeFirst() }
        return (name, body)
    }

    /// 某个角色的系统提示词：保留原有注入内容，再把该角色的人设作为独立一节附上。
    public static func systemPrompt(base: String, for route: CharacterRoute) -> String {
        let persona = route.persona.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !persona.isEmpty else {
            let trimmedBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmedBase
        }
        let block = """
        # 当前角色：\(route.name)
        你现在以角色「\(route.name)」的身份发言，始终保持该角色的设定。以下是角色设定：
        \(persona)
        """
        let trimmedBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedBase.isEmpty ? block : trimmedBase + "\n\n" + block
    }
}

/// 把一条用户消息路由到一个或多个角色：先看正文里点名的 @角色，
/// 再看会话参与的多角色列表，最后才用默认角色；都没有则不加角色。
public enum CharacterRouter {
    /// 正文中 `@角色名` 点名的角色 id，按出现顺序去重。
    /// 角色名按最长匹配优先，名字后面紧跟字母、数字、下划线或汉字时不算点名
    /// （避免 `@小明` 误配 `@小明同学`）。
    public static func mentions(in text: String, cards: [CharacterCard]) -> [String] {
        guard text.contains("@"), !cards.isEmpty else { return [] }
        let sorted = cards.sorted { $0.name.count > $1.name.count }
        var found: [String] = []
        var seen = Set<String>()
        let characters = Array(text)
        var index = 0
        while index < characters.count {
            if characters[index] == "@" {
                let nameStart = index + 1
                for card in sorted {
                    let nameCharacters = Array(card.name)
                    guard !nameCharacters.isEmpty, nameStart + nameCharacters.count <= characters.count else { continue }
                    guard Array(characters[nameStart..<(nameStart + nameCharacters.count)]) == nameCharacters else { continue }
                    let afterIndex = nameStart + nameCharacters.count
                    if afterIndex < characters.count, isNameCharacter(characters[afterIndex]) { continue }
                    if seen.insert(card.id).inserted {
                        found.append(card.id)
                    }
                    index = afterIndex - 1
                    break
                }
            }
            index += 1
        }
        return found
    }

    private static func isNameCharacter(_ character: Character) -> Bool {
        if character == "_" { return true }
        guard let scalar = character.unicodeScalars.first else { return false }
        if CharacterSet.alphanumerics.contains(scalar) { return true }
        switch scalar.value {
        case 0x3040 ... 0x30FF, 0x3400 ... 0x4DBF, 0x4E00 ... 0x9FFF, 0xAC00 ... 0xD7AF, 0xF900 ... 0xFAFF:
            return true
        default:
            return false
        }
    }

    /// 这条消息要交给哪些角色发言。
    public static func routes(
        in text: String,
        cards: [CharacterCard],
        binding: CharacterChatBinding?,
    ) -> [CharacterRoute] {
        guard !cards.isEmpty else { return [] }
        var byID: [String: CharacterCard] = [:]
        for card in cards {
            byID[card.id] = card
        }
        let mentioned = mentions(in: text, cards: cards).compactMap { byID[$0] }
        if !mentioned.isEmpty {
            return mentioned.map(CharacterRoute.init(card:))
        }
        if let participants = binding?.participantIDs, !participants.isEmpty {
            var seen = Set<String>()
            let chosen = participants.compactMap { id -> CharacterCard? in
                guard seen.insert(id).inserted else { return nil }
                return byID[id]
            }
            if !chosen.isEmpty {
                return chosen.map(CharacterRoute.init(card:))
            }
        }
        if let defaultID = binding?.defaultCharacterID, let card = byID[defaultID] {
            return [CharacterRoute(card: card)]
        }
        return []
    }
}
