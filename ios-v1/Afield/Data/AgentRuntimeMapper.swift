import AfieldClientCore
import AfieldData
import Foundation

/// Maps `afield.v1.Agents` agent records/settings onto the frozen runtime
/// inventory/configuration shapes the device page and new-session picker read.
nonisolated enum AgentRuntimeMapper {
    static func runtime(
        from info: AgentsListResponseAgentInfo,
        settings: AgentSettings?,
        connectorID: V2ConnectorID
    ) -> V2DeviceRuntime {
        let status = runtimeStatus(info)
        let installedAndReachable = info.installed && info.missing == nil
        let available = installedAndReachable && status != .error && info.lastError == nil
        let schema = schemaBundle(info: info, settings: settings)
        let envKeys = settings?.envKeys ?? []
        var metadata: [String: JSONValue] = [
            "envKeys": .array(envKeys.map { .string($0) }),
            "kind": .string(info.kind),
            "protocol": .string(info.`protocol`),
            "customized": .bool(info.customized),
            "canSignOut": .bool(info.canSignOut),
            "sessionCount": .number(Double(info.sessionCount)),
        ]
        if let version = info.version { metadata["version"] = .string(version) }
        if let program = info.program { metadata["program"] = .string(program) }
        if let website = info.website { metadata["website"] = .string(website) }
        let error: JSONValue? = info.lastError.map {
            .object([
                "code": .string(info.status == "error" ? "runtime_error" : "runtime_unavailable"),
                "message": .string($0),
            ])
        }
        return V2DeviceRuntime(
            connectorId: connectorID,
            runtimeId: info.agentID,
            runtimeType: info.agentID,
            name: info.name,
            displayName: info.name,
            typeDisplayName: info.name,
            present: info.installed,
            available: available,
            reason: info.missing ?? info.lastError,
            configured: info.enabled,
            active: info.enabled,
            status: status,
            discovery: .object([:]),
            metadata: .object(metadata),
            schema: schema.schema,
            uiSchema: schema.uiSchema,
            defaults: schema.defaults,
            capabilities: ["installed": info.installed, "enabled": info.enabled],
            config: schema.config,
            error: error,
            phase: nil,
            lastDiscoveredAt: info.startedAt ?? "",
            createdAt: info.startedAt ?? "",
            updatedAt: info.startedAt ?? ""
        )
    }

    static func type(
        from info: AgentsListResponseAgentInfo,
        connectorID: V2ConnectorID
    ) -> V2RuntimeType {
        let schema = schemaBundle(info: info, settings: nil)
        let status = runtimeStatus(info)
        let available = info.installed && info.missing == nil && status != .error && info.lastError == nil
        var metadata: [String: JSONValue] = [
            "kind": .string(info.kind),
            "protocol": .string(info.`protocol`),
        ]
        if let version = info.version { metadata["version"] = .string(version) }
        if let website = info.website { metadata["website"] = .string(website) }
        if let login = info.login { metadata["login"] = .array(login.map { .string($0) }) }
        return V2RuntimeType(
            connectorId: connectorID,
            runtimeType: info.agentID,
            implementationType: info.kind,
            displayName: info.name,
            description: info.`protocol`.uppercased(),
            present: info.installed,
            available: available,
            reason: info.missing ?? info.lastError,
            recommended: false,
            recommendationRank: nil,
            discovery: .object([:]),
            configSchema: nil,
            schema: schema.schema,
            uiSchema: schema.uiSchema,
            defaults: schema.defaults,
            capabilities: ["installed": info.installed, "enabled": info.enabled],
            metadata: .object(metadata),
            instancePolicy: "single",
            maxInstances: 1,
            lastDiscoveredAt: info.startedAt ?? "",
            createdAt: info.startedAt ?? "",
            updatedAt: info.startedAt ?? ""
        )
    }

    static func inventory(
        connectorID: V2ConnectorID,
        agents: [AgentsListResponseAgentInfo],
        settingsByID: [String: AgentSettings]
    ) -> V2RuntimeInventory {
        V2RuntimeInventory(
            types: agents.map { type(from: $0, connectorID: connectorID) },
            instances: agents.map {
                runtime(from: $0, settings: settingsByID[$0.agentID], connectorID: connectorID)
            }
        )
    }

    static func runtimeStatus(_ info: AgentsListResponseAgentInfo) -> V2DeviceRuntimeStatus {
        guard info.enabled else { return .stopped }
        if info.status == "error" || info.lastError != nil { return .error }
        guard info.installed, info.missing == nil else { return .stopped }
        // A sleeping/just-enabled agent has its process stopped until the next
        // RPC wakes it; the connector starts it on inspect/create, so an
        // enabled installed agent is ready for a new session.
        return .running
    }

    private struct SchemaBundle {
        let schema: JSONValue
        let uiSchema: JSONValue
        let defaults: [String: JSONValue]
        let config: JSONValue?
    }

    private static func schemaBundle(
        info: AgentsListResponseAgentInfo,
        settings: AgentSettings?
    ) -> SchemaBundle {
        var properties: [String: JSONValue] = [
            "command": .object([
                "type": .string("string"),
                "title": .string("Command"),
            ]),
            "args": .object([
                "type": .string("array"),
                "items": .object(["type": .string("string")]),
                "title": .string("Arguments"),
            ]),
            "env": .object([
                "type": .string("object"),
                "additionalProperties": .object(["type": .string("string")]),
                "title": .string("Environment variables"),
            ]),
            "scratchDirs": .object([
                "type": .string("array"),
                "items": .object(["type": .string("string")]),
                "title": .string("Temporary workspace directories"),
            ]),
        ]
        var order: [JSONValue] = [
            .string("command"),
            .string("args"),
            .string("env"),
            .string("scratchDirs"),
        ]
        if info.autoTitle != nil || settings?.autoTitle != nil {
            properties["autoTitle"] = .object([
                "type": .string("boolean"),
                "title": .string("Automatic titles"),
            ])
            order.append(.string("autoTitle"))
        }
        if info.agyAppDataDir != nil || settings?.agyAppDataDir != nil {
            properties["agyAppDataDir"] = .object([
                "type": .string("string"),
                "enum": .array([.string("antigravity-cli"), .string("antigravity")]),
                "title": .string("Antigravity data directory"),
            ])
            order.append(.string("agyAppDataDir"))
        }
        let schema: JSONValue = .object([
            "type": .string("object"),
            "properties": .object(properties),
        ])
        let uiSchema: JSONValue = .object(["order": .array(order)])

        let scratch = settings?.scratchDirs ?? info.scratchDirs
        var defaults: [String: JSONValue] = [:]
        if !scratch.isEmpty { defaults["scratchDirs"] = .array(scratch.map { .string($0) }) }
        if let auto = settings?.autoTitle ?? info.autoTitle { defaults["autoTitle"] = .bool(auto) }
        if let agy = settings?.agyAppDataDir ?? info.agyAppDataDir {
            defaults["agyAppDataDir"] = .string(agy)
        }

        guard let settings else {
            return SchemaBundle(schema: schema, uiSchema: uiSchema, defaults: defaults, config: nil)
        }
        var config: [String: JSONValue] = [:]
        if let command = settings.command, !command.isEmpty {
            config["command"] = .string(command)
        }
        if let args = settings.args, !args.isEmpty {
            config["args"] = .array(args.map { .string($0) })
        }
        if !settings.envKeys.isEmpty {
            var env: [String: JSONValue] = [:]
            for key in settings.envKeys { env[key] = .string("") }
            config["env"] = .object(env)
        }
        if !scratch.isEmpty {
            config["scratchDirs"] = .array(scratch.map { .string($0) })
        }
        if let auto = settings.autoTitle { config["autoTitle"] = .bool(auto) }
        if let agy = settings.agyAppDataDir { config["agyAppDataDir"] = .string(agy) }
        return SchemaBundle(
            schema: schema,
            uiSchema: uiSchema,
            defaults: defaults,
            config: config.isEmpty ? nil : .object(config)
        )
    }
}
