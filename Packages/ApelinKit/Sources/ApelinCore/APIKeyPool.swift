import Darwin
import Foundation

/// 密钥脱敏：界面上任何时候都只显示掩码与末尾四位，从不显示完整密钥。
public enum APIKeyMask {
    public static func mask(_ secret: String) -> String {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 4 else { return "••••" }
        return "••••" + String(trimmed.suffix(4))
    }
}

/// 池里的一把密钥：原始密钥（账号当前 `access`）或额外添加的一把。
public struct APIKeyPoolEntry: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let secret: String
    public let isOriginal: Bool

    public init(id: String, secret: String, isOriginal: Bool) {
        self.id = id
        self.secret = secret
        self.isOriginal = isOriginal
    }

    public var masked: String {
        APIKeyMask.mask(secret)
    }
}

/// 密钥池的第二把及以后的密钥存在同一份钥匙串凭据的 `extras["keyPool"]` 里：
/// 一个 JSON 字符串，数组项为 `{id, key}`。原始密钥仍是 `access`，因此单密钥
/// 账号不受影响，接口格式等其他 extras 也原样保留。
public enum APIKeyPoolCodec {
    public static let extrasKey = "keyPool"
    public static let originalID = "primary"
    public static let maximumPoolSize = 16
    public static let maximumKeyLength = 4096

    private struct StoredKey: Codable {
        var id: String
        var key: String
    }

    /// 校验用户输入的新密钥：非空，不含空白或控制字符，长度不超过上限。
    public static func validatedSecret(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maximumKeyLength else { return nil }
        guard !trimmed.unicodeScalars.contains(where: {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
        }) else { return nil }
        return trimmed
    }

    /// 把账号的原始密钥与 extras 中保存的额外密钥合成为池（原始密钥永远第一把）。
    public static func entries(original: String, extrasValue: String?) -> [APIKeyPoolEntry] {
        var result = [APIKeyPoolEntry(id: originalID, secret: original, isOriginal: true)]
        guard let extrasValue, let data = extrasValue.data(using: .utf8),
              let stored = try? JSONDecoder().decode([StoredKey].self, from: data)
        else { return result }
        var seen = Set<String>([original])
        for item in stored {
            guard item.id != originalID, !item.id.isEmpty, seen.insert(item.key).inserted else { continue }
            guard validatedSecret(item.key) != nil else { continue }
            result.append(APIKeyPoolEntry(id: item.id, secret: item.key, isOriginal: false))
            if result.count >= maximumPoolSize { break }
        }
        return result
    }

    /// 只编码额外密钥（不含原始密钥），写回 `extras["keyPool"]`。
    public static func extrasValue(for entries: [APIKeyPoolEntry]) -> String? {
        let stored = entries.filter { !$0.isOriginal }.map { StoredKey(id: $0.id, key: $0.secret) }
        guard !stored.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(stored) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 生成一个规范的新密钥条目 id（不与已有 id 重复）。
    public static func newID(existing: Set<String>) -> String {
        var candidate = UUID().uuidString.lowercased()
        while existing.contains(candidate) {
            candidate = UUID().uuidString.lowercased()
        }
        return candidate
    }
}

/// 一把密钥的使用记录：使用次数、最后使用时间与最近失败原因（不含密钥本身）。
public struct KeyPoolFailure: Codable, Equatable, Sendable {
    public var reason: String
    public var at: Date

    public init(reason: String, at: Date = Date()) {
        self.reason = reason
        self.at = at
    }
}

public struct KeyPoolUsage: Codable, Equatable, Sendable {
    public var id: String
    public var useCount: Int
    public var lastUsedAt: Date?
    public var lastFailure: KeyPoolFailure?

    public init(id: String, useCount: Int = 0, lastUsedAt: Date? = nil, lastFailure: KeyPoolFailure? = nil) {
        self.id = id
        self.useCount = useCount
        self.lastUsedAt = lastUsedAt
        self.lastFailure = lastFailure
    }
}

/// 某个账号的密钥池使用记录，按账号 id 存盘。
public struct KeyPoolAccountState: Codable, Equatable, Sendable {
    public var accountID: String
    public var entries: [KeyPoolUsage]

    public init(accountID: String, entries: [KeyPoolUsage] = []) {
        self.accountID = accountID
        self.entries = entries
    }
}

/// 密钥池使用记录的文件存储：`KeyPools/state.json`，`PreservedList` 读取并保留坏条目，
/// 整个文件读不出来时改名留档；所有改写都在文件锁里读-改-写。
public struct KeyPoolStore: Sendable {
    public static let folderName = "KeyPools"
    private let root: URL

    public init(root: URL) {
        self.root = root
    }

    public var directory: URL {
        root.appendingPathComponent(Self.folderName, isDirectory: true)
    }

    public var fileURL: URL {
        directory.appendingPathComponent("state.json")
    }

    private var lockURL: URL {
        directory.appendingPathComponent("keypools.lock")
    }

