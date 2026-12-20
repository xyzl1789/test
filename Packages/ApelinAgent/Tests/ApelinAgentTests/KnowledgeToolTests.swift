@testable import ApelinAgent
import ApelinCore
import enum ApelinProtocol.AgentDelegationToolPolicy
import enum ApelinProtocol.AgentToolName
import Foundation
import KWWKAI
import Testing

@Suite("Knowledge base search tool")
struct KnowledgeToolTests {
    /// apelin_knowledge_search's answer, as the model reads it.
    private struct Answer: Decodable {
        struct Result: Decodable {
            var space: String
            var spaceID: String
            var document: String
            var documentID: String
            var source: String
            var chunk: Int
            var lines: String
            var snippet: String
        }

        struct Space: Decodable {
            var id: String
            var name: String
        }

        var query: String
        var space: String?
        var results: [Result]
        var total: Int
        var spaces: [Space]
        var note: String?
    }

    private static func runner(
        _ home: TemporaryHome,
        _ store: KnowledgeStore,
        gate: ApprovalGate,
        policies: [ToolPolicyRule] = []
    ) throws -> ToolRunner {
        var approval = ApprovalPolicy(mode: .confirm)
        approval.presets.toolPolicies = policies
        return try ToolRunner(
            sessionID: UUID().uuidString,
            project: home.project,
            root: ScopedRoot(home.projectURL),
            policy: approval,
            backend: MockBackend(),
            digests: MockDigestLedger(),
            gate: gate,
            knowledge: store
        )
    }

    private static func text(_ result: AgentToolResult) -> String {
        result.content.compactMap { block -> String? in
            if case let .text(text) = block {
                return text.text
            }
            return nil
        }.joined()
    }

    private static func answer(_ result: AgentToolResult) throws -> Answer {
        try JSONDecoder().decode(Answer.self, from: Data(text(result).utf8))
    }

    @Test(.timeLimit(.minutes(1)))
    func `search returns sources, positions and snippets, filtered by space`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let store = KnowledgeStore(root: home.dataRoot.url)
        let defaultSpace = try store.ensureDefaultSpace()[0]
        let notes = try store.createSpace(name: "笔记")
        _ = try store.importText("第一行\n第二行讲本地知识库的检索方式\n第三行", title: "用法", spaceID: notes.id)
        _ = try store.importText("Local knowledge base full text search\nwith memory store notes.", title: "English", spaceID: defaultSpace.id)

        let runner = try Self.runner(home, store, gate: ApprovalGate { _ in }, policies: [ToolPolicyRule(tool: .knowledgeSearch, policy: .allow)])

        let chinese = try await runner.run(.local(.knowledgeSearch), toolCallID: "knowledge", arguments: ["query": "知识库"], cancellation: nil, mcp: nil)
        let chineseAnswer = try Self.answer(chinese)
        #expect(chineseAnswer.query == "知识库")
        #expect(chineseAnswer.total == 1)
        #expect(chineseAnswer.results.count == 1)
        let hit = try #require(chineseAnswer.results.first)
        #expect(hit.document == "用法")
        #expect(hit.space == "笔记")
        #expect(hit.spaceID == notes.id)
        #expect(hit.source == "粘贴文本")
        #expect(hit.chunk == 1)
        #expect(hit.lines == "1-3")
        #expect(hit.snippet.contains("知识库"))
        #expect(Set(chineseAnswer.spaces.map(\.name)) == ["默认空间", "笔记"])
        #expect(chineseAnswer.note == nil)

        // 按空间名筛选：只搜笔记空间能命中，只搜默认空间则没有中文词。
        let filtered = try await runner.run(.local(.knowledgeSearch), toolCallID: "knowledge-space", arguments: ["query": "知识库", "space": "笔记"], cancellation: nil, mcp: nil)
        let filteredAnswer = try Self.answer(filtered)
        #expect(filteredAnswer.results.map(\.spaceID) == [notes.id])
        #expect(filteredAnswer.space == "笔记")
        let other = try await runner.run(.local(.knowledgeSearch), toolCallID: "knowledge-other", arguments: ["query": "知识库", "space": "默认空间"], cancellation: nil, mcp: nil)
        let otherAnswer = try Self.answer(other)
        #expect(otherAnswer.results.isEmpty)
        #expect(otherAnswer.total == 0)
        #expect(otherAnswer.note != nil)

