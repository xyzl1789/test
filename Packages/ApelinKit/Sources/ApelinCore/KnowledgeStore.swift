import CryptoKit
import Darwin
import Foundation
import SQLite3

// MARK: - 数据模型

/// 一个知识空间：文档和分块索引按空间隔离，检索时可以只看一个空间。
public struct KnowledgeSpace: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var name: String
    public let createdAt: Date
    public var updatedAt: Date

    public init(id: String = UUID().uuidString.lowercased(), name: String, createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// 文档从哪里来：粘贴的文本，或项目内的一个相对路径。
public enum KnowledgeSource: Equatable, Sendable {
    case paste
    case projectFile(path: String)

    public var kind: String {
        switch self {
        case .paste: return "paste"
        case .projectFile: return "projectFile"
        }
    }

    public var path: String? {
        if case let .projectFile(path) = self {
            return path
        }
        return nil
    }

    /// 给人看的一句来源说明。
    public var label: String {
        switch self {
        case .paste: return "粘贴文本"
        case let .projectFile(path): return "项目文件：\(path)"
        }
    }

    /// 同一空间里去重的依据：项目文件看路径，粘贴的文本看标题。
    public func identityKey(title: String) -> String {
        switch self {
        case .paste: return "paste:" + title
        case let .projectFile(path): return "file:" + path
        }
    }
}

extension KnowledgeSource: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind
        case path
    }

    // persisted-read: 只有两种合法形状；未知的 kind 是一个坏条目，抛出错误让上层把文件改名留档，不静默丢弃
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "paste":
            self = .paste
        case "projectFile":
            let path = try container.decode(String.self, forKey: .path)
            self = .projectFile(path: path)
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "未知的文档来源")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .paste:
            try container.encode("paste", forKey: .kind)
        case let .projectFile(path):
            try container.encode("projectFile", forKey: .kind)
            try container.encode(path, forKey: .path)
        }
    }
}

/// 文档里的一块：编号从 1 开始，行号也从 1 开始，偏移量按字符计。
public struct KnowledgeChunk: Codable, Equatable, Sendable {
    public let index: Int
    public let startLine: Int
    public let endLine: Int
    public let startOffset: Int
    public let endOffset: Int
    public let text: String

    public init(index: Int, startLine: Int, endLine: Int, startOffset: Int, endOffset: Int, text: String) {
        self.index = index
        self.startLine = startLine
        self.endLine = endLine
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.text = text
    }
}

/// 存在 `documents/<id>.json` 里的整篇文档。全文留在这里，索引库损坏时可以据此重建。
public struct KnowledgeDocument: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let spaceID: String
    public let title: String
    public let source: KnowledgeSource
    public let contentHash: String
    public let importedAt: Date
    public let updatedAt: Date
    public let characterCount: Int
    public let chunkCount: Int
    public let text: String

    public init(
        id: String,
        spaceID: String,
        title: String,
        source: KnowledgeSource,
        contentHash: String,
        importedAt: Date,
        updatedAt: Date,
        characterCount: Int,
        chunkCount: Int,
        text: String
    ) {
        self.id = id
        self.spaceID = spaceID
        self.title = title
        self.source = source
        self.contentHash = contentHash
        self.importedAt = importedAt
        self.updatedAt = updatedAt
        self.characterCount = characterCount
        self.chunkCount = chunkCount
        self.text = text
    }

    public func chunks(maximumCharacters: Int = KnowledgeStore.maximumChunkCharacters) -> [KnowledgeChunk] {
        KnowledgeChunker.chunk(text, maximumCharacters: maximumCharacters)
    }
}

/// 列表里显示的一篇文档，不带上正文。
public struct KnowledgeDocumentSummary: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let spaceID: String
    public let title: String
    public let source: KnowledgeSource
    public let characterCount: Int
    public let chunkCount: Int
    public let importedAt: Date
    public let updatedAt: Date

    public init(document: KnowledgeDocument) {
        id = document.id
        spaceID = document.spaceID
        title = document.title
        source = document.source
        characterCount = document.characterCount
        chunkCount = document.chunkCount
        importedAt = document.importedAt
        updatedAt = document.updatedAt
    }
}

public struct KnowledgeImportResult: Equatable, Sendable {
    public enum Change: String, Sendable, Equatable {
        case created
        case updated
        case unchanged
    }

    public var document: KnowledgeDocumentSummary
    public var change: Change

    public init(document: KnowledgeDocumentSummary, change: Change) {
        self.document = document
        self.change = change
    }
}

/// 一条命中：哪篇文档的第几块、第几行，以及含关键词的片段。
public struct KnowledgeSearchHit: Codable, Equatable, Sendable {
    public let documentID: String
    public let title: String
    public let spaceID: String
    public let spaceName: String?
    public let source: KnowledgeSource
    public let chunkIndex: Int
    public let startLine: Int
    public let endLine: Int
    public let startOffset: Int
    public let snippet: String

    public init(
        documentID: String,
        title: String,
        spaceID: String,
        spaceName: String?,
        source: KnowledgeSource,
        chunkIndex: Int,
        startLine: Int,
        endLine: Int,
        startOffset: Int,
        snippet: String
    ) {
        self.documentID = documentID
        self.title = title
        self.spaceID = spaceID
        self.spaceName = spaceName
        self.source = source
        self.chunkIndex = chunkIndex
        self.startLine = startLine
        self.endLine = endLine
        self.startOffset = startOffset
        self.snippet = snippet
    }
}

public struct KnowledgeSearchAnswer: Codable, Equatable, Sendable {
    public var results: [KnowledgeSearchHit]
    /// 命中的分块总数（不受 limit 限制）。
    public var total: Int

    public init(results: [KnowledgeSearchHit], total: Int) {
        self.results = results
        self.total = total
    }
}

public enum KnowledgeError: Error, Equatable, LocalizedError, Sendable {
    case emptySpaceName
    case invalidSpaceName
    case duplicateSpaceName(String)
    case spaceNotFound
    case lastSpace
    case tooManySpaces
    case emptyDocument
    case tooLarge(bytes: Int, limit: Int)
    case binaryContent
    case unsupportedEncoding
    case invalidPath
    case fileUnreadable(String)
    case tooManyDocuments
    case invalidTitle
    case emptyQuery
    case queryTooLong(Int)
    case documentNotFound
    case index(String)
    case io(String)

