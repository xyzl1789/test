import ApelinCore
import Foundation
import XCTest

final class KnowledgeStoreTests: XCTestCase {
    private func makeRoot() throws -> URL {
        let root = try temporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func entryNames(in directory: URL, prefix: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix(prefix) }.sorted()
    }

    // MARK: 分块

    func testChunkerKeepsLineNumbersCharOffsetsAndSplitsLongLines() {
        let text = "alpha\nbeta\ngamma"
        let chunks = KnowledgeChunker.chunk(text, maximumCharacters: 10)
        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks[0].index, 1)
        XCTAssertEqual(chunks[0].text, "alpha\nbeta")
        XCTAssertEqual(chunks[0].startLine, 1)
        XCTAssertEqual(chunks[0].endLine, 2)
        XCTAssertEqual(chunks[0].startOffset, 0)
        XCTAssertEqual(chunks[0].endOffset, 10)
        XCTAssertEqual(chunks[1].index, 2)
        XCTAssertEqual(chunks[1].text, "gamma")
        XCTAssertEqual(chunks[1].startLine, 3)
        XCTAssertEqual(chunks[1].endLine, 3)
        XCTAssertEqual(chunks[1].startOffset, 11)
        XCTAssertEqual(chunks[1].endOffset, 16)
        let characters = Array(text)
        XCTAssertEqual(String(characters[chunks[0].startOffset ..< chunks[0].endOffset]), chunks[0].text)
        XCTAssertEqual(String(characters[chunks[1].startOffset ..< chunks[1].endOffset]), chunks[1].text)

        // 单行超过上限时在行内切开，行号不变，偏移仍对得上原文。
        let longLine = "abcdefghij"
        let pieces = KnowledgeChunker.chunk(longLine, maximumCharacters: 4)
        XCTAssertEqual(pieces.map(\.text), ["abcd", "efgh", "ij"])
        XCTAssertEqual(pieces.map(\.index), [1, 2, 3])
        XCTAssertEqual(pieces.map(\.startLine), [1, 1, 1])
        XCTAssertEqual(pieces.map(\.endLine), [1, 1, 1])
        XCTAssertEqual(pieces.map(\.startOffset), [0, 4, 8])
        XCTAssertEqual(pieces.map(\.endOffset), [4, 8, 10])

        // 段落之间保留空行；纯空白的输入没有块。
        let paragraphs = KnowledgeChunker.chunk("a\n\nb", maximumCharacters: 10)
        XCTAssertEqual(paragraphs.map(\.text), ["a\n\nb"])
        XCTAssertEqual(paragraphs[0].endOffset, 4)
        XCTAssertTrue(KnowledgeChunker.chunk(" \n\n\t", maximumCharacters: 10).isEmpty)
        XCTAssertTrue(KnowledgeChunker.chunk("", maximumCharacters: 10).isEmpty)

