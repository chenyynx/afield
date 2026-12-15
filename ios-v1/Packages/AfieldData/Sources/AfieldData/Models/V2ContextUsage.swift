import Foundation

/// One category row of a runtime's context-window breakdown (`categories[]`).
public struct V2ContextUsageCategory: Decodable, Hashable, Identifiable, Sendable {
    public let name: String
    public let tokens: Int
    public let kind: String?

    public var id: String { "\(name)#\(kind ?? "used")" }

    /// Categories the meter draws as free space / compaction buffer are not
    /// "used" context; they take the muted tone instead of a categorical one.
    public var isFreeOrBuffer: Bool { kind == "free" || kind == "buffer" }
}

public struct V2ContextUsageMcpTool: Decodable, Hashable, Identifiable, Sendable {
    public let name: String
    public let serverName: String
    public let tokens: Int

    public var id: String { "\(serverName)#\(name)" }
}

public struct V2ContextUsageMemoryFile: Decodable, Hashable, Identifiable, Sendable {
    public let path: String
    public let tokens: Int
    public let type: String?

    public var id: String { path }
}

public struct V2ContextUsageAgent: Decodable, Hashable, Identifiable, Sendable {
    public let agentType: String
    public let tokens: Int
    public let source: String?

    public var id: String { "\(agentType)#\(source ?? "")" }
}

public struct V2ContextUsageSkill: Decodable, Hashable, Identifiable, Sendable {
    public let name: String
    public let tokens: Int
    public let source: String?
    public let pluginName: String?

    public var id: String { "\(name)#\(pluginName ?? source ?? "")" }
}

/// The runtime's own context-window answer (server `ProtocolContextUsage`).
///
/// Detail lists are empty for runtimes that can only report a used/max pair
/// (codex): `hasBreakdown` stays false and the sheet renders the summary alone.
public struct V2ContextUsage: Decodable, Hashable, Sendable {
    public let runtime: String
    public let totalTokens: Int
    public let model: String?
    public let maxTokens: Int?
    public let percentage: Double?
    public let detail: String
    public let source: String
    public let measuredAt: String?
    public let categories: [V2ContextUsageCategory]
    public let mcpTools: [V2ContextUsageMcpTool]
    public let memoryFiles: [V2ContextUsageMemoryFile]
    public let agents: [V2ContextUsageAgent]
    public let skills: [V2ContextUsageSkill]

    public init(
        runtime: String,
        totalTokens: Int,
        model: String? = nil,
        maxTokens: Int? = nil,
        percentage: Double? = nil,
        detail: String = "summary",
        source: String = "runtime",
        measuredAt: String? = nil,
        categories: [V2ContextUsageCategory] = [],
        mcpTools: [V2ContextUsageMcpTool] = [],
        memoryFiles: [V2ContextUsageMemoryFile] = [],
        agents: [V2ContextUsageAgent] = [],
        skills: [V2ContextUsageSkill] = []
    ) {
        self.runtime = runtime
        self.totalTokens = totalTokens
        self.model = model
        self.maxTokens = maxTokens
        self.percentage = percentage
        self.detail = detail
        self.source = source
        self.measuredAt = measuredAt
        self.categories = categories
        self.mcpTools = mcpTools
        self.memoryFiles = memoryFiles
        self.agents = agents
        self.skills = skills
    }

    private enum CodingKeys: String, CodingKey {
        case runtime, totalTokens, model, maxTokens, percentage, detail, source, measuredAt
        case categories, mcpTools, memoryFiles, agents, skills
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        runtime = try container.decode(String.self, forKey: .runtime)
        totalTokens = try container.decode(Int.self, forKey: .totalTokens)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        maxTokens = try container.decodeIfPresent(Int.self, forKey: .maxTokens)
        percentage = try container.decodeIfPresent(Double.self, forKey: .percentage)
        detail = (try? container.decode(String.self, forKey: .detail)) ?? "summary"
        source = (try? container.decode(String.self, forKey: .source)) ?? "runtime"
        measuredAt = try container.decodeIfPresent(String.self, forKey: .measuredAt)
        categories = (try? container.decode([V2ContextUsageCategory].self, forKey: .categories)) ?? []
        mcpTools = (try? container.decode([V2ContextUsageMcpTool].self, forKey: .mcpTools)) ?? []
        memoryFiles = (try? container.decode([V2ContextUsageMemoryFile].self, forKey: .memoryFiles)) ?? []
        agents = (try? container.decode([V2ContextUsageAgent].self, forKey: .agents)) ?? []
        skills = (try? container.decode([V2ContextUsageSkill].self, forKey: .skills)) ?? []
    }

    public var hasBreakdown: Bool { !categories.isEmpty }

    /// The connector served its durable last-known summary because the live
    /// read was unavailable (restart / retired transport / offline).
    public var isCached: Bool { source.hasSuffix(".cache") }

    /// The client's own timeline arithmetic — the ring's last-resort fallback.
    public var isEstimate: Bool { detail == "estimate" }

    public var fraction: Double? {
        guard let maxTokens, maxTokens > 0 else { return nil }
        return min(max(Double(totalTokens) / Double(maxTokens), 0), 1)
    }

    /// Whole percent for the label; the runtime's own number wins when it
    /// sent one, otherwise derived from used/max (never invented when both
    /// sides are unknown).
    public var percentUsed: Int? {
        if let percentage, percentage.isFinite {
            // The runtime is untrusted input: clamp before the Int conversion
            // so NaN / ±inf / out-of-range values can never trap.
            return Int(min(max(percentage, 0), 100).rounded())
        }
        guard let fraction else { return nil }
        return Int((fraction * 100).rounded())
    }

    public var remainingPercent: Int? { percentUsed.map { max(0, 100 - $0) } }

    /// Categories worth drawing: zero-token rows are hidden by the official
    /// renderer and would otherwise add invisible slivers to the meter.
    public var visibleCategories: [V2ContextUsageCategory] {
        categories.filter { $0.tokens > 0 }
    }
}
