import Foundation

public struct AapContextUsageCategory: Decodable, Sendable, Hashable {
    public var id: String?
    public var name: String
    public var tokens: Int
    public var kind: String?

    enum CodingKeys: String, CodingKey {
        case id, name, tokens, kind
    }
}

public struct AapContextUsageMcpTool: Decodable, Sendable, Hashable {
    public var name: String
    public var serverName: String
    public var tokens: Int

    enum CodingKeys: String, CodingKey {
        case name, tokens
        case serverName = "server_name"
    }
}

public struct AapContextUsageMemoryFile: Decodable, Sendable, Hashable {
    public var path: String
    public var type: String?
    public var tokens: Int

    enum CodingKeys: String, CodingKey {
        case path, type, tokens
    }
}

public struct AapContextUsageAgent: Decodable, Sendable, Hashable {
    public var agentType: String
    public var source: String?
    public var tokens: Int

    enum CodingKeys: String, CodingKey {
        case source, tokens
        case agentType = "agent_type"
    }
}

public struct AapContextUsageSkill: Decodable, Sendable, Hashable {
    public var name: String
    public var source: String?
    public var pluginName: String?
    public var tokens: Int

    enum CodingKeys: String, CodingKey {
        case name, source, tokens
        case pluginName = "plugin_name"
    }
}

/// `aap.v1.Sessions/get_context_usage` response: the runtime's context-window
/// usage with an optional per-category breakdown.
public struct AapContextUsage: Decodable, Sendable, Hashable {
    public var detail: String?
    public var model: String?
    public var totalTokens: Int
    public var maxTokens: Int?
    public var percentage: Double?
    public var source: String?
    public var measuredAt: String?
    public var categories: [AapContextUsageCategory]
    public var mcpTools: [AapContextUsageMcpTool]
    public var memoryFiles: [AapContextUsageMemoryFile]
    public var agents: [AapContextUsageAgent]
    public var skills: [AapContextUsageSkill]

    enum CodingKeys: String, CodingKey {
        case detail, model, percentage, source, categories, agents, skills
        case totalTokens = "total_tokens"
        case maxTokens = "max_tokens"
        case measuredAt = "measured_at"
        case mcpTools = "mcp_tools"
        case memoryFiles = "memory_files"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        detail = try container.decodeIfPresent(String.self, forKey: .detail)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        totalTokens = try container.decode(Int.self, forKey: .totalTokens)
        maxTokens = try container.decodeIfPresent(Int.self, forKey: .maxTokens)
        percentage = try container.decodeIfPresent(Double.self, forKey: .percentage)
        source = try container.decodeIfPresent(String.self, forKey: .source)
        measuredAt = try container.decodeIfPresent(String.self, forKey: .measuredAt)
        categories = (try? container.decode([AapContextUsageCategory].self, forKey: .categories)) ?? []
        mcpTools = (try? container.decode([AapContextUsageMcpTool].self, forKey: .mcpTools)) ?? []
        memoryFiles = (try? container.decode([AapContextUsageMemoryFile].self, forKey: .memoryFiles)) ?? []
        agents = (try? container.decode([AapContextUsageAgent].self, forKey: .agents)) ?? []
        skills = (try? container.decode([AapContextUsageSkill].self, forKey: .skills)) ?? []
    }
}
