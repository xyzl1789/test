import Darwin
import Foundation

/// 一张角色卡：名字、头像、人设/系统提示词，以及可选的绑定模型。
///
/// 头像有两种来源：内置占位图标（`avatarSymbol`，取 `builtinAvatarSymbols`
/// 中的一个），或者从相册选取的图片（`avatarImage`，`Characters/avatars/`
/// 下的文件名）。图片本身不写进 JSON，只在卡片里记文件名。
public struct CharacterCard: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var name: String
    /// 人设 / 系统提示词，进入该角色发言时的系统提示词。
    public var persona: String
    /// 可选的绑定模型：该角色发言时若设置就会使用它。
    public var model: String?
    /// 内置占位图标（SF Symbol 名）。
    public var avatarSymbol: String?
    /// 自定义头像图片的文件名（位于 `Characters/avatars/`）。
    public var avatarImage: String?
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        persona: String,
        model: String? = nil,
        avatarSymbol: String? = nil,
        avatarImage: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
    ) {
        self.id = id
        self.name = name
        self.persona = persona
        self.model = model
        self.avatarSymbol = avatarSymbol
        self.avatarImage = avatarImage
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case persona
        case model
        case avatarSymbol
        case avatarImage
        case createdAt
        case updatedAt
    }

    // persisted-read: 旧版本卡片可能缺可选字段或时间戳，缺的给默认值，不丢整条卡片；坏条目由 PreservedList 原样保留
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        persona = try container.decodeIfPresent(String.self, forKey: .persona) ?? ""
        model = try container.decodeIfPresent(String.self, forKey: .model)
        avatarSymbol = try container.decodeIfPresent(String.self, forKey: .avatarSymbol)
        avatarImage = try container.decodeIfPresent(String.self, forKey: .avatarImage)
        let created = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
        createdAt = created
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? created
    }
}

public enum CharacterStoreError: Error, Equatable, LocalizedError, Sendable {
    case emptyName
    case invalidName
    case duplicateName(String)
    case personaTooLong
    case invalidPersona
    case invalidModel
    case invalidAvatar
    case full
    case notFound
    case io(String)

    public var errorDescription: String? {
        switch self {
        case .emptyName: return "角色名称不能为空。"
        case .invalidName: return "角色名称需为单行，最多 \(CharacterStore.maximumNameLength) 个字符。"
        case let .duplicateName(name): return "已存在名为「\(name)」的角色卡，请换一个名称。"
        case .personaTooLong: return "人设提示词过长，最多 \(CharacterStore.maximumPersonaCharacters) 个字符。"
        case .invalidPersona: return "人设提示词包含无效字符。"
        case .invalidModel: return "绑定模型需为不含空格或换行的模型 ID，最多 \(CharacterStore.maximumModelLength) 个字符。"
        case .invalidAvatar: return "头像设置无效。"
        case .full: return "角色卡已达上限（\(CharacterStore.maximumCards) 张）。"
        case .notFound: return "找不到这张角色卡，它可能已被删除。"
        case let .io(reason): return "角色卡读写失败：\(reason)"
        }
    }
}

/// 角色卡存储：`Characters/characters.json`，同一目录下还有头像图片与文件锁。
/// 列表用 `PreservedList` 读取，单条坏卡片原样保留；整个文件读不出来时改名留档，
/// 只有留档成功才从头开始，绝不让下一次保存覆盖原文件。
public struct CharacterStore: Sendable {
    public static let folderName = "Characters"
    public static let maximumCards = 64
    public static let maximumNameLength = 40
    public static let maximumPersonaCharacters = 16 * 1024
    public static let maximumModelLength = 256
    public static let maximumAvatarBytes = 8 * 1024 * 1024
    /// 内置占位图标，全部是 iOS 16 就有的 SF Symbol。
    public static let builtinAvatarSymbols = [
        "person.crop.circle",
        "star.circle",
        "face.smiling",
        "pawprint.circle",
        "bolt.circle",
        "book.circle",
        "heart.circle",
        "globe",
    ]
    static let allowedAvatarExtensions: Set<String> = ["png", "jpg", "jpeg", "heic"]

    public let root: URL

    /// `root` 是应用的数据目录（`DataFolder.root`）。
    public init(root: URL) {
        self.root = root
    }

    public var directory: URL {
        root.appendingPathComponent(Self.folderName, isDirectory: true)
    }

    public var fileURL: URL {
        directory.appendingPathComponent("characters.json")
    }

    public var avatarsDirectory: URL {
        directory.appendingPathComponent("avatars", isDirectory: true)
    }

    private var lockURL: URL {
        directory.appendingPathComponent("characters.lock")
    }

    // MARK: - 读取

    /// 所有可读的角色卡，按创建顺序。读不出来的条目留在文件里。
    public func list() throws -> [CharacterCard] {
        try locked { try readList().items }
    }

