import ApelinCore
import UIKit

extension Notification.Name {
    static let charactersDidChange = Notification.Name("com.xyzl.apelin.test.charactersDidChange")
}

/// 角色卡头像的读取与缓存。设置页与聊天消息行共用：先看自定义图片，
/// 再看内置占位图标，最后退回通用人物图标。
enum CharacterAvatar {
    static func symbolName(for card: CharacterCard) -> String {
        card.avatarSymbol ?? "person.crop.circle"
    }

    static func image(for card: CharacterCard) -> UIImage? {
        if let url = CharacterStore(root: DataFolder.app.root).avatarImageURL(for: card),
           let image = UIImage(contentsOfFile: url.path)
        {
            return image
        }
        return UIImage(systemName: symbolName(for: card)) ?? UIImage(systemName: "person.crop.circle")
    }

    static func image(for card: CharacterCard, pointSize: CGFloat) -> UIImage? {
        guard let image = image(for: card) else { return nil }
        let configuration = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
        return image.applyingSymbolConfiguration(configuration) ?? image
    }
}

/// 聊天消息行按角色名找头像时使用的小缓存；角色卡变更或进入聊天页时刷新。
enum CharacterAvatarCache {
    private static var cards: [CharacterCard] = []

    static func reload() {
        cards = (try? CharacterStore(root: DataFolder.app.root).list()) ?? []
    }

    static func card(named name: String) -> CharacterCard? {
        if cards.isEmpty { reload() }
        return cards.first { $0.name == name }
    }

    static func image(named name: String) -> UIImage? {
        guard let card = card(named: name) else {
            return UIImage(systemName: "person.crop.circle")
        }
        return CharacterAvatar.image(for: card)
    }
}
