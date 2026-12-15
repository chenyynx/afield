import AfieldClientCore
import Foundation
import Testing
@testable import AfieldData

@Suite struct AapAgentMappingTests {
    private let mapper = AapSnapshotMapper()

    private func inspectResponse() throws -> AAPInspectContextResponse {
        try AapFixtures.decodeJSON(
            AAPInspectContextResponse.self,
            from: """
            {
              "agent": {"id": "claude", "title": "Claude Code"},
              "cwd": "/repo",
              "capabilities": {
                "send": {"supported": true, "available": true},
                "steer": {"supported": true, "available": true},
                "queue": {"supported": false, "available": false},
                "input_file": {"supported": true, "available": true},
                "input_image": {"supported": true, "available": true}
              },
              "selections": [
                {
                  "id": "model",
                  "kind": "single",
                  "role": "model",
                  "label": "Model",
                  "value": "m1",
                  "options": [
                    {"value": "m1", "label": "Model One"},
                    {"value": "m2", "label": "Model Two"}
                  ]
                },
                {
                  "id": "effort",
                  "kind": "single",
                  "role": "effort",
                  "label": "Effort",
                  "value": "high",
                  "options": [
                    {"value": "low", "label": "Low"},
                    {"value": "high", "label": "High"}
                  ]
                },
                {
                  "id": "mode",
                  "kind": "single",
                  "role": "mode",
                  "label": "Mode",
                  "value": "plan",
                  "options": [
                    {"value": "plan", "label": "Plan"},
                    {"value": "auto", "label": "Auto"}
                  ]
                }
              ],
              "commands": [
                {"id": "compact", "name": "compact", "title": "Compact", "execution": "turn"}
              ]
            }
            """
        )
    }

    @Test func inspectContextMapsCapabilitiesCatalogsAndCommands() throws {
        let inspect = try inspectResponse()
        let capabilities = mapper.mapAgentCapabilities(
            agentID: "claude",
            capabilities: inspect.capabilities,
            selections: inspect.selections,
            hasCommands: !inspect.commands.isEmpty
        )
        #expect(capabilities.allows("session.send_message"))
        #expect(capabilities.allows("session.steer"))
        #expect(capabilities.allows("session.commands"))
        #expect(capabilities.allows("runtime.attachment"))
        #expect(capabilities.allows("catalog.model"))
        #expect(capabilities.allows("catalog.permission"))
        #expect(capabilities.allows("session.queue") == false)
        let send = try #require(capabilities.capability(id: "session.send_message"))
        #expect(send.sessionId == nil)
        #expect(send.runtime == "claude")
        let steer = try #require(capabilities.capability(id: "session.steer"))
        #expect(steer.parameters["attachments"]?.boolValue == true)

        let catalogs = mapper.mapSelectionCatalogs(runtime: "claude", selections: inspect.selections)
        #expect(catalogs.runtime == "claude")
        #expect(catalogs.models.map(\.id) == ["m1", "m2"])
        let m1 = try #require(catalogs.models.first)
        #expect(m1.isDefault)
        #expect(m1.reasoningItems.map(\.id) == ["low", "high"])
        #expect(m1.reasoningItems.map(\.selectionID) == ["m1\u{1F}low", "m1\u{1F}high"])
        #expect(m1.reasoningItems.first { $0.id == "high" }?.isDefault == true)
        #expect(catalogs.permissions.map(\.id) == ["plan", "auto"])
        #expect(catalogs.permissions.first { $0.id == "plan" }?.isDefault == true)
    }

    @Test func catalogScopesFilterModelAndPermission() throws {
        let inspect = try inspectResponse()
        let models = mapper.mapSelectionCatalogs(runtime: "claude", selections: inspect.selections, scopes: ["model"])
        #expect(!models.models.isEmpty)
        #expect(models.permissions.isEmpty)
        let permissions = mapper.mapSelectionCatalogs(runtime: "claude", selections: inspect.selections, scopes: ["permission"])
        #expect(permissions.models.isEmpty)
        #expect(permissions.permissions.count == 2)
    }

    @Test func agentCapabilitiesWithoutCommandsDoNotInventCommandsCapability() throws {
        let inspect = try inspectResponse()
        let capabilities = mapper.mapAgentCapabilities(
            agentID: "claude",
            capabilities: inspect.capabilities,
            selections: inspect.selections,
            hasCommands: false
        )
        #expect(capabilities.capability(id: "session.commands") == nil)
    }
}