    public var errorDescription: String? {
        switch self {
        case .emptySpaceName: return "空间名称不能为空。"
        case .invalidSpaceName:
            return "空间名称需为单行，最多 \(KnowledgeStore.maximumSpaceNameLength) 个字符。" // 常量在下方定义
        case let .duplicateSpaceName(name): return "已存在名为「\(name)」的空间。"
        case .spaceNotFound: return "找不到这个知识空间，它可能已被删除。"
        case .lastSpace: return "至少保留一个知识空间。"
        case .tooManySpaces: return "知识空间已达上限（\(KnowledgeStore.maximumSpaces) 个）。"
        case .emptyDocument: return "文档内容为空，没有可导入的文本。"
        case let .tooLarge(bytes, limit):
            return "文档过大（\(KnowledgeStore.formatBytes(bytes))，上限 \(KnowledgeStore.formatBytes(limit))）。请拆分后再导入。"
        case .binaryContent: return "这看起来是二进制文件，只能导入 UTF-8 文本或 Markdown。"
        case .unsupportedEncoding: return "文件不是 UTF-8 文本（可能是二进制文件或使用了其他编码），无法导入。"
        case .invalidPath: return "请填写项目内的相对路径，例如 README.md 或 docs/notes.md。"
        case let .fileUnreadable(reason): return "无法读取文件：\(reason)"
        case .tooManyDocuments: return "这个空间里的文档已达上限（\(KnowledgeStore.maximumDocumentsPerSpace) 篇），请先删除不用的文档。"
        case .invalidTitle: return "标题需为单行，最多 \(KnowledgeStore.maximumTitleLength) 个字符。"
        case .emptyQuery: return "请输入要检索的关键词。"
        case let .queryTooLong(limit): return "检索词过长，最多 \(limit) 个字符。"
        case .documentNotFound: return "找不到这篇文档，它可能已被删除。"
        case let .index(reason): return "知识库索引暂时不可用：\(reason)"
        case let .io(reason): return "知识库读写失败：\(reason)"
        }
    }
}

// MARK: - 分块

/// 按字符数把正文切块：尽量在行边界切，单行过长时在行内按字数切开；
/// 每块记下从 1 开始的行号范围，以及它在该文档正文里的字符区间。
public enum KnowledgeChunker {
    public static func chunk(_ text: String, maximumCharacters: Int = KnowledgeStore.maximumChunkCharacters) -> [KnowledgeChunk] {
        let limit = max(1, maximumCharacters)
        var chunks: [KnowledgeChunk] = []
        var pendingLines: [String] = []
        var pendingStartLine = 0
        var pendingEndLine = 0
        var pendingStartOffset = 0
        var pendingLength = 0
        var offset = 0
        var lineNumber = 0

        func flush() {
            guard !pendingLines.isEmpty else { return }
            let joined = pendingLines.joined(separator: "\n")
            let leading = joined.prefix { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" || $0 == "\u{3000}" }.count
            let trimmed = joined.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                chunks.append(KnowledgeChunk(
                    index: chunks.count + 1,
                    startLine: pendingStartLine,
                    endLine: pendingEndLine,
                    startOffset: pendingStartOffset + leading,
                    endOffset: pendingStartOffset + leading + trimmed.count,
                    text: trimmed
                ))
            }
            pendingLines = []
            pendingStartLine = 0
            pendingEndLine = 0
            pendingStartOffset = 0
            pendingLength = 0
        }

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            lineNumber += 1
            let line = String(rawLine)
            let lineLength = line.count
            let lineStart = offset
            offset += lineLength + 1

            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if !pendingLines.isEmpty, pendingLength + 1 <= limit {
                    pendingLines.append("")
                    pendingLength += 1
                }
                continue
            }

            if lineLength > limit {
                flush()
                var position = line.startIndex
                var pieceOffset = lineStart
                while position < line.endIndex {
                    let end = line.index(position, offsetBy: limit, limitedBy: line.endIndex) ?? line.endIndex
                    let piece = String(line[position..<end])
                    let pieceTrimmed = piece.trimmingCharacters(in: .whitespaces)
                    if !pieceTrimmed.isEmpty {
                        let lead = piece.prefix { $0 == " " || $0 == "\t" || $0 == "\u{3000}" }.count
                        chunks.append(KnowledgeChunk(
                            index: chunks.count + 1,
                            startLine: lineNumber,
                            endLine: lineNumber,
                            startOffset: pieceOffset + lead,
                            endOffset: pieceOffset + lead + pieceTrimmed.count,
                            text: pieceTrimmed
                        ))
                    }
                    let consumed = piece.count
                    pieceOffset += consumed
                    position = end
                }
                continue
            }

            let additional = (pendingLines.isEmpty ? 0 : 1) + lineLength
            if !pendingLines.isEmpty, pendingLength + additional > limit {
                flush()
            }
            if pendingLines.isEmpty {
                pendingStartLine = lineNumber
                pendingStartOffset = lineStart
                pendingLength = 0
            }
            pendingLines.append(line)
            pendingLength += (pendingLines.count == 1 ? 0 : 1) + lineLength
            pendingEndLine = lineNumber
        }
        flush()
        return chunks
    }
}

// MARK: - 分词

