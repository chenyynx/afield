import AfieldClientCore
import Foundation
import AfieldData

struct V2DeviceManagementService {
    let connectorAPI: any V2ConnectorAPIProtocol
    let devices: V1DeviceController
    /// v1 dashboard rows used for archive-all session operations; nil keeps
    /// the legacy `/api/v2` archive endpoint (previews/tests).
    var dashboard: V2DashboardRepository? = nil
    /// v1 agent inventory/settings bridge; nil keeps the legacy runtime API.
    var agents: AgentsV1Service? = nil

    func runtimes(connectorId: V2ConnectorID) async throws -> [V2DeviceRuntime] {
        if let agents { return try await agents.runtimes(connectorID: connectorId) }
        return try await connectorAPI.listRuntimes(connectorId: connectorId).runtimes
    }

    func discoverRuntimes(connectorId: V2ConnectorID) async throws -> [V2DeviceRuntime] {
        try await connectorAPI.discoverRuntimes(connectorId: connectorId).runtimes
    }

    func renameConnector(connectorId: V2ConnectorID, name: String) async throws -> V2Connector {
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedName.isEmpty else { throw V2BusinessError.emptyDeviceName }
        return try await devices.rename(deviceID: connectorId, name: normalizedName)
    }

    func deleteConnector(connectorId: V2ConnectorID) async throws {
        try await devices.delete(deviceID: connectorId)
    }

    func setConnectorColor(connectorId: V2ConnectorID, color: String?) async throws -> V2Connector {
        try await devices.setColor(deviceID: connectorId, color: color)
    }

    func saveRuntimeConfig(
        connectorId: V2ConnectorID,
        runtimeId: V2RuntimeID,
        config: [String: JSONValue]
    ) async throws -> V2DeviceRuntime {
        if let agents {
            let runtime = try await agents.runtime(connectorID: connectorId, agentID: runtimeId)
            let settings = try? await agents.settings(connectorID: connectorId, agentID: runtimeId)
            let update = agentUpdate(config: config, runtime: runtime, settings: settings)
            _ = try await agents.updateSettings(
                connectorID: connectorId,
                agentID: runtimeId,
                name: nil,
                command: update.command,
                args: update.args,
                envSet: update.envSet,
                envRemove: update.envRemove,
                restartIfRunning: true,
                scratchDirs: update.scratchDirs,
                agyAppDataDir: update.agyAppDataDir,
                autoTitle: update.autoTitle
            )
            return try await agents.runtime(connectorID: connectorId, agentID: runtimeId)
        }
        return try await connectorAPI.updateRuntimeConfig(
            connectorId: connectorId,
            runtimeId: runtimeId,
            request: V2RuntimeConfigUpdateRequest(config: config)
        )
    }

    func configureAndStartRuntime(
        connectorId: V2ConnectorID,
        runtimeId: V2RuntimeID,
        config: [String: JSONValue]
    ) async throws -> V2DeviceRuntime {
        _ = try await saveRuntimeConfig(
            connectorId: connectorId,
            runtimeId: runtimeId,
            config: config
        )
        return try await setRuntimeActive(
            connectorId: connectorId,
            runtimeId: runtimeId,
            active: true
        )
    }

    func setRuntimeActive(
        connectorId: V2ConnectorID,
        runtimeId: V2RuntimeID,
        active: Bool
    ) async throws -> V2DeviceRuntime {
        if let agents {
            if active {
                _ = try await agents.enable(connectorID: connectorId, agentID: runtimeId)
            } else {
                _ = try await agents.disable(connectorID: connectorId, agentID: runtimeId)
            }
            return try await agents.runtime(connectorID: connectorId, agentID: runtimeId)
        }
        return try await connectorAPI.updateRuntimeActive(
            connectorId: connectorId,
            runtimeId: runtimeId,
            request: V2RuntimeActiveUpdateRequest(active: active)
        )
    }

    func deleteRuntimeConfig(
        connectorId: V2ConnectorID,
        runtimeId: V2RuntimeID
    ) async throws -> V2DeviceRuntime {
        if let agents {
            _ = try await agents.disable(connectorID: connectorId, agentID: runtimeId)
            return try await agents.runtime(connectorID: connectorId, agentID: runtimeId)
        }
        return try await connectorAPI.deleteRuntimeConfig(
            connectorId: connectorId,
            runtimeId: runtimeId
        )
    }