    public func unreadableCount() throws -> Int {
        try locked { try readList().unreadable.count }
    }

    // MARK: - 增删改

    @discardableResult
    public func create(
        name: String,
        persona: String,
        model: String? = nil,
        avatarSymbol: String? = nil,
        avatarImage: String? = nil,
    ) throws -> CharacterCard {
        let cleanName = try Self.validatedName(name)
        let cleanPersona = try Self.validatedPersona(persona)
        let cleanModel = try Self.validatedModel(model)
        let cleanSymbol = try Self.validatedSymbol(avatarSymbol)
        let cleanImage = try Self.validatedAvatarImage(avatarImage)
        return try locked {
            var list = try readList()
            guard !list.items.contains(where: { $0.name.localizedCaseInsensitiveCompare(cleanName) == .orderedSame }) else {
                throw CharacterStoreError.duplicateName(cleanName)
            }
            guard list.items.count + list.unreadable.count < Self.maximumCards else {
                throw CharacterStoreError.full
            }
            let now = Date()
            let card = CharacterCard(
                name: cleanName,
                persona: cleanPersona,
                model: cleanModel,
                avatarSymbol: cleanSymbol,
                avatarImage: cleanImage,
                createdAt: now,
                updatedAt: now,
            )
            list.items.append(card)
            try writeList(list)
            return card
        }
    }

    @discardableResult
    public func update(_ card: CharacterCard) throws -> CharacterCard {
        let cleanName = try Self.validatedName(card.name)
        let cleanPersona = try Self.validatedPersona(card.persona)
        let cleanModel = try Self.validatedModel(card.model)
        let cleanSymbol = try Self.validatedSymbol(card.avatarSymbol)
        let cleanImage = try Self.validatedAvatarImage(card.avatarImage)
        return try locked {
            var list = try readList()
            guard let index = list.items.firstIndex(where: { $0.id == card.id }) else {
                throw CharacterStoreError.notFound
            }
            guard !list.items.contains(where: { $0.id != card.id && $0.name.localizedCaseInsensitiveCompare(cleanName) == .orderedSame }) else {
                throw CharacterStoreError.duplicateName(cleanName)
            }
            let old = list.items[index]
            if let oldImage = old.avatarImage, oldImage != cleanImage {
                removeAvatarFile(oldImage)
            }
            var updated = card
            updated.name = cleanName
            updated.persona = cleanPersona
            updated.model = cleanModel
            updated.avatarSymbol = cleanSymbol
            updated.avatarImage = cleanImage
            updated.updatedAt = Date()
            list.items[index] = updated
            try writeList(list)
            return updated
        }
    }

    /// 复制一张角色卡：新 id、新时间，名称自动加「副本」并避开重名，头像文件也会复制一份。
    @discardableResult
    public func duplicate(id: String) throws -> CharacterCard {
        let source = try locked { () -> CharacterCard in
            let list = try readList()
            guard let card = list.items.first(where: { $0.id == id }) else {
                throw CharacterStoreError.notFound
            }
            return card
        }
        var baseName = source.name + " 副本"
        if baseName.count > Self.maximumNameLength {
            baseName = String(baseName.prefix(Self.maximumNameLength))
        }
        let existing = try list()
        var name = baseName
        var suffix = 2
        while existing.contains(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
            let tail = " \(suffix)"
            let room = max(1, Self.maximumNameLength - tail.count)
            name = String(baseName.prefix(room)) + tail
            suffix += 1
        }
        let newID = UUID().uuidString.lowercased()
        var newImage: String?
        if let oldImage = source.avatarImage, let url = avatarImageURL(filename: oldImage),
           let data = try? Data(contentsOf: url),
           let ext = url.pathExtension.isEmpty ? nil : url.pathExtension.lowercased()
        {
            try ensureDirectory(avatarsDirectory)
            let filename = newID + "." + ext
            try? data.write(to: avatarsDirectory.appendingPathComponent(filename), options: .atomic)
            newImage = filename
        }
        return try locked {
            var list = try readList()
            guard list.items.count + list.unreadable.count < Self.maximumCards else {
                throw CharacterStoreError.full
            }
            let now = Date()
            let copy = CharacterCard(
                id: newID,
                name: name,
                persona: source.persona,
                model: source.model,
                avatarSymbol: source.avatarSymbol,
                avatarImage: newImage,
                createdAt: now,
                updatedAt: now,
            )
            list.items.append(copy)
            try writeList(list)
            return copy
        }
    }

    public func delete(id: String) throws {
        try locked {
            var list = try readList()
            guard let index = list.items.firstIndex(where: { $0.id == id }) else {
                throw CharacterStoreError.notFound
            }
            let removed = list.items.remove(at: index)
            if let image = removed.avatarImage {
                removeAvatarFile(image)
            }
            try writeList(list)
        }
    }

    // MARK: - 头像图片

