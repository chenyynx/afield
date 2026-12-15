import AfieldClientCore
import AfieldData
import Foundation

struct V2PreparedSession: Hashable {
    let runtime: V2DeviceRuntime
    let capabilities: V2RuntimeCapabilitySnapshot
    let catalogs: V2SessionCatalogs
}

struct V2SessionPreparationService {
    let connectorAPI: any V2ConnectorAPIProtocol
    /// v1 agent inventory/inspect bridge; nil keeps the legacy path.
    var agents: AgentsV1Service? = nil

    init(connectorAPI: any V2ConnectorAPIProtocol, agents: AgentsV1Service? = nil) {
        self.connectorAPI = connectorAPI
        self.agents = agents
    }

    /// New-session catalogs are Connector/instance resources; no session is created here.
    func prepare(connectorId: V2ConnectorID, runtimeId: V2RuntimeID) async throws -> V2PreparedSession {
        if let agents {
            let inspect = try await agents.inspectContext(
                connectorID: connectorId,
                agent: runtimeId
            )
            let runtime = try await agents.runtime(
                connectorID: connectorId,
                agentID: runtimeId,
                includeSettings: false
            )
            let mapper = AapSnapshotMapper()
            let capabilities = mapper.mapAgentCapabilities(
                agentID: runtimeId,
                capabilities: inspect.capabilities,
                selections: inspect.selections,
                hasCommands: !inspect.commands.isEmpty
            )
            let mappedCatalogs = mapper.mapSelectionCatalogs(
                runtime: runtimeId,
                selections: inspect.selections
            )
            return V2PreparedSession(
                runtime: runtime,
                capabilities: capabilities,
                catalogs: Self.catalogs(from: mappedCatalogs)
            )
        }
        async let runtime = connectorAPI.runtime(connectorId: connectorId, runtimeId: runtimeId)
        let capabilities = try await connectorAPI.runtimeCapabilities(connectorId: connectorId, runtimeId: runtimeId).capabilitySet
        async let model = capabilities.allows("catalog.model")
            ? connectorAPI.modelCatalog(connectorId: connectorId, runtimeId: runtimeId).catalog
            : V2ModelCatalog(runtime: runtimeId, revision: 0, models: [])
        async let permission = capabilities.allows("catalog.permission")
            ? connectorAPI.permissionCatalog(connectorId: connectorId, runtimeId: runtimeId).catalog
            : V2PermissionCatalog(runtime: runtimeId, revision: 0, permissions: [])
        return try await V2PreparedSession(
            runtime: runtime,
            capabilities: capabilities,
            catalogs: V2SessionCatalogs(model: model, permission: permission)
        )
    }

    func commands(connectorId: V2ConnectorID, runtimeId: V2RuntimeID) async throws -> [V2RuntimeCommand] {
        if let agents {
            let inspect = try await agents.inspectContext(connectorID: connectorId, agent: runtimeId)
            return inspect.commands.map { command in
                var metadata: [String: JSONValue] = [
                    "ui": .object(["kind": .string("execute")]),
                ]
                if let source = command.source { metadata["source"] = .string(source) }
                return V2RuntimeCommand(
                    id: command.id,
                    title: command.title ?? command.name,
                    description: command.description,
                    aliases: command.name == command.id ? [] : [command.name],
                    category: command.source,
                    scope: "session",
                    enabled: !(command.disabled ?? false),
                    disabledReason: command.disabledReason,
                    acceptsArgs: false,
                    argsSchema: nil,
                    metadata: .object(metadata)
                )
            }
        }
        return try await connectorAPI.commands(connectorId: connectorId, runtimeId: runtimeId).commands
    }

    private static func catalogs(from mapped: AapMappedSessionCatalogs) -> V2SessionCatalogs {
        let model = V2ModelCatalog(
            runtime: mapped.runtime,
            revision: 1,
            models: mapped.models.map { item in
                V2ModelCatalogItem(
                    enabled: true,
                    disabledReason: nil,
                    displayName: item.displayName,
                    id: item.id,
                    selectionId: item.selectionID,
                    description: item.detail,
                    default: item.isDefault,
                    reasoningItems: item.reasoningItems.map { reasoning in
                        V2ReasoningCatalogItem(
                            enabled: true,
                            disabledReason: nil,
                            displayName: reasoning.displayName,
                            id: reasoning.id,
                            fullModelId: nil,
                            selectionId: reasoning.selectionID,
                            description: reasoning.detail,
                            default: reasoning.isDefault,
                            metadata: reasoning.metadata
                        )
                    },
                    metadata: item.metadata
                )
            }
        )
        let permission = V2PermissionCatalog(
            runtime: mapped.runtime,
            revision: 1,
            permissions: mapped.permissions.map { item in
                V2PermissionCatalogItem(
                    enabled: true,
                    disabledReason: nil,
                    displayName: item.displayName,
                    id: item.id,
                    selectionId: item.selectionID,
                    description: item.detail,
                    default: item.isDefault,
                    metadata: item.metadata
                )
            }
        )
        return V2SessionCatalogs(model: model, permission: permission)
    }
}