    /// 只读查询某个账号的记录，不改动文件。
    public func state(for accountID: String) -> KeyPoolAccountState? {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONCoding.decode(PreservedList<KeyPoolAccountState>.self, from: data)
        else { return nil }
        return list.items.first { $0.accountID == accountID }
    }

    /// 在文件锁内读取、修改并写回某个账号的记录；其他账号与坏条目原样保留。
    @discardableResult
    public func update(
        accountID: String,
        _ change: (inout KeyPoolAccountState) -> Void,
    ) throws -> KeyPoolAccountState {
        try ensureDirectory(directory)
        let fd = lockURL.path.withCString { Darwin.open($0, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600) }
        guard fd >= 0 else { throw KeyPoolStoreError.io("无法打开密钥池锁（\(errno)）。") }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw KeyPoolStoreError.io("无法锁定密钥池（\(errno)）。") }
        defer { _ = flock(fd, LOCK_UN) }

        var list = try readList()
        var state: KeyPoolAccountState
        if let index = list.items.firstIndex(where: { $0.accountID == accountID }) {
            state = list.items[index]
        } else {
            state = KeyPoolAccountState(accountID: accountID)
        }
        change(&state)
        if let index = list.items.firstIndex(where: { $0.accountID == accountID }) {
            list.items[index] = state
        } else {
            list.items.append(state)
        }
        try writeList(list)
        return state
    }

    private func readList() throws -> PreservedList<KeyPoolAccountState> {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return PreservedList<KeyPoolAccountState>()
        }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw KeyPoolStoreError.io("无法读取密钥池记录：\(error.localizedDescription)")
        }
        do {
            return try JSONCoding.decode(PreservedList<KeyPoolAccountState>.self, from: data)
        } catch {
            guard UnreadableFile.setAside(fileURL) != nil else {
                throw KeyPoolStoreError.io("密钥池记录损坏且无法留档，已停止保存以免覆盖原文件。")
            }
            return PreservedList<KeyPoolAccountState>()
        }
    }

    private func writeList(_ list: PreservedList<KeyPoolAccountState>) throws {
        try ensureDirectory(directory)
        let data = try JSONCoding.encode(list)
        do {
            try data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            throw KeyPoolStoreError.io("无法写入密钥池记录：\(error.localizedDescription)")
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
            throw KeyPoolStoreError.io("无法创建 \(url.lastPathComponent)：\(error.localizedDescription)")
        }
    }
}

public enum KeyPoolStoreError: Error, Equatable, LocalizedError, Sendable {
    case io(String)

    public var errorDescription: String? {
        switch self {
        case let .io(reason): return "密钥池记录读写失败：\(reason)"
        }
    }
}

/// 判断哪种失败应该换下一把密钥：401、429、5xx 与网络错误。
public enum KeyPoolFailureClass {
    /// `httpStatus` 为 nil 表示网络错误（请求没有拿到 HTTP 状态码）。
    public static func shouldRotate(httpStatus: Int?) -> Bool {
        guard let status = httpStatus else { return true }
        return status == 401 || status == 429 || (500 ... 599).contains(status)
    }

    public static func reason(httpStatus: Int?) -> String {
        guard let status = httpStatus else { return "网络错误" }
        return "HTTP \(status)"
    }

    /// 只记录归类后的简短原因，绝不把服务端正文、URL 或密钥写进去。
    public static func networkReason(for error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut: return "网络超时"
            case .notConnectedToInternet: return "网络不可用"
            case .networkConnectionLost: return "连接中断"
            case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed: return "无法连接主机"
            default: return "网络错误"
            }
        }
        if error is CancellationError { return "已取消" }
        return "网络错误"
    }
}

/// 运行期密钥池：按顺序使用密钥，失败时切到下一把；使用次数、最后使用时间与
/// 最近失败原因写入 `KeyPoolStore`。所有状态读写都在锁内，不产生并发竞态。
public final class APIKeyPool: @unchecked Sendable {
    public struct Key: Equatable, Sendable {
        public let id: String
        public let secret: String
        public let isOriginal: Bool

        public init(id: String, secret: String, isOriginal: Bool) {
            self.id = id
            self.secret = secret
            self.isOriginal = isOriginal
        }
    }

    public let accountID: String
    private let keys: [Key]
    private let lock = NSLock()
    private var cursor: Int = 0
    private var usage: [String: KeyPoolUsage]
    private let store: KeyPoolStore?

    public init(accountID: String, entries: [APIKeyPoolEntry], store: KeyPoolStore? = nil) {
        self.accountID = accountID
        self.keys = entries.map { Key(id: $0.id, secret: $0.secret, isOriginal: $0.isOriginal) }
        self.store = store
        let saved = store?.state(for: accountID)
        var map: [String: KeyPoolUsage] = [:]
        for key in keys {
            if let existing = saved?.entries.first(where: { $0.id == key.id }) {
                map[key.id] = existing
            } else {
                map[key.id] = KeyPoolUsage(id: key.id)
            }
        }
        usage = map
    }