        // 英文大小写不敏感，词尾 * 是前缀匹配。
        let english = try await runner.run(.local(.knowledgeSearch), toolCallID: "knowledge-en", arguments: ["query": "MEM*"], cancellation: nil, mcp: nil)
        let englishAnswer = try Self.answer(english)
        #expect(englishAnswer.results.map(\.document) == ["English"])
        #expect(englishAnswer.results.first?.source == "粘贴文本")
        #expect(englishAnswer.results.first?.documentID.isEmpty == false)
    }

    @Test(.timeLimit(.minutes(1)))
    func `deny refuses, default asks, allow runs and the tool never changes the library`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let store = KnowledgeStore(root: home.dataRoot.url)
        let space = try store.ensureDefaultSpace()[0]
        _ = try store.importText("部署流程说明文档", title: "部署", spaceID: space.id)

        // 禁止：直接拒绝，不经过审批门。
        let deniedEvents = EventCollector()
        let deniedGate = ApprovalGate { await deniedEvents.add($0) }
        let denied = try Self.runner(home, store, gate: deniedGate, policies: [ToolPolicyRule(tool: .knowledgeSearch, policy: .deny)])
        let deniedError = await #expect(throws: ToolDeniedError.self) {
            try await denied.run(.local(.knowledgeSearch), toolCallID: "denied", arguments: ["query": "部署"], cancellation: nil, mcp: nil)
        }
        #expect(deniedError?.message.contains("禁止") == true)
        #expect(await deniedEvents.events.isEmpty)

        // 没有规则时默认询问：审批门收到这个工具的请求，用户拒绝后调用被拒绝。
        let events = EventCollector()
        let gate = ApprovalGate { await events.add($0) }
        let runner = try Self.runner(home, store, gate: gate)
        let answering = Task {
            var answered: Set<String> = []
            while !Task.isCancelled {
                for request in await gate.pending where !answered.contains(request.id) {
                    answered.insert(request.id)
                    try? await gate.resolve(request.id, decision: .deny(reason: "不给"))
                }
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
        }
        defer { answering.cancel() }
        await #expect(throws: ToolDeniedError.self) {
            try await runner.run(.local(.knowledgeSearch), toolCallID: "ask", arguments: ["query": "部署"], cancellation: nil, mcp: nil)
        }
        let requested = await events.events.compactMap { event -> ApprovalRequest? in
            if case let .approvalRequested(request) = event {
                return request
            }
            return nil
        }
        #expect(requested.count == 1)
        #expect(requested.first?.tool == AgentToolName.knowledgeSearch.rawValue)

        // 策略允许后不再询问；两次检索前后，知识库的文档、空间和索引内容完全不变（工具只读）。
        let allowedGateEvents = EventCollector()
        let allowed = try Self.runner(home, store, gate: ApprovalGate { await allowedGateEvents.add($0) }, policies: [ToolPolicyRule(tool: .knowledgeSearch, policy: .allow)])
        let documentsBefore = try store.documents()
        let spacesBefore = try store.spaces()
        let searchBefore = try store.search("部署")
        _ = try await allowed.run(.local(.knowledgeSearch), toolCallID: "allowed", arguments: ["query": "部署"], cancellation: nil, mcp: nil)
        _ = try await allowed.run(.local(.knowledgeSearch), toolCallID: "allowed-2", arguments: ["query": "部署", "space": space.name, "limit": 3], cancellation: nil, mcp: nil)
        #expect(try store.documents() == documentsBefore)
        #expect(try store.search("部署").results.map(\.documentID) == searchBefore.results.map(\.documentID))
        #expect(await allowedGateEvents.events.isEmpty)

        // 带作用域的「总是允许」也照常放行只读检索（它不涉及项目路径）。
        let scoped = try Self.runner(home, store, gate: ApprovalGate { _ in }, policies: [ToolPolicyRule(tool: .knowledgeSearch, policy: .allow, scopes: ["Sources"])])
        let scopedResult = try await scoped.run(.local(.knowledgeSearch), toolCallID: "scoped", arguments: ["query": "部署"], cancellation: nil, mcp: nil)
        #expect(try Self.answer(scopedResult).results.count == 1)
        // 知识库本身不在项目目录里：项目里没有多出任何文件。
        let projectNames = try FileManager.default.contentsOfDirectory(atPath: home.projectURL.path)
        #expect(!projectNames.contains("Knowledge"))
    }

    @Test(.timeLimit(.minutes(1)))
    func `unknown spaces and empty queries are refused with helpful messages`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let store = KnowledgeStore(root: home.dataRoot.url)
        _ = try store.ensureDefaultSpace()
        let runner = try Self.runner(home, store, gate: ApprovalGate { _ in }, policies: [ToolPolicyRule(tool: .knowledgeSearch, policy: .allow)])

        let unknown = await #expect(throws: ToolArgumentError.self) {
            try await runner.run(.local(.knowledgeSearch), toolCallID: "unknown", arguments: ["query": "部署", "space": "不存在的空间"], cancellation: nil, mcp: nil)
        }
        #expect(unknown?.message.contains("不存在的空间") == true)
        #expect(unknown?.message.contains(KnowledgeStore.defaultSpaceName) == true)

        let empty = await #expect(throws: ToolArgumentError.self) {
            try await runner.run(.local(.knowledgeSearch), toolCallID: "empty", arguments: ["query": "   "], cancellation: nil, mcp: nil)
        }
        #expect(empty?.message.contains("query") == true)

        // 空知识库检索不是错误：返回空结果与提示。
        let none = try await runner.run(.local(.knowledgeSearch), toolCallID: "none", arguments: ["query": "部署"], cancellation: nil, mcp: nil)
        let answer = try Self.answer(none)
        #expect(answer.results.isEmpty)
        #expect(answer.total == 0)
        #expect(answer.note?.contains("没有找到匹配的分块") == true)
    }

    @Test
    func `the tool is read only and does not ask for approval by default`() {
        let tool = AgentToolName.knowledgeSearch
        #expect(tool.rawValue == "apelin_knowledge_search")
        #expect(tool.risk == .readOnly)
        #expect(tool.isSensitiveRead)
        #expect(!ApprovalPresets.default.readTools.contains(tool))
        #expect(!ApprovalPresets.default.systemTools.contains(tool))
        #expect(!AgentToolName.legacyNames.values.contains(tool))
        // 参数只有查询、空间与条数：没有导入、修改或删除的入口。
        guard case let .object(schema) = tool.parameters,
              let propertiesValue = schema["properties"],
              case let .object(properties) = propertiesValue
        else {
            Issue.record("knowledge search parameters should be an object")
            return
        }
        #expect(Set(properties.keys) == ["query", "space", "limit"])
        #expect(schema["required"]?.canonicalJSON == "[\"query\"]")
        // 委托的受限会话把它当作只读操作。
        #expect(AgentDelegationToolPolicy.effect(of: tool.rawValue) == .read)
        // 没有强制必问的细节：策略允许或询问时不会带上任何审批卡内容。
        #expect(ToolRunner.allowsSessionScope(.local(tool), detail: .none))
    }
}