        // 中文按字符计数切分，位置仍指向原文。
        let chinese = String(repeating: "知识", count: 5) // 10 个字
        let split = KnowledgeChunker.chunk(chinese, maximumCharacters: 4)
        XCTAssertEqual(split.map(\.text), ["知识知识", "知识知识", "知识"])
        XCTAssertEqual(split.map(\.startOffset), [0, 4, 8])
    }

    // MARK: 分词与检索

    func testTokenizerMakesCJGBigramsAndLowercaseWords() {
        XCTAssertEqual(KnowledgeTokenizer.tokens(for: "知识库 检索"), ["知识", "识库", "检索"])
        XCTAssertEqual(KnowledgeTokenizer.tokens(for: "Memory Store, v2"), ["memory", "store", "v2"])
        XCTAssertEqual(KnowledgeTokenizer.tokens(for: "库"), ["库"])
        XCTAssertEqual(KnowledgeTokenizer.matchQuery(for: "知识库"), "\"知识 识库\"")
        XCTAssertEqual(KnowledgeTokenizer.matchQuery(for: "MEMORY"), "\"memory\"")
        XCTAssertEqual(KnowledgeTokenizer.matchQuery(for: "pref*"), "\"pref\"*")
        XCTAssertEqual(KnowledgeTokenizer.matchQuery(for: "部署|安装"), "(\"部署\") OR (\"安装\")")
        XCTAssertNil(KnowledgeTokenizer.matchQuery(for: "   "))
        XCTAssertNil(KnowledgeTokenizer.matchQuery(for: "！！"))
    }

    func testChineseAndEnglishSearchReturnSnippetsWithSourceAndPosition() throws {
        let root = try makeRoot()
        let store = KnowledgeStore(root: root)
        let space = try store.ensureDefaultSpace()[0]
        XCTAssertEqual(space.name, "默认空间")

        let chineseText = "第一行无关内容\n第二行讲知识库的用法，这里有关键词。\n第三行也无关"
        let chinese = try store.importText(chineseText, title: "笔记", spaceID: space.id)
        XCTAssertEqual(chinese.change, .created)
        XCTAssertEqual(chinese.document.chunkCount, 1)

        let hits = try store.search("知识库")
        XCTAssertEqual(hits.total, 1)
        XCTAssertEqual(hits.results.count, 1)
        let hit = hits.results[0]
        XCTAssertEqual(hit.title, "笔记")
        XCTAssertEqual(hit.source, .paste)
        XCTAssertEqual(hit.spaceID, space.id)
        XCTAssertEqual(hit.spaceName, "默认空间")
        XCTAssertEqual(hit.documentID, chinese.document.id)
        XCTAssertEqual(hit.chunkIndex, 1)
        XCTAssertEqual(hit.startLine, 1)
        XCTAssertEqual(hit.endLine, 3)
        XCTAssertEqual(hit.startOffset, 0)
        XCTAssertTrue(hit.snippet.contains("知识库"))

        let englishText = "The Memory Store keeps durable preferences.\nAnother line about storage."
        _ = try store.importText(englishText, title: "Notes", spaceID: space.id)

        // 英文大小写不敏感，词尾 * 是前缀匹配。
        XCTAssertEqual(try store.search("memory").results.map(\.title), ["Notes"])
        XCTAssertEqual(try store.search("MEMORY").results.map(\.title), ["Notes"])
        XCTAssertEqual(try store.search("pref*").results.map(\.title), ["Notes"])
        XCTAssertEqual(try store.search("storage").results.map(\.title), ["Notes"])

        // 空格与 | 分隔的词，命中任意一个都返回。
        let either = try store.search("知识库|preferences").results
        XCTAssertEqual(Set(either.map(\.title)), ["笔记", "Notes"])
        XCTAssertEqual(try store.search("存储 storage").total, 1)
        XCTAssertEqual(try store.search("记忆 memory").results.map(\.title), ["Notes"])

        // 标题也进入索引。
        XCTAssertEqual(try store.search("笔记").results.map(\.documentID), [chinese.document.id])

        // 没有命中时是空结果，不是错误。
        let none = try store.search("不存在的词xyz")
        XCTAssertTrue(none.results.isEmpty)
        XCTAssertEqual(none.total, 0)

        // 空查询和过长的查询会被拒绝。
        XCTAssertThrowsError(try store.search("   ")) { XCTAssertEqual($0 as? KnowledgeError, .emptyQuery) }
        let tooLong = String(repeating: "长", count: KnowledgeStore.maximumQueryCharacters + 1)
        XCTAssertThrowsError(try store.search(tooLong)) {
            XCTAssertEqual($0 as? KnowledgeError, .queryTooLong(KnowledgeStore.maximumQueryCharacters))
        }
    }

    func testSnippetCentersOnMatchAndCollapsesNewlines() {
        let text = "开头\n" + String(repeating: "甲", count: 150) + "关键词" + String(repeating: "乙", count: 150) + "\n结尾"
        let snippet = KnowledgeSnippet.make(text: text, query: "关键词", maximumCharacters: 60)
        XCTAssertTrue(snippet.contains("关键词"))
        XCTAssertFalse(snippet.contains("\n"))
        XCTAssertTrue(snippet.hasPrefix("…"))
        XCTAssertTrue(snippet.hasSuffix("…"))
        XCTAssertEqual(KnowledgeSnippet.make(text: "短文本", query: "短", maximumCharacters: 60), "短文本")
    }

    // MARK: 空间隔离与删除

    func testSpacesIsolateDocumentsAndDeletingCleansFilesAndIndex() throws {
        let root = try makeRoot()
        let store = KnowledgeStore(root: root)
        let defaultSpace = try store.ensureDefaultSpace()[0]
        let work = try store.createSpace(name: "工作")
        let personal = try store.createSpace(name: "个人")
        XCTAssertEqual(try store.spaces().map(\.name), ["默认空间", "工作", "个人"])

        let workDocument = try store.importText("项目的部署流程说明", title: "部署", spaceID: work.id)
        let personalDocument = try store.importText("部署也是生活的一部分", title: "生活", spaceID: personal.id)

        XCTAssertEqual(try store.documents(spaceID: work.id).map(\.id), [workDocument.document.id])
        XCTAssertEqual(try store.documents(spaceID: personal.id).map(\.id), [personalDocument.document.id])
        XCTAssertEqual(Set(try store.documents().map(\.spaceID)), [work.id, personal.id])

        // 搜索全部空间能找到两篇；按空间过滤只返回该空间的那篇。
        XCTAssertEqual(Set(try store.search("部署").results.map(\.spaceID)), [work.id, personal.id])
        let filtered = try store.search("部署", spaceID: work.id)
        XCTAssertEqual(filtered.total, 1)
        XCTAssertEqual(filtered.results.map(\.documentID), [workDocument.document.id])
        XCTAssertEqual(filtered.results.map(\.spaceName), ["工作"])
        XCTAssertTrue(try store.search("部署", spaceID: defaultSpace.id).results.isEmpty)
        XCTAssertEqual(try store.search("部署", spaceID: defaultSpace.id).total, 0)

        // 删除空间：它的文档文件和索引一起清理，其他空间不受影响。
        let documentsDirectory = store.directory.appendingPathComponent("documents", isDirectory: true)
        let workFile = documentsDirectory.appendingPathComponent(workDocument.document.id + ".json")
        let personalFile = documentsDirectory.appendingPathComponent(personalDocument.document.id + ".json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: workFile.path))
        try store.deleteSpace(id: work.id)
        XCTAssertEqual(try store.spaces().map(\.id), [defaultSpace.id, personal.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: workFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: personalFile.path))
        XCTAssertTrue(try store.documents(spaceID: work.id).isEmpty)
        XCTAssertTrue(try store.search("部署", spaceID: work.id).results.isEmpty)
        XCTAssertEqual(try store.search("部署").results.map(\.documentID), [personalDocument.document.id])

        // 最后一个空间不能删，删除后列表与索引都和原来一样。
        try store.deleteSpace(id: personal.id)
        XCTAssertThrowsError(try store.deleteSpace(id: defaultSpace.id)) { XCTAssertEqual($0 as? KnowledgeError, .lastSpace) }
        XCTAssertEqual(try store.spaces().map(\.id), [defaultSpace.id])
        XCTAssertThrowsError(try store.deleteSpace(id: "missing")) { XCTAssertEqual($0 as? KnowledgeError, .spaceNotFound) }
        XCTAssertTrue(try store.search("部署").results.isEmpty)
    }

    func testSpaceNamesDefaultsAndValidation() throws {
        let root = try makeRoot()
        let store = KnowledgeStore(root: root)
        let spaces = try store.ensureDefaultSpace()
        XCTAssertEqual(spaces.map(\.id), [KnowledgeStore.defaultSpaceID])
        XCTAssertEqual(spaces.map(\.name), ["默认空间"])
        XCTAssertEqual(try store.ensureDefaultSpace().count, 1)

        XCTAssertThrowsError(try store.createSpace(name: "  \n ")) { XCTAssertEqual($0 as? KnowledgeError, .emptySpaceName) }
        XCTAssertThrowsError(try store.createSpace(name: "默认空间")) {
            XCTAssertEqual($0 as? KnowledgeError, .duplicateSpaceName("默认空间"))
        }
        XCTAssertThrowsError(try store.createSpace(name: String(repeating: "长", count: KnowledgeStore.maximumSpaceNameLength + 1))) {
            XCTAssertEqual($0 as? KnowledgeError, .invalidSpaceName)
        }
        XCTAssertThrowsError(try store.createSpace(name: "两行\n名称")) { XCTAssertEqual($0 as? KnowledgeError, .invalidSpaceName) }

        let created = try store.createSpace(name: "  工作  ")
        XCTAssertEqual(created.name, "工作")
        let renamed = try store.renameSpace(id: created.id, name: "项目笔记")
        XCTAssertEqual(renamed.name, "项目笔记")
        XCTAssertEqual(try store.spaces().map(\.name), ["默认空间", "项目笔记"])
        XCTAssertThrowsError(try store.renameSpace(id: created.id, name: "默认空间")) {
            XCTAssertEqual($0 as? KnowledgeError, .duplicateSpaceName("默认空间"))
        }
        XCTAssertThrowsError(try store.renameSpace(id: "missing", name: "新名字")) { XCTAssertEqual($0 as? KnowledgeError, .spaceNotFound) }

        // 文档校验。
        XCTAssertThrowsError(try store.importText("  \n  ", title: "空白", spaceID: created.id)) {
            XCTAssertEqual($0 as? KnowledgeError, .emptyDocument)
        }
        XCTAssertThrowsError(try store.importText("正文", title: "两行\n标题", spaceID: created.id)) {
            XCTAssertEqual($0 as? KnowledgeError, .invalidTitle)
        }
        XCTAssertThrowsError(try store.importText("正文", title: "标题", spaceID: "missing")) {
            XCTAssertEqual($0 as? KnowledgeError, .spaceNotFound)
        }
        XCTAssertThrowsError(try store.importProjectFile(projectRoot: root, relativePath: "missing.md", spaceID: created.id)) { error in
            XCTAssertEqual(error as? KnowledgeError, .fileUnreadable("找不到文件 missing.md"))
        }
        XCTAssertTrue(try store.documents().isEmpty)
        XCTAssertTrue(try store.search("正文").results.isEmpty)
    }

    // MARK: 重复导入

    func testReimportUpdatesOrDeduplicates() throws {
        let root = try makeRoot()
        let store = KnowledgeStore(root: root)
        let space = try store.ensureDefaultSpace()[0]

        let first = try store.importText("第一版内容：部署说明", title: "手册", spaceID: space.id)
        XCTAssertEqual(first.change, .created)
        let same = try store.importText("第一版内容：部署说明", title: "手册", spaceID: space.id)
        XCTAssertEqual(same.change, .unchanged)
        XCTAssertEqual(same.document.id, first.document.id)
        XCTAssertEqual(try store.documents().count, 1)

        let second = try store.importText("第二版内容：回滚说明", title: "手册", spaceID: space.id)
        XCTAssertEqual(second.change, .updated)
        XCTAssertEqual(second.document.id, first.document.id)
        XCTAssertEqual(second.document.importedAt.timeIntervalSince1970, first.document.importedAt.timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(try store.documents().count, 1)
        XCTAssertTrue(try store.search("部署").results.isEmpty)
        XCTAssertEqual(try store.search("回滚").results.map(\.documentID), [first.document.id])

        // 同名文本导入到另一个空间是另一篇文档，两个空间互不影响。
        let otherSpace = try store.createSpace(name: "另一处")
        let other = try store.importText("第一版内容：部署说明", title: "手册", spaceID: otherSpace.id)
        XCTAssertEqual(other.change, .created)
        XCTAssertNotEqual(other.document.id, first.document.id)
        XCTAssertEqual(Set(try store.search("部署").results.map(\.spaceID)), [otherSpace.id])

        // 项目文件：同一路径重复导入去重/更新，路径规范化后仍算同一篇。
        let project = root.appendingPathComponent("Project", isDirectory: true)
        let docs = project.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let intro = docs.appendingPathComponent("intro.md")
        try "Markdown 文件里的知识库介绍".write(to: intro, atomically: true, encoding: .utf8)
        let fileFirst = try store.importProjectFile(projectRoot: project, relativePath: "docs/intro.md", spaceID: space.id)
        XCTAssertEqual(fileFirst.change, .created)
        XCTAssertEqual(fileFirst.document.source, .projectFile(path: "docs/intro.md"))
        XCTAssertEqual(fileFirst.document.title, "intro.md")
        let fileSame = try store.importProjectFile(projectRoot: project, relativePath: "./docs//intro.md", spaceID: space.id)
        XCTAssertEqual(fileSame.change, .unchanged)
        XCTAssertEqual(fileSame.document.id, fileFirst.document.id)
        try "Markdown 文件更新后的内容".write(to: intro, atomically: true, encoding: .utf8)
        let fileUpdated = try store.importProjectFile(projectRoot: project, relativePath: "docs/intro.md", spaceID: space.id)
        XCTAssertEqual(fileUpdated.change, .updated)
        XCTAssertEqual(fileUpdated.document.id, fileFirst.document.id)
        XCTAssertEqual(try store.documents(spaceID: space.id).count, 2)
        XCTAssertEqual(try store.search("更新后").results.map(\.documentID), [fileFirst.document.id])
        XCTAssertEqual(try store.search("回滚").results.map(\.documentID), [first.document.id])

        // 标题参数可以覆盖默认的文件名。
        let titled = try store.importProjectFile(projectRoot: project, relativePath: "docs/intro.md", spaceID: space.id, title: "介绍文档")
        XCTAssertEqual(titled.change, .created)
        XCTAssertEqual(titled.document.title, "介绍文档")
        XCTAssertEqual(try store.documents(spaceID: space.id).count, 3)
    }

    // MARK: 二进制、过大与越界

    func testRejectsBinaryOversizeAndPathsOutsideProject() throws {
        let root = try makeRoot()
        let store = KnowledgeStore(root: root)
        let space = try store.ensureDefaultSpace()[0]
        let project = root.appendingPathComponent("Project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)

        // 二进制：PNG 头里有 NUL 字节。
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
        try png.write(to: project.appendingPathComponent("image.png"))
        XCTAssertThrowsError(try store.importProjectFile(projectRoot: project, relativePath: "image.png", spaceID: space.id)) {
            XCTAssertEqual($0 as? KnowledgeError, .binaryContent)
        }

        // 不是合法的 UTF-8：可能是二进制文件或别的编码。
        try Data([0x66, 0x6F, 0xFF, 0xFE, 0x6F]).write(to: project.appendingPathComponent("broken.txt"))
        XCTAssertThrowsError(try store.importProjectFile(projectRoot: project, relativePath: "broken.txt", spaceID: space.id)) {
            XCTAssertEqual($0 as? KnowledgeError, .unsupportedEncoding)
        }

        // 过大的文件：按上限读一部分就拒绝。
        try Data(repeating: 0x61, count: KnowledgeStore.maximumDocumentBytes + 1).write(to: project.appendingPathComponent("big.txt"))
        XCTAssertThrowsError(try store.importProjectFile(projectRoot: project, relativePath: "big.txt", spaceID: space.id)) { error in
            guard case let .tooLarge(bytes, limit)? = error as? KnowledgeError else {
                XCTFail("expected tooLarge, got \(error)")
                return
            }
            XCTAssertGreaterThan(bytes, limit)
            XCTAssertEqual(limit, KnowledgeStore.maximumDocumentBytes)
        }

        // 粘贴文本里的 NUL 也按二进制拒绝；空白与超大文本同样被拒绝。
        XCTAssertThrowsError(try store.importText("正常文字\u{0}后面", title: "坏文本", spaceID: space.id)) {
            XCTAssertEqual($0 as? KnowledgeError, .binaryContent)
        }
        let huge = String(repeating: "a", count: KnowledgeStore.maximumDocumentBytes + 1)
        XCTAssertThrowsError(try store.importText(huge, title: "超大", spaceID: space.id)) { error in
            guard case let .tooLarge(bytes, limit)? = error as? KnowledgeError else {
                XCTFail("expected tooLarge, got \(error)")
                return
            }
            XCTAssertGreaterThan(bytes, limit)
        }

        // 越界的路径、绝对路径、目录、符号链接逃逸和不存在文件都不导入。
        let outside = root.appendingPathComponent("outside.txt")
        try "外面的文本".write(to: outside, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: project.appendingPathComponent("folder"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: project.appendingPathComponent("link.txt"), withDestinationURL: outside)
        XCTAssertThrowsError(try store.importProjectFile(projectRoot: project, relativePath: "../outside.txt", spaceID: space.id)) {
            XCTAssertEqual($0 as? KnowledgeError, .invalidPath)
        }
        XCTAssertThrowsError(try store.importProjectFile(projectRoot: project, relativePath: "docs/../../outside.txt", spaceID: space.id)) {
            XCTAssertEqual($0 as? KnowledgeError, .invalidPath)
        }
        XCTAssertThrowsError(try store.importProjectFile(projectRoot: project, relativePath: "/etc/hosts", spaceID: space.id)) {
            XCTAssertEqual($0 as? KnowledgeError, .invalidPath)
        }
        XCTAssertThrowsError(try store.importProjectFile(projectRoot: project, relativePath: "~/notes.md", spaceID: space.id)) {
            XCTAssertEqual($0 as? KnowledgeError, .invalidPath)
        }
        XCTAssertThrowsError(try store.importProjectFile(projectRoot: project, relativePath: "  ", spaceID: space.id)) {
            XCTAssertEqual($0 as? KnowledgeError, .invalidPath)
        }
        XCTAssertThrowsError(try store.importProjectFile(projectRoot: project, relativePath: "link.txt", spaceID: space.id)) {
            XCTAssertEqual($0 as? KnowledgeError, .invalidPath)
        }
        XCTAssertThrowsError(try store.importProjectFile(projectRoot: project, relativePath: "folder", spaceID: space.id)) {
            XCTAssertEqual($0 as? KnowledgeError, .fileUnreadable("folder 不是普通文件"))
        }
        XCTAssertThrowsError(try store.importProjectFile(projectRoot: project, relativePath: "missing.md", spaceID: space.id)) {
            XCTAssertEqual($0 as? KnowledgeError, .fileUnreadable("找不到文件 missing.md"))
        }

        XCTAssertTrue(try store.documents().isEmpty)
        XCTAssertTrue(try store.search("正常文字").results.isEmpty)
        XCTAssertTrue(try store.search("外面").results.isEmpty)
    }

    // MARK: 删除文档

    func testDeletingDocumentCleansIndexAndFile() throws {
        let root = try makeRoot()
        let store = KnowledgeStore(root: root)
        let space = try store.ensureDefaultSpace()[0]
        let first = try store.importText("独一无二的词甲", title: "甲", spaceID: space.id)
        let second = try store.importText("独一无二的词乙", title: "乙", spaceID: space.id)
        XCTAssertEqual(try store.search("词甲").results.map(\.documentID), [first.document.id])
        XCTAssertEqual(try store.search("词甲").total, 1)

        let file = store.directory.appendingPathComponent("documents", isDirectory: true)
            .appendingPathComponent(first.document.id + ".json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        try store.deleteDocument(id: first.document.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(try store.search("词甲").results.isEmpty)
        XCTAssertEqual(try store.search("词甲").total, 0)
        XCTAssertEqual(try store.search("词乙").results.map(\.documentID), [second.document.id])
        XCTAssertEqual(try store.documents().map(\.id), [second.document.id])
        XCTAssertThrowsError(try store.deleteDocument(id: first.document.id)) { XCTAssertEqual($0 as? KnowledgeError, .documentNotFound) }

        // 重新打开存储（新的实例）仍然看到同样的文档与索引。
        let reopened = KnowledgeStore(root: root)
        XCTAssertEqual(try reopened.documents().map(\.id), [second.document.id])
        XCTAssertEqual(try reopened.search("词乙").results.map(\.documentID), [second.document.id])
        XCTAssertTrue(try reopened.search("词甲").results.isEmpty)
    }

    // MARK: 坏数据保留

    func testBadEntriesUnreadableFilesAndCorruptIndexArePreserved() throws {
        let root = try makeRoot()
        let store = KnowledgeStore(root: root)
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)

        // 空间列表里混进两个读不出来的条目：好的照常读，坏的写回时原样保留。
        let kept = KnowledgeSpace(id: "space-1", name: "保留的空间")
        let keptValue = try JSONCoding.decode(JSONValue.self, from: try JSONCoding.encode(kept))
        let spacesFile = store.directory.appendingPathComponent("spaces.json")
        try JSONCoding.encode([keptValue, .string("坏条目"), .number(42)]).write(to: spacesFile)
        XCTAssertEqual(try store.spaces().map(\.name), ["保留的空间"])
        let created = try store.createSpace(name: "新空间")
        let savedSpaces = try JSONCoding.decode([JSONValue].self, from: try Data(contentsOf: spacesFile))
        XCTAssertEqual(savedSpaces.count, 4)
        XCTAssertTrue(savedSpaces.contains(.string("坏条目")))
        XCTAssertTrue(savedSpaces.contains(.number(42)))
        XCTAssertEqual(savedSpaces.filter { $0["name"]?.stringValue != nil }.count, 2)

        // 正常导入一篇文档，再放一个坏掉的文档文件：坏文件改名留档，好的照常列出和检索。
        let legit = try store.importText("可以检索的正文内容", title: "正常文档", spaceID: created.id)
        let documentsDirectory = store.directory.appendingPathComponent("documents", isDirectory: true)
        let brokenFile = documentsDirectory.appendingPathComponent("garbage.json")
        try Data("这不是 JSON".utf8).write(to: brokenFile)
        let listed = try store.documents()
        XCTAssertEqual(listed.map(\.title), ["正常文档"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: brokenFile.path))
        XCTAssertEqual(try entryNames(in: documentsDirectory, prefix: "garbage.json.unreadable-").count, 1)
        // 能解码但内容不合规则（文件名和 id 对不上）的也留档。
        let mismatched = documentsDirectory.appendingPathComponent("other.json")
        let wrongID = KnowledgeDocument(
            id: "some-other-id",
            spaceID: created.id,
            title: "错位文档",
            source: .paste,
            contentHash: "hash",
            importedAt: Date(),
            updatedAt: Date(),
            characterCount: 4,
            chunkCount: 1,
            text: "错位文档"
        )
        try JSONCoding.encode(wrongID).write(to: mismatched)
        let stillListed = try store.documents()
        XCTAssertEqual(stillListed.map(\.id), [legit.document.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: mismatched.path))
        XCTAssertEqual(try entryNames(in: documentsDirectory, prefix: "other.json.unreadable-").count, 1)

        // 索引文件被写坏：重开时留档旧库，按文档文件重建，文档不丢。
        try Data("not a sqlite database, just some junk bytes".utf8).write(to: store.indexURL)
        try store.reindexIfNeeded()
        XCTAssertEqual(try entryNames(in: store.directory, prefix: "knowledge.sqlite.unreadable-").count, 1)
        XCTAssertEqual(try store.search("可以检索").results.map(\.documentID), [legit.document.id])
        XCTAssertEqual(try store.spaces().map(\.name), ["保留的空间", "新空间"])

        // 整个空间列表文件都读不出来：改名留档，从头建默认空间，留档文件还在。
        try Data("{ broken".utf8).write(to: spacesFile)
        XCTAssertEqual(try store.spaces(), [])
        XCTAssertEqual(try entryNames(in: store.directory, prefix: "spaces.json.unreadable-").count, 1)
        XCTAssertEqual(try store.ensureDefaultSpace().map(\.name), [KnowledgeStore.defaultSpaceName])
        XCTAssertEqual(try store.spaces().map(\.name), [KnowledgeStore.defaultSpaceName])
        XCTAssertEqual(try store.search("可以检索").results.map(\.documentID), [legit.document.id])
    }

    func testReindexRebuildsMissingOrStaleIndexFromDocuments() throws {
        let root = try makeRoot()
        let store = KnowledgeStore(root: root)
        let space = try store.ensureDefaultSpace()[0]
        let document = try store.importText("重建索引用的独特词汇", title: "重建", spaceID: space.id)
        XCTAssertEqual(try store.search("独特词汇").results.map(\.documentID), [document.document.id])

        // 删掉索引文件：下一次对齐时按文档文件重建，检索恢复。
        try FileManager.default.removeItem(at: store.indexURL)
        try store.reindexIfNeeded()
        XCTAssertEqual(try store.search("独特词汇").results.map(\.documentID), [document.document.id])

        // 再对齐一次什么也不改，结果稳定。
        try store.reindexIfNeeded()
        XCTAssertEqual(try store.search("独特词汇").total, 1)

        // 文档文件被删除（例如外部清理）后，索引里多出来的分块在对齐时清掉。
        let file = store.directory.appendingPathComponent("documents", isDirectory: true)
            .appendingPathComponent(document.document.id + ".json")
        try FileManager.default.removeItem(at: file)
        try store.reindexIfNeeded()
        XCTAssertTrue(try store.search("独特词汇").results.isEmpty)
        XCTAssertTrue(try store.documents().isEmpty)
    }
}