/// 中英文都能用的检索分词：连续的 JS 文字（汉字、假名、谚文）切成相邻两字的
/// bigram，连续的字母数字切成一个小写单词。写入索引和解析查询用的是同一套规则，
/// 所以中文不需要空格也能命中，英文不区分大小写，词尾的 * 是前缀匹配。
public enum KnowledgeTokenizer {
    public static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040 ... 0x30FF, 0x3400 ... 0x4DBF, 0x4E00 ... 0x9FFF, 0xAC00 ... 0xD7AF,
             0xF900 ... 0xFAFF, 0x20000 ... 0x2A6DF:
            return true
        default:
            return false
        }
    }

    private static func scalarText(_ scalars: [Unicode.Scalar]) -> String {
        var view = String.UnicodeScalarView()
        for scalar in scalars {
            view.append(scalar)
        }
        return String(view)
    }

    /// 一段文字写进 FTS 索引的词序列（以空格连接）。
    public static func indexText(for text: String) -> String {
        tokens(for: text).joined(separator: " ")
    }

    public static func tokens(for text: String) -> [String] {
        var result: [String] = []
        var cjk: [Unicode.Scalar] = []
        var word = ""

        func flushWord() {
            guard !word.isEmpty else { return }
            result.append(word.lowercased())
            word = ""
        }
        func flushCJK() {
            guard !cjk.isEmpty else { return }
            if cjk.count == 1 {
                result.append(scalarText(cjk))
            } else {
                for index in 0 ..< (cjk.count - 1) {
                    result.append(scalarText([cjk[index], cjk[index + 1]]))
                }
            }
            cjk = []
        }

        for scalar in text.unicodeScalars {
            if isCJK(scalar) {
                flushWord()
                cjk.append(scalar)
            } else if CharacterSet.alphanumerics.contains(scalar) {
                flushCJK()
                word.unicodeScalars.append(scalar)
            } else {
                flushWord()
                flushCJK()
            }
        }
        flushWord()
        flushCJK()
        return result
    }

    /// 把用户输入的查询翻译成 FTS5 MATCH 表达式；没有可用的词时返回 nil。
    /// 多个词以空格或 | 分隔，命中任意一个即返回，由 bm25 按相关度排序。
    public static func matchQuery(for query: String) -> String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var expressions: [String] = []
        for term in trimmed.split(whereSeparator: { $0 == "|" || $0.isWhitespace }) {
            for part in termExpression(String(term)) {
                expressions.append(part)
            }
        }
        guard !expressions.isEmpty else { return nil }
        if expressions.count == 1 {
            return expressions[0]
        }
        return expressions.map { "(\($0))" }.joined(separator: " OR ")
    }

    /// 一个词的表达式：它的各个片段（中文 bigram 短语、英文单词、前缀）用 AND 连起来。
    private static func termExpression(_ term: String) -> [String] {
        var expressions: [String] = []
        var word = ""
        var cjk: [Unicode.Scalar] = []

        func flushWord(prefix: Bool) {
            guard !word.isEmpty else { return }
            let lower = word.lowercased()
            expressions.append(prefix ? "\"\(lower)\"*" : "\"\(lower)\"")
            word = ""
        }
        func flushCJK() {
            guard !cjk.isEmpty else { return }
            if cjk.count == 1 {
                expressions.append("\"\(scalarText(cjk))\"")
            } else {
                var bigrams: [String] = []
                for index in 0 ..< (cjk.count - 1) {
                    bigrams.append(scalarText([cjk[index], cjk[index + 1]]))
                }
                expressions.append("\"" + bigrams.joined(separator: " ") + "\"")
            }
            cjk = []
        }

        for scalar in term.unicodeScalars {
            if scalar == "*" {
                flushCJK()
                flushWord(prefix: true)
            } else if isCJK(scalar) {
                flushWord(prefix: false)
                cjk.append(scalar)
            } else if CharacterSet.alphanumerics.contains(scalar) {
                flushCJK()
                word.unicodeScalars.append(scalar)
            } else {
                flushWord(prefix: false)
                flushCJK()
            }
        }
        flushWord(prefix: false)
        flushCJK()
        return expressions
    }
}

// MARK: - 片段

