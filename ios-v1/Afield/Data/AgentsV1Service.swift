import AfieldClientCore
import Foundation

/// v1 agent inventory/settings bridge (`afield.v1.Agents` + `aap.v1.Agents`).
actor AgentsV1Service {
    private let runtime: V1SessionRuntime
    private let accountID: String

    init(runtime: V1SessionRuntime, accountID: String) {
        self.runtime = runtime
        self.accountID = accountID
    }

    // MARK: - Inventory

    func list(connectorID: String, refreshScan: Bool = false) async throws -> [AgentsListResponseAgentInfo] {
        do {
            let client = try await runtime.pool.agentsClient(for: connectorID)
            if refreshScan {
                return try await client.refreshScan().agents
            }
            return try await client.list().agents
        } catch {
            throw Self.map(error)
        }
    }

    /// Lightweight runtime list for new-session target selection.
    func runtimes(connectorID: String) async throws -> [V2DeviceRuntime] {
        let agents = try await list(connectorID: connectorID)
        return agents.map {
            AgentRuntimeMapper.runtime(from: $0, settings: nil, connectorID: connectorID)
        }
    }

    func inventory(connectorID: String, refreshScan: Bool = false) async throws -> V2RuntimeInventory {
        let agents = try await list(connectorID: connectorID, refreshScan: refreshScan)
        var settingsByID: [String: AgentSettings] = [:]
        for agent in agents where agent.enabled {
            if let settings = try? await settings(connectorID: connectorID, agentID: agent.agentID) {
                settingsByID[agent.agentID] = settings
            }
        }
        return AgentRuntimeMapper.inventory(
            connectorID: connectorID,
            agents: agents,
            settingsByID: settingsByID
        )
    }

    func runtime(
        connectorID: String,
        agentID: String,
        includeSettings: Bool = true
    ) async throws -> V2DeviceRuntime {
        let agents = try await list(connectorID: connectorID)
        guard let info = agents.first(where: { $0.agentID == agentID }) else {
            throw V2ClientFailure(kind: .unavailable, message: String(localized: "Agent 不存在。"))
        }
        var loadedSettings: AgentSettings?
        if includeSettings {
            loadedSettings = try? await settings(connectorID: connectorID, agentID: agentID)
        }
        return AgentRuntimeMapper.runtime(from: info, settings: loadedSettings, connectorID: connectorID)
    }

    // MARK: - Settings

    func settings(connectorID: String, agentID: String) async throws -> AgentSettings {
        do {
            let client = try await runtime.pool.agentsClient(for: connectorID)
            return try await client.getSettings(agentID: agentID)
        } catch {
            throw Self.map(error)
        }
    }

    func updateSettings(
        connectorID: String,
        agentID: String,
        name: String? = nil,
        command: String? = nil,
        args: [String]? = nil,
        envSet: [String: String]? = nil,
        envRemove: [String]? = nil,
        restartIfRunning: Bool? = nil,
        scratchDirs: [String]? = nil,
        agyAppDataDir: String? = nil,
        autoTitle: Bool? = nil
    ) async throws -> AgentSettingsResult {
        do {
            let client = try await runtime.pool.agentsClient(for: connectorID)
            return try await client.updateSettings(
                agentID: agentID,
                name: name,
                command: command,
                args: args,
                envSet: envSet,
                envRemove: envRemove,
                restartIfRunning: restartIfRunning,
                scratchDirs: scratchDirs,
                agyAppDataDir: agyAppDataDir,
                autoTitle: autoTitle
            )
        } catch {
            throw Self.map(error)
        }
    }

    func enable(connectorID: String, agentID: String) async throws -> AgentInfo {
        do {
            let client = try await runtime.pool.agentsClient(for: connectorID)
            return try await client.enable(agentID: agentID)
        } catch {
            throw Self.map(error)
        }
    }

    func disable(connectorID: String, agentID: String) async throws -> AgentInfo {
        do {
            let client = try await runtime.pool.agentsClient(for: connectorID)
            return try await client.disable(agentID: agentID)
        } catch {
            throw Self.map(error)
        }
    }

    // MARK: - AAP inspect

    func inspectContext(
        connectorID: String,
        agent: String,
        cwd: String? = nil
    ) async throws -> AAPInspectContextResponse {
        do {
            let client = try await runtime.pool.aapAgents(for: connectorID)
            return try await client.inspectContext(agent: agent, cwd: cwd)
        } catch {
            throw Self.map(error)
        }
    }

    private static func map(_ error: Error) -> Error {
        if error is CancellationError { return error }
        let message = ControlDeviceError(error).message
        if !message.isEmpty {
            return V2ClientFailure(kind: .rejected, message: message)
        }
        return V2ClientFailure(error)
    }
}
