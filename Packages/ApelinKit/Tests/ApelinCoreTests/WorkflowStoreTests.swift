import Foundation
import Testing
@testable import ApelinCore

@Suite("Workflow store")
struct WorkflowStoreTests {
    private func makeRoot() throws -> URL {
        let root = try temporaryDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func sample(project: String = "demo", name: String = "示例") -> WorkflowDefinition {
        WorkflowDefinition(
            projectName: project,
            name: name,
            inputs: [WorkflowInput(name: "topic", defaultValue: "默认")],
            steps: [WorkflowStep(title: "第一步", prompt: "处理 {{topic}}")],
        )
    }

    @Test("定义与运行记录可保存、列出、删除，并按项目隔离")
    func roundTripsWithinProject() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try WorkflowStore(root: root, projectName: "demo")
        let definition = sample()
        try store.save(definition)
        #expect(store.definitions().map(\.id) == [definition.id])
        let loaded = try #require(store.definition(id: definition.id))
        #expect(loaded.name == definition.name)
        #expect(loaded.projectName == "demo")
        #expect(loaded.steps.map(\.id) == definition.steps.map(\.id))
        #expect(loaded.inputs == definition.inputs)

        var run = try WorkflowEngine.start(definition: definition, inputs: ["topic": "发布"])
        run.status = .succeeded
        try store.save(run)
        #expect(store.runs(workflowID: definition.id).map(\.id) == [run.id])
        let loadedRun = try #require(store.run(id: run.id))
        #expect(loadedRun.status == .succeeded)
        #expect(loadedRun.inputs["topic"] == "发布")
        #expect(loadedRun.steps.count == 1)

        // 另一个项目看不到 demo 的记录，也不能把 demo 的定义或运行存进自己的作用域。
        let other = try WorkflowStore(root: root, projectName: "other")
        #expect(other.definitions().isEmpty)
        #expect(other.runs().isEmpty)
        #expect(other.definition(id: definition.id) == nil)
        #expect(other.run(id: run.id) == nil)
        var foreign = sample(project: "other")
        try other.save(foreign)
        #expect(other.definitions().map(\.id) == [foreign.id])
        #expect(store.definitions().map(\.id) == [definition.id])
        foreign.projectName = "demo"
        #expect(throws: WorkflowStoreError.wrongProject) { try other.save(foreign) }
        var foreignRun = run
        foreignRun.projectName = "other"
        #expect(throws: WorkflowStoreError.wrongProject) { try store.save(foreignRun) }
        #expect(store.activeRuns().isEmpty)

        try store.deleteDefinition(id: definition.id)
        #expect(store.definition(id: definition.id) == nil)
        try store.deleteRun(id: run.id)
        #expect(store.run(id: run.id) == nil)
    }

    @Test("保存前校验定义，无效定义不会落盘")
    func refusesInvalidDefinition() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try WorkflowStore(root: root, projectName: "demo")
        let invalid = WorkflowDefinition(projectName: "demo", name: "空的", steps: [])
        #expect(throws: WorkflowStoreError.invalidDefinition(WorkflowValidationError.noSteps)) {
            try store.save(invalid)
        }
        #expect(store.definitions().isEmpty)
        #expect(throws: WorkflowStoreError.invalidProject("../escape")) {
            _ = try WorkflowStore(root: root, projectName: "../escape")
        }
    }

    @Test("损坏文件被改名留档，其他记录照常可读")
    func setsAsideUnreadableFile() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try WorkflowStore(root: root, projectName: "demo")
        let good = sample(name: "好的")
        let bad = sample(name: "坏的")
        try store.save(good)
        try store.save(bad)
        let badURL = store.projectDirectory
            .appendingPathComponent("definitions", isDirectory: true)
            .appendingPathComponent(bad.id.uuidString.lowercased() + ".json")
        try Data("{not json".utf8).write(to: badURL)

        let listed = store.definitions()
        #expect(listed.map(\.id) == [good.id])
        #expect(!FileManager.default.fileExists(atPath: badURL.path))
        let names = try FileManager.default.contentsOfDirectory(atPath: badURL.deletingLastPathComponent().path)
        #expect(names.contains { $0.hasPrefix(bad.id.uuidString.lowercased() + ".json.unreadable-") })
    }

    @Test("同一工作流的旧结束记录按上限清理，活动记录保留")
    func prunesOldTerminalRuns() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try WorkflowStore(root: root, projectName: "demo")
        let definition = sample()
        try store.save(definition)
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var active = try WorkflowEngine.start(definition: definition, inputs: [:], now: base)
        active.status = .paused
        try store.save(active)
        for offset in 0 ..< (WorkflowStore.maximumRunsPerWorkflow + 3) {
            var run = try WorkflowEngine.start(
                definition: definition,
                inputs: [:],
                now: base.addingTimeInterval(Double(offset + 1)),
            )
            run.status = .succeeded
            try store.save(run)
        }
        let stored = store.runs(workflowID: definition.id)
        #expect(stored.count == WorkflowStore.maximumRunsPerWorkflow)
        #expect(stored.contains { $0.id == active.id })
        #expect(stored.allSatisfy { $0.id == active.id || $0.status.isTerminal })
    }

    @Test("项目作用域列表只接受有效项目名")
    func listsProjectScopes() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("alpha"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("beta"), withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("file.txt"))
        #expect(WorkflowStore.projectNames(root: root) == ["alpha", "beta"])
    }
}
