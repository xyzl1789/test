import ApelinCore
import Foundation
import Testing
@testable import ApelinProtocol

@Suite("Workflow host settings")
struct WorkflowHostSettingsTests {
    @Test("缺少设置快照时使用严格默认值，绝不自动放宽审批")
    func strictDefaults() {
        let settings = WorkflowHostSettings.strictDefault
        #expect(settings.approvalMode == .confirm)
        #expect(settings.asksBeforeScreen)
        #expect(!settings.allowsUnlock)
        #expect(settings.toolPoliciesWire == nil)
        #expect(settings.toolPolicies.items.isEmpty)
    }

    @Test("设置快照保留完整权限策略，编码往返不丢字段")
    func roundTripsPolicies() throws {
        let policy = AgentToolPolicy(tool: "shell_run", policy: "ask", scopes: ["Sources"])
        let settings = WorkflowHostSettings(
            approvalMode: .relaxed,
            asksBeforeScreen: false,
            allowsUnlock: false,
            toolPolicies: PreservedList([policy]),
            provider: .openAICompatible,
            accountID: "acc",
            model: "model-x",
            reasoningEffort: .high,
        )
        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(WorkflowHostSettings.self, from: data)
        #expect(decoded.approvalMode == .relaxed)
        #expect(decoded.asksBeforeScreen == false)
        #expect(decoded.toolPoliciesWire == [policy])
        #expect(decoded.provider == .openAICompatible)
        #expect(decoded.model == "model-x")
    }
}