    func archiveSessions(
        connectorId: V2ConnectorID,
        archived: Bool,
        scope: V2ConnectorSessionArchiveScope
    ) async throws -> [V2SessionMeta] {
        if let dashboard {
            let all = dashboard.sessions.filter { $0.connectorId == connectorId }
            let targets: [V2SessionMeta]
            switch scope {
            case .active: targets = all.filter { !$0.archived }
            case .archived: targets = all.filter(\.archived)
            case .all: targets = all
            }
            if targets.isEmpty { return [] }
            return try await dashboard.setSessionsArchived(
                sessionIds: targets.map(\.id),
                archived: archived
            )
        }
        return try await connectorAPI.archiveSessions(
            connectorId: connectorId,
            request: V2ConnectorSessionArchiveRequest(
                archived: archived,
                scope: scope
            )
        ).sessions
    }

    func inventory(connectorId: V2ConnectorID, discover: Bool = false) async throws -> V2RuntimeInventory {
        if let agents {
            return try await agents.inventory(connectorID: connectorId, refreshScan: discover)
        }
        let types = try await (discover
            ? connectorAPI.discoverRuntimeTypes(connectorId: connectorId)
            : connectorAPI.runtimeTypes(connectorId: connectorId))
        let instances = try await connectorAPI.listRuntimes(connectorId: connectorId)
        return V2RuntimeInventory(types: types.runtimeTypes, instances: instances.runtimes)
    }

    /// Retry uses current server inventory, including instances persisted by a
    /// previous create whose startup/response failed. Writes are never replayed.
    func addRuntime(connectorId: String, type: V2RuntimeType, name: String?, config: [String: JSONValue], newInstance: Bool = false) async throws -> V2DeviceRuntime {
        if let agents {
            let current = try await agents.runtime(connectorID: connectorId, agentID: type.runtimeType)
            let settings = try? await agents.settings(connectorID: connectorId, agentID: type.runtimeType)
            let update = agentUpdate(config: config, runtime: current, settings: settings)
            let requestedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasUpdate = update.command != nil || update.args != nil
                || !(update.envSet ?? [:]).isEmpty || !(update.envRemove ?? []).isEmpty
                || update.scratchDirs != nil || update.autoTitle != nil || update.agyAppDataDir != nil
                || (requestedName?.isEmpty == false && requestedName != current.name)
            if hasUpdate {
                _ = try await agents.updateSettings(
                    connectorID: connectorId,
                    agentID: type.runtimeType,
                    name: requestedName?.isEmpty == false ? requestedName : nil,
                    command: update.command,
                    args: update.args,
                    envSet: update.envSet,
                    envRemove: update.envRemove,
                    restartIfRunning: true,
                    scratchDirs: update.scratchDirs,
                    agyAppDataDir: update.agyAppDataDir,
                    autoTitle: update.autoTitle
                )
            }
            if !current.configured {
                _ = try await agents.enable(connectorID: connectorId, agentID: type.runtimeType)
            }
            return try await agents.runtime(connectorID: connectorId, agentID: type.runtimeType)
        }
        let inventory = try await inventory(connectorId: connectorId)
        guard let currentType = inventory.types.first(where: { $0.id == type.id }), currentType.present else {
            throw V2BusinessError.workspaceFilesUnavailable(message: String(localized: "这个 Agent 已不可用，请刷新设备。"))
        }
        let configured = inventory.configuredInstances.first { $0.runtimeType == type.runtimeType }
        // A named create retry can recover exactly that instance without adding another.
        let named = name.flatMap { name in inventory.instances.first { $0.runtimeType == type.runtimeType && $0.name == name } }
        let existing = named ?? (newInstance ? nil : configured) ?? inventory.reconfigurableInstance(for: currentType)
        if let existing {
            if existing.configured && existing.active && [.running, .starting].contains(existing.status) { return existing }
            if !existing.configured {
                _ = try await saveRuntimeConfig(connectorId: connectorId, runtimeId: existing.id, config: config)
            }
            return try await setRuntimeActive(connectorId: connectorId, runtimeId: existing.id, active: true)
        }
        guard inventory.canAdd(currentType) else {
            throw V2BusinessError.workspaceFilesUnavailable(message: String(localized: "这个 Agent 的实例数量已达上限。"))
        }
        let names = Set(inventory.instances.map { $0.name.lowercased() })
        var suggestion = currentType.displayName
        var suffix = 2
        while names.contains(suggestion.lowercased()) { suggestion = "\(currentType.displayName) \(suffix)"; suffix += 1 }
        return try await createRuntime(connectorId: connectorId, runtimeType: currentType.runtimeType,
            name: name ?? suggestion, config: config, active: true)
    }