    public var keyCount: Int {
        keys.count
    }

    /// 当前这一轮尝试的起点（索引）。
    public func currentIndex() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return cursor
    }

    /// 从当前位置偏移 `offset` 的密钥（按池中顺序循环）。
    public func key(atOffset offset: Int) -> Key {
        lock.lock()
        defer { lock.unlock() }
        return keys[(cursor + offset) % keys.count]
    }

    /// 从指定起点偏移 `offset` 的密钥；用于一次请求内固定起点、不互相影响。
    public func key(from start: Int, offset: Int) -> Key {
        lock.lock()
        defer { lock.unlock() }
        return keys[(start + offset) % keys.count]
    }

    /// 把游标移到指定起点偏移 `offset` 的位置（下一把要用的密钥）。
    public func setCursor(from start: Int, offset: Int) {
        lock.lock()
        cursor = (start + offset) % keys.count
        lock.unlock()
    }

    public func recordSuccess(keyID: String, at date: Date = Date()) {
        lock.lock()
        var entry = usage[keyID] ?? KeyPoolUsage(id: keyID)
        entry.useCount += 1
        entry.lastUsedAt = date
        let snapshot = entry
        usage[keyID] = entry
        lock.unlock()
        persist(keyID: keyID, entry: snapshot)
    }

    public func recordFailure(keyID: String, reason: String, at date: Date = Date()) {
        lock.lock()
        var entry = usage[keyID] ?? KeyPoolUsage(id: keyID)
        entry.lastFailure = KeyPoolFailure(reason: reason, at: date)
        let snapshot = entry
        usage[keyID] = entry
        lock.unlock()
        persist(keyID: keyID, entry: snapshot)
    }

    /// 与已有池的条目完全相同（id、密钥、是否原始）时返回 true。
    public func matches(entries: [APIKeyPoolEntry]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard entries.count == keys.count else { return false }
        for (entry, key) in zip(entries, keys) {
            if entry.id != key.id || entry.secret != key.secret || entry.isOriginal != key.isOriginal {
                return false
            }
        }
        return true
    }

    /// 使用记录快照，按池中顺序返回（没有记录的密钥也补上默认值）。
    public func usageSnapshot() -> [KeyPoolUsage] {
        lock.lock()
        defer { lock.unlock() }
        return keys.map { usage[$0.id] ?? KeyPoolUsage(id: $0.id) }
    }

    private func persist(keyID: String, entry: KeyPoolUsage) {
        guard let store else { return }
        _ = try? store.update(accountID: accountID) { state in
            if let index = state.entries.firstIndex(where: { $0.id == keyID }) {
                // 使用次数取较大值，避免别的进程写入的计数被旧快照盖回去。
                var merged = entry
                merged.useCount = max(merged.useCount, state.entries[index].useCount)
                if let currentLast = state.entries[index].lastUsedAt,
                   let newLast = merged.lastUsedAt, currentLast > newLast
                {
                    merged.lastUsedAt = currentLast
                }
                state.entries[index] = merged
            } else {
                state.entries.append(entry)
            }
        }
    }
}

/// 一次请求内的轮换执行器。每把密钥最多尝试一次；遇到可轮换结果或错误就换下一把，
/// 全部失败时把最后一次的原始结果/错误交回调用方，不做无意义的重试循环。
public enum APIKeyPoolRunner {
    public static func run<Success: Sendable>(
        pool: APIKeyPool,
        attempt: @Sendable (_ key: APIKeyPool.Key) async throws -> Success,
        rotationFailure: @Sendable (Success) -> String?,
        isCancellation: @Sendable (Error) -> Bool = { $0 is CancellationError || Task.isCancelled },
    ) async throws -> Success {
        precondition(pool.keyCount > 0, "APIKeyPool 需要至少一把密钥")
        let start = pool.currentIndex()
        let count = pool.keyCount
        var lastError: Error?
        for offset in 0 ..< count {
            let key = pool.key(from: start, offset: offset)
            do {
                let result = try await attempt(key)
                if let reason = rotationFailure(result) {
                    pool.recordFailure(keyID: key.id, reason: reason)
                    if offset + 1 < count {
                        pool.setCursor(from: start, offset: offset + 1)
                        continue
                    }
                    // 最后一把也失败：保留原始失败结果上报，不再重试。
                    return result
                }
                pool.recordSuccess(keyID: key.id)
                // 成功时把游标停在这把密钥上，后续请求从它开始。
                pool.setCursor(from: start, offset: offset)
                return result
            } catch {
                if isCancellation(error) {
                    throw error
                }
                lastError = error
                pool.recordFailure(keyID: key.id, reason: KeyPoolFailureClass.networkReason(for: error))
                if offset + 1 < count {
                    pool.setCursor(from: start, offset: offset + 1)
                    continue
                }
            }
        }
        if let lastError {
            throw lastError
        }
        // 理论上不可达：循环至少执行一次，要么返回结果，要么抛出 lastError。
        throw CancellationError()
    }
}