/// 从命中的分块里截出一段带上下文的片段，尽量让关键词出现在开头附近。
public enum KnowledgeSnippet {
    public static func terms(in query: String) -> [String] {
        query.split(whereSeparator: { $0 == "|" || $0.isWhitespace })
            .map { term -> String in
                String(term).replacingOccurrences(of: "*", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty }
    }

    public static func make(text: String, query: String, maximumCharacters: Int = KnowledgeStore.maximumSnippetCharacters) -> String {
        let compact = text.split(whereSeparator: { $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard compact.count > maximumCharacters else { return compact }
        var matchOffset: Int?
        for term in terms(in: query) {
            guard let range = compact.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
            let offset = compact.distance(from: compact.startIndex, to: range.lowerBound)
            if let current = matchOffset {
                if offset < current { matchOffset = offset }
            } else {
                matchOffset = offset
            }
        }
        let leading = 40
        let start = min(max(0, (matchOffset ?? 0) - leading), max(0, compact.count - maximumCharacters))
        let startIndex = compact.index(compact.startIndex, offsetBy: start)
        let endIndex = compact.index(startIndex, offsetBy: min(maximumCharacters, compact.count - start))
        var piece = String(compact[startIndex..<endIndex])
        if start > 0 { piece = "…" + piece }
        if start + maximumCharacters < compact.count { piece += "…" }
        return piece
    }
}

// MARK: - 存储

/// 本地知识库：空间和文档的元数据放在 `Knowledge/` 下的 JSON 文件里（文档文件是事实
/// 来源，坏文件改名留档），全文索引放在同目录的 `knowledge.sqlite`（FTS5）。
/// 所有改写都在同一把文件锁里完成；检索只读索引，可以放心给只读工具使用。
public struct KnowledgeStore: Sendable {
    public static let folderName = "Knowledge"
    public static let defaultSpaceID = "default"
    public static let defaultSpaceName = "默认空间"
    public static let maximumSpaceNameLength = 40
    public static let maximumSpaces = 16
    public static let maximumDocumentsPerSpace = 100
    public static let maximumDocumentBytes = 256 * 1024
    public static let maximumChunkCharacters = 600
    public static let maximumTitleLength = 120
    public static let maximumQueryCharacters = 200
    public static let defaultSearchLimit = 8
    public static let maximumSearchLimit = 20
    public static let maximumSnippetCharacters = 160
    static let indexSchemaVersion = 1

    public let root: URL

    /// `root` 是应用的数据目录（`DataFolder.root`）。
    public init(root: URL) {
        self.root = root
    }

    public var directory: URL {
        root.appendingPathComponent(Self.folderName, isDirectory: true)
    }

    private var spacesURL: URL {
        directory.appendingPathComponent("spaces.json")
    }

    private var documentsDirectory: URL {
        directory.appendingPathComponent("documents", isDirectory: true)
    }

    private var lockURL: URL {
        directory.appendingPathComponent("knowledge.lock")
    }

    public var indexURL: URL {
        directory.appendingPathComponent("knowledge.sqlite")
    }

    public static func formatBytes(_ bytes: Int) -> String {
        if bytes >= 1024 * 1024 {
            let megabytes = Double(bytes) / Double(1024 * 1024)
            return String(format: "%.1f MB", megabytes)
        }
        if bytes >= 1024 {
            return "\(bytes / 1024) KB"
        }
        return "\(bytes) 字节"
    }

    // MARK: 空间

    /// 当前所有可读的空间，按创建顺序。读不出来的条目留在文件里，不会丢。
    public func spaces() throws -> [KnowledgeSpace] {
        try locked { try readSpacesFile().items }
    }

    /// 一个空间都没有时建出默认空间并返回全部空间。
    @discardableResult
    public func ensureDefaultSpace() throws -> [KnowledgeSpace] {
        try locked {
            var list = try readSpacesFile()
            if list.items.isEmpty {
                let now = Date()
                list.items = [KnowledgeSpace(id: Self.defaultSpaceID, name: Self.defaultSpaceName, createdAt: now, updatedAt: now)]
                try writeSpacesFile(list)
            }
            return list.items
        }
    }

    @discardableResult
    public func createSpace(name: String) throws -> KnowledgeSpace {
        try locked {
            let normalized = try Self.normalizedSpaceName(name)
            var list = try readSpacesFile()
            guard !list.items.contains(where: { $0.name.localizedCaseInsensitiveCompare(normalized) == .orderedSame }) else {
                throw KnowledgeError.duplicateSpaceName(normalized)
            }
            guard list.items.count + list.unreadable.count < Self.maximumSpaces else {
                throw KnowledgeError.tooManySpaces
            }
            let now = Date()
            let space = KnowledgeSpace(name: normalized, createdAt: now, updatedAt: now)
            list.items.append(space)
            try writeSpacesFile(list)
            try ensureDirectory(documentsDirectory)
            return space
        }
    }

    @discardableResult
    public func renameSpace(id: String, name: String) throws -> KnowledgeSpace {
        try locked {
            let normalized = try Self.normalizedSpaceName(name)
            var list = try readSpacesFile()
            guard let index = list.items.firstIndex(where: { $0.id == id }) else {
                throw KnowledgeError.spaceNotFound
            }
            guard !list.items.contains(where: { $0.id != id && $0.name.localizedCaseInsensitiveCompare(normalized) == .orderedSame }) else {
                throw KnowledgeError.duplicateSpaceName(normalized)
            }
            list.items[index].name = normalized
            list.items[index].updatedAt = Date()
            try writeSpacesFile(list)
            return list.items[index]
        }
    }

    /// 删除一个空间：它的文档文件和索引里的分块一起删掉。最后一个空间不能删。
    public func deleteSpace(id: String) throws {
        try locked {
            var list = try readSpacesFile()
            guard let index = list.items.firstIndex(where: { $0.id == id }) else {
                throw KnowledgeError.spaceNotFound
            }
            guard list.items.count > 1 else {
                throw KnowledgeError.lastSpace
            }
            let documents = try readDocuments()
            for document in documents where document.spaceID == id {
                removeDocumentFile(document.id)
            }
            let remaining = documents.filter { $0.spaceID != id }
            try updateIndex(fallbackDocuments: remaining) { db in
                try db.run("DELETE FROM chunks_fts WHERE rowid IN (SELECT id FROM chunks WHERE space_id=?)", [.text(id)])
                try db.run("DELETE FROM chunks WHERE space_id=?", [.text(id)])
                try db.run("DELETE FROM documents WHERE space_id=?", [.text(id)])
            }
            list.items.remove(at: index)
            try writeSpacesFile(list)
        }
    }

    /// 文档文件的数量，不解码内容、不改动文件（设置页摘要用）。
    public func documentFileCount() -> Int {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: documentsDirectory.path) else { return 0 }
        return names.filter { $0.hasSuffix(".json") }.count
    }

    // MARK: 文档

    /// 某个空间（或全部空间）里可读的文档，最近更新的在前。读不出来的文档文件会改名留档。
    public func documents(spaceID: String? = nil) throws -> [KnowledgeDocumentSummary] {
        try locked {
            try readDocuments()
                .filter { spaceID == nil || $0.spaceID == spaceID }
                .map(KnowledgeDocumentSummary.init(document:))
        }
    }

    /// 导入一段粘贴的文本。同一空间里同名的文档再次导入：内容相同则不变，不同则更新。
    @discardableResult
    public func importText(_ text: String, title: String, spaceID: String) throws -> KnowledgeImportResult {
        _ = try ensureDefaultSpace()
        return try locked {
            let list = try readSpacesFile()
            guard list.items.contains(where: { $0.id == spaceID }) else {
                throw KnowledgeError.spaceNotFound
            }
            let normalized = try Self.validatedText(text)
            let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let documentTitle = try Self.normalizedTitle(trimmedTitle.isEmpty ? Self.fallbackTitle(for: normalized) : trimmedTitle)
            return try storeDocument(spaceID: spaceID, title: documentTitle, source: .paste, text: normalized)
        }
    }

    /// 导入项目里的一个文本/Markdown 文件。`relativePath` 必须是项目内的相对路径。
    /// 同一空间里同一路径再次导入：内容相同则不变，不同则更新。
    @discardableResult
    public func importProjectFile(projectRoot: URL, relativePath: String, spaceID: String, title: String? = nil) throws -> KnowledgeImportResult {
        let relative = try Self.normalizedRelativePath(relativePath)
        guard let rootPath = CanonicalPath.resolve(projectRoot.path) else {
            throw KnowledgeError.invalidPath
        }
        let joined = rootPath + "/" + relative
        guard let resolved = CanonicalPath.resolve(joined) else {
            // 路径本身解析不出来：悬空链接或别的坏链接按非法路径拒绝；
            // 父目录在项目内却找不到这个文件时明确说找不到。
            var linkInfo = stat()
            if lstat(joined, &linkInfo) == 0 {
                throw KnowledgeError.invalidPath
            }
            let parent = (joined as NSString).deletingLastPathComponent
            guard let parentResolved = CanonicalPath.resolve(parent), CanonicalPath.isCanonical(parentResolved, inside: rootPath) else {
                throw KnowledgeError.invalidPath
            }
            throw KnowledgeError.fileUnreadable("找不到文件 \(relative)")
        }
        guard CanonicalPath.isCanonical(resolved, inside: rootPath), resolved != rootPath else {
            throw KnowledgeError.invalidPath
        }
        var info = stat()
        guard stat(resolved, &info) == 0 else {
            throw KnowledgeError.fileUnreadable("找不到文件 \(relative)")
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw KnowledgeError.fileUnreadable("\(relative) 不是普通文件")
        }
        let data = try Self.readBoundedData(at: URL(fileURLWithPath: resolved), limit: Self.maximumDocumentBytes)
        let text = try Self.decodeText(data)
        let requested = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let documentTitle = try Self.normalizedTitle(requested.isEmpty ? (relative as NSString).lastPathComponent : requested)
        _ = try ensureDefaultSpace()
        return try locked {
            let list = try readSpacesFile()
            guard list.items.contains(where: { $0.id == spaceID }) else {
                throw KnowledgeError.spaceNotFound
            }
            return try storeDocument(spaceID: spaceID, title: documentTitle, source: .projectFile(path: relative), text: text)
        }
    }

    /// 删除一篇文档：文档文件和索引里的分块一起删掉。
    public func deleteDocument(id: String) throws {
        try locked {
            let documents = try readDocuments()
            guard let document = documents.first(where: { $0.id == id }) else {
                throw KnowledgeError.documentNotFound
            }
            removeDocumentFile(document.id)
            let remaining = documents.filter { $0.id != id }
            try updateIndex(fallbackDocuments: remaining) { db in
                try deleteIndexedDocument(id: document.id, from: db)
            }
        }
    }

    // MARK: 检索

    /// 在索引里做全文检索。`spaceID` 为空时搜索所有空间。
    public func search(_ query: String, spaceID: String? = nil, limit: Int = KnowledgeStore.defaultSearchLimit) throws -> KnowledgeSearchAnswer {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw KnowledgeError.emptyQuery
        }
        guard trimmed.count <= Self.maximumQueryCharacters else {
            throw KnowledgeError.queryTooLong(Self.maximumQueryCharacters)
        }
        guard let match = KnowledgeTokenizer.matchQuery(for: trimmed) else {
            throw KnowledgeError.emptyQuery
        }
        let boundedLimit = min(max(1, limit), Self.maximumSearchLimit)
        guard FileManager.default.fileExists(atPath: indexURL.path) else {
            return KnowledgeSearchAnswer(results: [], total: 0)
        }
        let db = try KnowledgeDatabase(url: indexURL, creating: false)
        defer { db.close() }
        guard db.version == Self.indexSchemaVersion else {
            return KnowledgeSearchAnswer(results: [], total: 0)
        }
        let names = spaceNames()
        var filter = ""
        var values: [KnowledgeSQLValue] = [.text(match)]
        if let spaceID {
            filter = " AND c.space_id=?"
            values.append(.text(spaceID))
        }
        values.append(.integer(boundedLimit))
        let sql = """
        SELECT c.document_id, d.title, c.space_id, c.chunk_index, c.start_line, c.end_line, c.start_offset,
               c.text, d.source_kind, d.source_path
        FROM chunks_fts
        JOIN chunks c ON c.id = chunks_fts.rowid
        JOIN documents d ON d.document_id = c.document_id
        WHERE chunks_fts MATCH ?\(filter)
        ORDER BY bm25(chunks_fts), d.updated_at DESC, c.chunk_index ASC
        LIMIT ?
        """
        var results: [KnowledgeSearchHit] = []
        do {
            try db.rows(sql, values) { statement in
                let documentID = db.text(statement, 0) ?? ""
                let title = db.text(statement, 1) ?? "未命名文档"
                let spaceID = db.text(statement, 2) ?? ""
                let chunkIndex = Int(sqlite3_column_int64(statement, 3))
                let startLine = Int(sqlite3_column_int64(statement, 4))
                let endLine = Int(sqlite3_column_int64(statement, 5))
                let startOffset = Int(sqlite3_column_int64(statement, 6))
                let text = db.text(statement, 7) ?? ""
                let sourceKind = db.text(statement, 8) ?? "paste"
                let sourcePath = db.text(statement, 9)
                let source: KnowledgeSource = sourceKind == "projectFile" ? .projectFile(path: sourcePath ?? "") : .paste
                results.append(KnowledgeSearchHit(
                    documentID: documentID,
                    title: title,
                    spaceID: spaceID,
                    spaceName: names[spaceID],
                    source: source,
                    chunkIndex: chunkIndex,
                    startLine: startLine,
                    endLine: endLine,
                    startOffset: startOffset,
                    snippet: KnowledgeSnippet.make(text: text, query: trimmed, maximumCharacters: Self.maximumSnippetCharacters)
                ))
            }
            var total = results.count
            var countValues: [KnowledgeSQLValue] = [.text(match)]
            if let spaceID {
                countValues.append(.text(spaceID))
            }
            let countSQL = """
            SELECT COUNT(*)
            FROM chunks_fts
            JOIN chunks c ON c.id = chunks_fts.rowid
            WHERE chunks_fts MATCH ?\(filter)
            """
            try db.rows(countSQL, countValues) { statement in
                total = Int(sqlite3_column_int64(statement, 0))
            }
            return KnowledgeSearchAnswer(results: results, total: total)
        } catch {
            throw KnowledgeError.index("检索失败")
        }
    }

    // MARK: 索引维护

    /// 把索引和文档文件对齐：缺的、改过的重新写入索引，删掉的文档从索引里清掉。
    /// 索引打不开或已损坏时，把它改名留档后按文档文件重建。
    public func reindexIfNeeded() throws {
        _ = try ensureDefaultSpace()
        try locked {
            try reconcileIndex()
        }
    }

    private func reconcileIndex() throws {
        let documents = try readDocuments()
        do {
            try withIndex { db in
                var indexed: [String: (spaceID: String, title: String, hash: String, chunkCount: Int)] = [:]
                try db.rows("SELECT document_id, space_id, title, content_hash, chunk_count FROM documents") { statement in
                    let id = db.text(statement, 0) ?? ""
                    indexed[id] = (
                        db.text(statement, 1) ?? "",
                        db.text(statement, 2) ?? "",
                        db.text(statement, 3) ?? "",
                        Int(sqlite3_column_int64(statement, 4))
                    )
                }
                let present = Set(documents.map(\.id))
                for id in indexed.keys where !present.contains(id) {
                    try db.run("DELETE FROM chunks_fts WHERE rowid IN (SELECT id FROM chunks WHERE document_id=?)", [.text(id)])
                    try db.run("DELETE FROM chunks WHERE document_id=?", [.text(id)])
                    try db.run("DELETE FROM documents WHERE document_id=?", [.text(id)])
                }
                for document in documents {
                    if let entry = indexed[document.id], entry.spaceID == document.spaceID, entry.title == document.title,
                       entry.hash == document.contentHash, entry.chunkCount == document.chunkCount
                    {
                        continue
                    }
                    try deleteIndexedDocument(id: document.id, from: db)
                    try Self.insert(document, into: db)
                }
            }
        } catch {
            try resetIndex()
            try rebuildIndex(from: documents)
        }
    }

    private func rebuildIndex(from documents: [KnowledgeDocument]) throws {
        try withIndex { db in
            try db.run("DELETE FROM chunks_fts")
            try db.run("DELETE FROM chunks")
            try db.run("DELETE FROM documents")
            for document in documents {
                try Self.insert(document, into: db)
            }
        }
    }

    /// 文档文件先落盘（事实来源），再更新索引；索引坏了就留档重建，不丢文档。
    private func updateIndex(fallbackDocuments: [KnowledgeDocument], _ change: (KnowledgeDatabase) throws -> Void) throws {
        do {
            try withIndex { db in
                try change(db)
            }
        } catch {
            try resetIndex()
            try rebuildIndex(from: fallbackDocuments)
        }
    }

    private func withIndex<T>(_ operation: (KnowledgeDatabase) throws -> T) throws -> T {
        try ensureDirectory(directory)
        let db = try KnowledgeDatabase(url: indexURL, creating: true)
        defer { db.close() }
        do {
            try db.run("BEGIN IMMEDIATE")
            try Self.createSchema(db)
            let result = try operation(db)
            try db.run("COMMIT")
            return result
        } catch {
            try? db.run("ROLLBACK")
            throw error
        }
    }

    private static func createSchema(_ db: KnowledgeDatabase) throws {
        try db.run("CREATE TABLE IF NOT EXISTS documents(document_id TEXT PRIMARY KEY, space_id TEXT NOT NULL, title TEXT NOT NULL, source_kind TEXT NOT NULL, source_path TEXT, content_hash TEXT NOT NULL, chunk_count INTEGER NOT NULL, updated_at REAL NOT NULL)")
        try db.run("CREATE TABLE IF NOT EXISTS chunks(id INTEGER PRIMARY KEY AUTOINCREMENT, document_id TEXT NOT NULL, space_id TEXT NOT NULL, chunk_index INTEGER NOT NULL, start_line INTEGER NOT NULL, end_line INTEGER NOT NULL, start_offset INTEGER NOT NULL, text TEXT NOT NULL)")
        try db.run("CREATE INDEX IF NOT EXISTS chunks_document ON chunks(document_id)")
        try db.run("CREATE INDEX IF NOT EXISTS chunks_space ON chunks(space_id)")
        try db.run("CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(tokens, tokenize='unicode61')")
        try db.run("PRAGMA user_version=\(indexSchemaVersion)")
    }

    private static func insert(_ document: KnowledgeDocument, into db: KnowledgeDatabase) throws {
        try db.run(
            "INSERT OR REPLACE INTO documents(document_id,space_id,title,source_kind,source_path,content_hash,chunk_count,updated_at) VALUES(?,?,?,?,?,?,?,?)",
            [
                .text(document.id), .text(document.spaceID), .text(document.title), .text(document.source.kind),
                KnowledgeSQLValue(document.source.path), .text(document.contentHash), .integer(document.chunkCount),
                .real(document.updatedAt.timeIntervalSince1970),
            ]
        )
        for chunk in document.chunks() {
            try db.run(
                "INSERT INTO chunks(document_id,space_id,chunk_index,start_line,end_line,start_offset,text) VALUES(?,?,?,?,?,?,?)",
                [
                    .text(document.id), .text(document.spaceID), .integer(chunk.index), .integer(chunk.startLine),
                    .integer(chunk.endLine), .integer(chunk.startOffset), .text(chunk.text),
                ]
            )
            let rowid = db.lastInsertRowID
            let tokens = KnowledgeTokenizer.indexText(for: chunk.text + "\n" + document.title)
            try db.run("INSERT INTO chunks_fts(rowid,tokens) VALUES(?,?)", [.integer(Int(rowid)), .text(tokens)])
        }
    }

    private func deleteIndexedDocument(id: String, from db: KnowledgeDatabase) throws {
        try db.run("DELETE FROM chunks_fts WHERE rowid IN (SELECT id FROM chunks WHERE document_id=?)", [.text(id)])
        try db.run("DELETE FROM chunks WHERE document_id=?", [.text(id)])
        try db.run("DELETE FROM documents WHERE document_id=?", [.text(id)])
    }

    /// 索引打不开或已被写坏时：把数据库文件（连同 -wal、-shm）改名留档，不删除。
    private func resetIndex() throws {
        let manager = FileManager.default
        var destination: URL?
        if manager.fileExists(atPath: indexURL.path) {
            guard let moved = UnreadableFile.setAside(indexURL) else {
                throw KnowledgeError.io("索引损坏且无法留档，已停止保存以免覆盖原文件。")
            }
            destination = moved
        }
        for suffix in ["-wal", "-shm"] {
            let side = URL(fileURLWithPath: indexURL.path + suffix)
            guard manager.fileExists(atPath: side.path) else { continue }
            if let destination {
                let target = URL(fileURLWithPath: destination.path + suffix)
                try? manager.moveItem(at: side, to: target)
            }
            if manager.fileExists(atPath: side.path) {
                try? manager.removeItem(at: side)
            }
        }
    }

    // MARK: 写入文档

    private func storeDocument(spaceID: String, title: String, source: KnowledgeSource, text: String) throws -> KnowledgeImportResult {
        let documents = try readDocuments()
        let identity = source.identityKey(title: title)
        let existing = documents.first { $0.spaceID == spaceID && $0.source.identityKey(title: $0.title) == identity }
        let now = Date()
        let hash = Self.digest(text)
        let documentID = existing?.id ?? UUID().uuidString.lowercased()
        let importedAt = existing?.importedAt ?? now
        let chunks = KnowledgeChunker.chunk(text, maximumCharacters: Self.maximumChunkCharacters)
        guard !chunks.isEmpty else {
            throw KnowledgeError.emptyDocument
        }
        let document = KnowledgeDocument(
            id: documentID,
            spaceID: spaceID,
            title: title,
            source: source,
            contentHash: hash,
            importedAt: importedAt,
            updatedAt: now,
            characterCount: text.count,
            chunkCount: chunks.count,
            text: text
        )
        if let existing, existing.contentHash == document.contentHash, existing.title == document.title, existing.spaceID == document.spaceID {
            return KnowledgeImportResult(document: KnowledgeDocumentSummary(document: existing), change: .unchanged)
        }
        let others = documents.filter { $0.spaceID == spaceID && $0.id != documentID }
        guard others.count < Self.maximumDocumentsPerSpace else {
            throw KnowledgeError.tooManyDocuments
        }
        try ensureDirectory(documentsDirectory)
        let data = try JSONCoding.encode(document)
        try writeAtomically(data, to: documentURL(document.id))
        var next = documents.filter { $0.id != documentID }
        next.append(document)
        try updateIndex(fallbackDocuments: next) { db in
            try self.deleteIndexedDocument(id: document.id, from: db)
            try Self.insert(document, into: db)
        }
        return KnowledgeImportResult(document: KnowledgeDocumentSummary(document: document), change: existing == nil ? .created : .updated)
    }

    private func documentURL(_ id: String) -> URL {
        documentsDirectory.appendingPathComponent(id + ".json")
    }

    private func removeDocumentFile(_ id: String) {
        try? FileManager.default.removeItem(at: documentURL(id))
    }

    private func writeAtomically(_ data: Data, to url: URL) throws {
        do {
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            throw KnowledgeError.io("无法写入 \(url.lastPathComponent)：\(error.localizedDescription)")
        }
    }

    // MARK: 读写文档文件

    /// 读出所有可读的文档，最近更新的在前。单个文件读不出来或内容不合规则时改名留档，
    /// 既不删除也不覆盖，其他文档照常返回。
    private func readDocuments() throws -> [KnowledgeDocument] {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: documentsDirectory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return []
        }
        let names: [String]
        do {
            names = try manager.contentsOfDirectory(atPath: documentsDirectory.path)
        } catch {
            throw KnowledgeError.io("无法列出文档目录：\(error.localizedDescription)")
        }
        var documents: [KnowledgeDocument] = []
        for name in names.sorted() where name.hasSuffix(".json") {
            let url = documentsDirectory.appendingPathComponent(name)
            guard let document = readDocument(at: url) else { continue }
            documents.append(document)
        }
        return documents.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    private func readDocument(at url: URL) -> KnowledgeDocument? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return nil
        }
        if let document = try? JSONCoding.decode(KnowledgeDocument.self, from: data), Self.isValid(document, stem: url.deletingPathExtension().lastPathComponent) {
            return document
        }
        UnreadableFile.setAside(url)
        return nil
    }

    private static func isValid(_ document: KnowledgeDocument, stem: String) -> Bool {
        document.id == stem
            && !document.title.isEmpty
            && !document.text.isEmpty
            && !document.spaceID.isEmpty
            && document.characterCount == document.text.count
            && document.chunkCount >= 1
            && !document.source.identityKey(title: document.title).isEmpty
    }

    // MARK: 读写空间文件

    /// 读空间列表。整个文件都读不出来时改名留档（只有留档成功才从头开始，否则报错，
    /// 绝不让下一次保存覆盖它）；文件里个别坏条目由 PreservedList 原样保留。
    private func readSpacesFile() throws -> PreservedList<KnowledgeSpace> {
        guard FileManager.default.fileExists(atPath: spacesURL.path) else {
            return PreservedList<KnowledgeSpace>()
        }
        let data: Data
        do {
            data = try Data(contentsOf: spacesURL)
        } catch {
            throw KnowledgeError.io("无法读取空间列表：\(error.localizedDescription)")
        }
        do {
            return try JSONCoding.decode(PreservedList<KnowledgeSpace>.self, from: data)
        } catch {
            guard UnreadableFile.setAside(spacesURL) != nil else {
                throw KnowledgeError.io("空间列表损坏且无法留档，已停止保存以免覆盖原文件。")
            }
            return PreservedList<KnowledgeSpace>()
        }
    }

    private func writeSpacesFile(_ list: PreservedList<KnowledgeSpace>) throws {
        try ensureDirectory(directory)
        let data = try JSONCoding.encode(list)
        try writeAtomically(data, to: spacesURL)
    }

    /// 只读的空间名查询（给检索用，不改动任何文件）。
    private func spaceNames() -> [String: String] {
        // persisted-read: 只读的名称查询，不写回；读不出来时名字退回显示空间 id，不经过保存路径
        guard let data = try? Data(contentsOf: spacesURL),
              let list = try? JSONCoding.decode(PreservedList<KnowledgeSpace>.self, from: data)
        else {
            return [:]
        }
        var names: [String: String] = [:]
        for space in list.items {
            names[space.id] = space.name
        }
        return names
    }

    // MARK: 校验

    private static func normalizedSpaceName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw KnowledgeError.emptySpaceName
        }
        guard trimmed.count <= maximumSpaceNameLength,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) || $0.value == 0 })
        else {
            throw KnowledgeError.invalidSpaceName
        }
        return trimmed
    }

    private static func normalizedTitle(_ title: String) throws -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maximumTitleLength,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) || $0.value == 0 })
        else {
            throw KnowledgeError.invalidTitle
        }
        return trimmed
    }

    private static func fallbackTitle(for text: String) -> String {
        let firstLine = text.split(whereSeparator: \.isNewline).first.map { String($0) } ?? "粘贴的文本"
        let line = firstLine.trimmingCharacters(in: .whitespaces)
        if line.isEmpty {
            return "粘贴的文本"
        }
        return String(line.prefix(24))
    }

    private static func normalizedRelativePath(_ path: String) throws -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !CanonicalPath.containsNUL(trimmed), !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"), !trimmed.contains("\\")
        else {
            throw KnowledgeError.invalidPath
        }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty, !parts.contains(where: { $0 == "." || $0 == ".." }),
              parts.allSatisfy({ $0.utf8.count <= 255 })
        else {
            throw KnowledgeError.invalidPath
        }
        let normalized = parts.joined(separator: "/")
        guard normalized.utf8.count <= 1024 else {
            throw KnowledgeError.invalidPath
        }
        return normalized
    }

    private static func normalizeContent(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    private static func containsBinary(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            if scalar.value == 0 || scalar.value == 0x7F {
                return true
            }
            if scalar.value < 0x20, scalar != "\n", scalar != "\t", scalar != "\r" {
                return true
            }
        }
        return false
    }

    /// 粘贴文本的校验：去掉首尾空白，拒绝空文档、过大和含控制字符的内容。
    private static func validatedText(_ text: String) throws -> String {
        let normalized = normalizeContent(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            throw KnowledgeError.emptyDocument
        }
        guard normalized.utf8.count <= maximumDocumentBytes else {
            throw KnowledgeError.tooLarge(bytes: normalized.utf8.count, limit: maximumDocumentBytes)
        }
        guard !containsBinary(normalized) else {
            throw KnowledgeError.binaryContent
        }
        return normalized
    }

    private static func decodeText(_ data: Data) throws -> String {
        guard !data.isEmpty else {
            throw KnowledgeError.emptyDocument
        }
        guard data.count <= maximumDocumentBytes else {
            throw KnowledgeError.tooLarge(bytes: data.count, limit: maximumDocumentBytes)
        }
        if data.prefix(64 * 1024).contains(0) {
            throw KnowledgeError.binaryContent
        }
        guard let decoded = String(data: data, encoding: .utf8) else {
            throw KnowledgeError.unsupportedEncoding
        }
        return try validatedText(decoded)
    }

    private static func readBoundedData(at url: URL, limit: Int) throws -> Data {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw KnowledgeError.fileUnreadable(error.localizedDescription)
        }
        defer {
            try? handle.close()
        }
        do {
            guard let data = try handle.read(upToCount: limit + 1), !data.isEmpty else {
                throw KnowledgeError.emptyDocument
            }
            guard data.count <= limit else {
                throw KnowledgeError.tooLarge(bytes: data.count, limit: limit)
            }
            return data
        } catch let error as KnowledgeError {
            throw error
        } catch {
            throw KnowledgeError.fileUnreadable(error.localizedDescription)
        }
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: 文件与锁

    private func ensureDirectory(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw KnowledgeError.io("无法创建 \(url.lastPathComponent)：\(error.localizedDescription)")
        }
    }

    private func locked<T>(_ operation: () throws -> T) throws -> T {
        try ensureDirectory(directory)
        let fd = lockURL.path.withCString { Darwin.open($0, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600) }
        guard fd >= 0 else {
            throw KnowledgeError.io("无法打开知识库锁（\(errno)）。")
        }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX) == 0 else {
            throw KnowledgeError.io("无法锁定知识库（\(errno)）。")
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try operation()
    }
}

