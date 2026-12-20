import enum ApelinCore.KnowledgeError
import struct ApelinCore.KnowledgeSearchAnswer
import struct ApelinCore.KnowledgeSpace
import struct ApelinCore.KnowledgeStore
import Foundation
import KWWKAI

/// apelin_knowledge_search 的实现。只读：只有检索，没有导入、修改或删除。
struct KnowledgeTools {
    let store: KnowledgeStore

    struct SpaceSummary: Encodable {
        var id: String
        var name: String
    }

    struct Result: Encodable {
        var space: String
        var spaceID: String
        var document: String
        var documentID: String
        var source: String
        var chunk: Int
        var lines: String
        var snippet: String
    }

    struct Answer: Encodable {
        var query: String
        var space: String?
        var results: [Result]
        var total: Int
        var spaces: [SpaceSummary]
        var note: String?
    }

    func search(_ arguments: JSONValue) throws -> Answer {
        let query = try arguments.requireString("query").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            throw ToolArgumentError("query 不能为空：请给出要在知识库里查找的关键词。")
        }
        guard query.count <= KnowledgeStore.maximumQueryCharacters else {
            throw ToolArgumentError("query 过长：最多 \(KnowledgeStore.maximumQueryCharacters) 个字符，请精简关键词。")
        }
        let spaces: [KnowledgeSpace]
        do {
            spaces = try store.spaces()
        } catch let error as KnowledgeError {
            throw ToolDeniedError(message: error.localizedDescription)
        }
        let requestedSpace = arguments.argNonEmptyString("space")?.trimmingCharacters(in: .whitespacesAndNewlines)
        var spaceID: String?
        if let requestedSpace {
            guard let match = spaces.first(where: {
                $0.id == requestedSpace
                    || $0.name == requestedSpace
                    || $0.name.localizedCaseInsensitiveCompare(requestedSpace) == .orderedSame
            }) else {
                let available = spaces.map(\.name).joined(separator: "、")
                throw ToolArgumentError("没有名为「\(requestedSpace)」的知识空间。现有空间：\(available.isEmpty ? "（暂无）" : available)。")
            }
            spaceID = match.id
        }
        let requestedLimit = arguments.argInt("limit") ?? KnowledgeStore.defaultSearchLimit
        let limit = min(max(1, requestedLimit), KnowledgeStore.maximumSearchLimit)
        let answer: KnowledgeSearchAnswer
        do {
            answer = try store.search(query, spaceID: spaceID, limit: limit)
        } catch let error as KnowledgeError {
            throw ToolDeniedError(message: error.localizedDescription)
        }
        let results = answer.results.map { hit in
            Result(
                space: hit.spaceName ?? hit.spaceID,
                spaceID: hit.spaceID,
                document: hit.title,
                documentID: hit.documentID,
                source: hit.source.label,
                chunk: hit.chunkIndex,
                lines: hit.startLine == hit.endLine ? "\(hit.startLine)" : "\(hit.startLine)-\(hit.endLine)",
                snippet: hit.snippet
            )
        }
        var note: String?
        if results.isEmpty {
            if spaces.isEmpty {
                note = "知识库还是空的。请用户在 设置 ▸ 知识库 中导入文本或项目里的文本/Markdown 文件后再检索。"
            } else if spaceID != nil {
                note = "这个空间里没有匹配的分块；可以省略 space 搜索全部空间，或换用更短的关键词。"
            } else {
                note = "没有找到匹配的分块；可以换用更短的关键词或同义词，多个词用空格或 | 分隔，词尾的 * 是前缀匹配。"
            }
        }
        return Answer(
            query: query,
            space: requestedSpace,
            results: results,
            total: answer.total,
            spaces: spaces.map { SpaceSummary(id: $0.id, name: $0.name) },
            note: note
        )
    }
}