    /// Creation is atomic at the API boundary: never persist an empty placeholder instance.
    func createRuntime(connectorId: V2ConnectorID, runtimeType: String, name: String, config: [String: JSONValue], active: Bool = true) async throws -> V2DeviceRuntime {
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedName.isEmpty else { throw V2BusinessError.emptyDeviceName }
        return try await connectorAPI.createRuntime(
            connectorId: connectorId,
            request: V2RuntimeInstanceCreateRequest(runtimeType: runtimeType, name: normalizedName, config: config, active: active)
        )
    }

    func renameRuntime(connectorId: V2ConnectorID, runtimeId: V2RuntimeID, name: String) async throws -> V2DeviceRuntime {
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedName.isEmpty else { throw V2BusinessError.emptyDeviceName }
        if let agents {
            _ = try await agents.updateSettings(
                connectorID: connectorId,
                agentID: runtimeId,
                name: normalizedName
            )
            return try await agents.runtime(connectorID: connectorId, agentID: runtimeId)
        }
        return try await connectorAPI.renameRuntime(
            connectorId: connectorId, runtimeId: runtimeId,
            request: V2RuntimeInstanceRenameRequest(name: normalizedName)
        )
    }

    func preferences(connectorId: V2ConnectorID) async throws -> [String: JSONValue] {
        if agents != nil { return [:] }
        return try await connectorAPI.preferences(connectorId: connectorId).preferences
    }

    private struct AgentUpdate {
        var command: String? = nil
        var args: [String]? = nil
        var envSet: [String: String]? = nil
        var envRemove: [String]? = nil
        var scratchDirs: [String]? = nil
        var autoTitle: Bool? = nil
        var agyAppDataDir: String? = nil
    }

    private func agentUpdate(
        config: [String: JSONValue],
        runtime: V2DeviceRuntime,
        settings: AgentSettings?
    ) -> AgentUpdate {
        var update = AgentUpdate()
        if let command = config["command"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !command.isEmpty {
            update.command = command
        }
        if let rawArgs = config["args"]?.arrayValue {
            let args = rawArgs.compactMap(\.stringValue)
            if !args.isEmpty { update.args = args }
        }
        if let env = config["env"]?.objectValue {
            let original = runtime.metadata["envKeys"]?.arrayValue?.compactMap(\.stringValue)
                ?? settings?.envKeys ?? []
            var set: [String: String] = [:]
            for (key, value) in env where !key.isEmpty {
                if let text = value.stringValue, !text.isEmpty { set[key] = text }
            }
            let removed = original.filter { key in
                guard let value = env[key] else { return true }
                return value.isNull
            }
            if !set.isEmpty { update.envSet = set }
            if !removed.isEmpty { update.envRemove = removed }
        }
        if let rawScratch = config["scratchDirs"]?.arrayValue {
            let dirs = rawScratch.compactMap(\.stringValue).filter { !$0.isEmpty }
            if !dirs.isEmpty { update.scratchDirs = dirs }
        }
        if let auto = config["autoTitle"]?.boolValue {
            update.autoTitle = auto
        }
        if let agy = config["agyAppDataDir"]?.stringValue, !agy.isEmpty {
            update.agyAppDataDir = agy
        }
        return update
    }

    func configSchema(runtime: V2DeviceRuntime) throws -> V2RuntimeConfigSchema {
        guard let schema = runtime.schema else { throw V2BusinessError.invalidRuntimeConfigSchema }
        return try V2RuntimeConfigSchema(schema: schema, uiSchema: runtime.uiSchema, defaults: runtime.defaults)
    }

    func configSchema(type: V2RuntimeType) throws -> V2RuntimeConfigSchema {
        guard let schema = type.configSchema?.schema ?? type.schema else {
            throw V2BusinessError.invalidRuntimeConfigSchema
        }
        return try V2RuntimeConfigSchema(
            schema: schema,
            uiSchema: type.configSchema?.uiSchema ?? type.uiSchema,
            defaults: type.configSchema?.defaults ?? type.defaults
        )
    }
}