    /// 把选好的图片写入 `Characters/avatars/`，并把文件名记到卡片上。
    @discardableResult
    public func saveAvatarImage(id: String, data: Data, fileExtension: String) throws -> CharacterCard {
        let ext = fileExtension.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard Self.allowedAvatarExtensions.contains(ext) else { throw CharacterStoreError.invalidAvatar }
        guard !data.isEmpty, data.count <= Self.maximumAvatarBytes else { throw CharacterStoreError.invalidAvatar }
        let filename = id + "." + ext
        try ensureDirectory(avatarsDirectory)
        let url = avatarsDirectory.appendingPathComponent(filename)
        do {
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            throw CharacterStoreError.io("无法保存头像图片：\(error.localizedDescription)")
        }
        return try locked {
            var list = try readList()
            guard let index = list.items.firstIndex(where: { $0.id == id }) else {
                throw CharacterStoreError.notFound
            }
            if let old = list.items[index].avatarImage, old != filename {
                removeAvatarFile(old)
            }
            list.items[index].avatarImage = filename
            list.items[index].avatarSymbol = nil
            list.items[index].updatedAt = Date()
            try writeList(list)
            return list.items[index]
        }
    }

    /// 卡片头像图片的路径；卡片没有图片或文件名不安全时返回 nil。
    public func avatarImageURL(for card: CharacterCard) -> URL? {
        guard let filename = card.avatarImage else { return nil }
        return avatarImageURL(filename: filename)
    }

    private func avatarImageURL(filename: String) -> URL? {
        guard let name = try? Self.validatedAvatarImage(filename) else { return nil }
        let url = avatarsDirectory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    private func removeAvatarFile(_ filename: String) {
        guard let name = try? Self.validatedAvatarImage(filename) else { return }
        try? FileManager.default.removeItem(at: avatarsDirectory.appendingPathComponent(name))
    }

    // MARK: - 校验

    private static func validatedName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CharacterStoreError.emptyName }
        guard trimmed.count <= maximumNameLength,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) || $0.value == 0 })
        else { throw CharacterStoreError.invalidName }
        return trimmed
    }

    private static func validatedPersona(_ persona: String) throws -> String {
        guard !persona.utf8.contains(0) else { throw CharacterStoreError.invalidPersona }
        guard persona.count <= maximumPersonaCharacters else { throw CharacterStoreError.personaTooLong }
        return persona
    }

    private static func validatedModel(_ model: String?) throws -> String? {
        guard let model else { return nil }
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        guard trimmed.count <= maximumModelLength,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) })
        else { throw CharacterStoreError.invalidModel }
        return trimmed
    }

    private static func validatedSymbol(_ symbol: String?) throws -> String? {
        guard let symbol else { return nil }
        let trimmed = symbol.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        guard builtinAvatarSymbols.contains(trimmed) else { throw CharacterStoreError.invalidAvatar }
        return trimmed
    }

    private static func validatedAvatarImage(_ image: String?) throws -> String? {
        guard let image else { return nil }
        if image.isEmpty { return nil }
        guard image == (image as NSString).lastPathComponent,
              !image.contains("/"), !image.contains("\\"), !image.contains(".."),
              image.utf8.count <= 128
        else { throw CharacterStoreError.invalidAvatar }
        let ext = (image as NSString).pathExtension.lowercased()
        guard allowedAvatarExtensions.contains(ext) else { throw CharacterStoreError.invalidAvatar }
        return image
    }

    // MARK: - 文件与锁

    private func locked<T>(_ operation: () throws -> T) throws -> T {
        if !FileManager.default.fileExists(atPath: directory.path) {
            return try operation()
        }
        let fd = lockURL.path.withCString { Darwin.open($0, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600) }
        guard fd >= 0 else {
            throw CharacterStoreError.io("无法打开角色卡锁（\(errno)）。")
        }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX) == 0 else {
            throw CharacterStoreError.io("无法锁定角色卡（\(errno)）。")
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try operation()
    }

    private func readList() throws -> PreservedList<CharacterCard> {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return PreservedList<CharacterCard>()
        }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw CharacterStoreError.io("无法读取角色卡列表：\(error.localizedDescription)")
        }
        do {
            return try JSONCoding.decode(PreservedList<CharacterCard>.self, from: data)
        } catch {
            guard UnreadableFile.setAside(fileURL) != nil else {
                throw CharacterStoreError.io("角色卡列表损坏且无法留档，已停止保存以免覆盖原文件。")
            }
            return PreservedList<CharacterCard>()
        }
    }

    private func writeList(_ list: PreservedList<CharacterCard>) throws {
        try ensureDirectory(directory)
        let data = try JSONCoding.encode(list)
        let url = fileURL
        do {
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            throw CharacterStoreError.io("无法写入角色卡列表：\(error.localizedDescription)")
        }
    }

    private func ensureDirectory(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw CharacterStoreError.io("无法创建 \(url.lastPathComponent)：\(error.localizedDescription)")
        }
    }
}