// MARK: - SQLite

enum KnowledgeSQLValue {
    case text(String)
    case integer(Int)
    case real(Double)
    case null

    init(_ value: String?) {
        if let value {
            self = .text(value)
        } else {
            self = .null
        }
    }
}

/// 知识库索引的 SQLite 句柄。写连接开 WAL 与完整同步；检索用的连接不开 WAL 设置。
final class KnowledgeDatabase {
    private var handle: OpaquePointer? = nil
    private(set) var version: Int = 0

    init(url: URL, creating: Bool) throws {
        let flags = creating ? (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) : SQLITE_OPEN_READWRITE
        let status = sqlite3_open_v2(url.path, &handle, flags | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK else {
            sqlite3_close(handle)
            handle = nil
            throw KnowledgeError.index("无法打开索引（\(status)）")
        }
        do {
            guard sqlite3_busy_timeout(handle, 5000) == SQLITE_OK else {
                throw KnowledgeError.index("索引被占用")
            }
            if creating {
                try run("PRAGMA journal_mode=WAL")
                try run("PRAGMA synchronous=FULL")
            }
            var found = 0
            try rows("PRAGMA user_version") { statement in
                found = Int(sqlite3_column_int64(statement, 0))
            }
            guard found == 0 || found == KnowledgeStore.indexSchemaVersion else {
                throw KnowledgeError.index("索引来自较新的版本（\(found)）")
            }
            version = found
        } catch {
            sqlite3_close(handle)
            handle = nil
            throw error
        }
    }

    deinit {
        sqlite3_close(handle)
    }

    func close() {
        guard let handle else { return }
        sqlite3_close(handle)
        self.handle = nil
    }

    var lastInsertRowID: Int64 {
        sqlite3_last_insert_rowid(handle)
    }

    func text(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard let bytes = sqlite3_column_text(statement, index) else { return nil }
        let count = Int(sqlite3_column_bytes(statement, index))
        return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
    }

    func run(_ sql: String, _ values: [KnowledgeSQLValue] = []) throws {
        try rows(sql, values) { _ in }
    }

    func rows(_ sql: String, _ values: [KnowledgeSQLValue] = [], _ visit: (OpaquePointer) throws -> Void) throws {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard prepared == SQLITE_OK, let statement else {
            throw KnowledgeError.index("无法执行索引语句（\(prepared)）")
        }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() {
            let slot = Int32(index + 1)
            let result: Int32
            switch value {
            case let .text(text):
                result = text.withCString { sqlite3_bind_text(statement, slot, $0, Int32(text.utf8.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            case let .integer(value):
                result = sqlite3_bind_int64(statement, slot, Int64(value))
            case let .real(value):
                result = sqlite3_bind_double(statement, slot, value)
            case .null:
                result = sqlite3_bind_null(statement, slot)
            }
            guard result == SQLITE_OK else {
                throw KnowledgeError.index("无法绑定索引参数（\(result)）")
            }
        }
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE {
                return
            }
            guard result == SQLITE_ROW else {
                throw KnowledgeError.index("索引读写失败（\(result)）")
            }
            try visit(statement)
        }
    }
}
