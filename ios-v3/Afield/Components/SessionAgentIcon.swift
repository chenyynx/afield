import SwiftUI

/// Mirrors V2's `SessionAgentIcon` + `web-v3`'s `AgentIcon`: uses V2's existing Agent marks
/// (`afield-AgentClaudeCode`, `afield-AgentCodex`, `afield-AgentDeepSeek`, `afield-AgentPi`) verbatim, adds the new v3 marks,
/// and falls back to `afield-Bot` for runtimes without a dedicated mark.
struct SessionAgentIcon: View {
    let agent: String
    var name: String? = nil
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 18

    init(agent: String, name: String? = nil, size: CGFloat = 18) {
        self.agent = agent
        self.name = name
        _size = ScaledMetric(wrappedValue: size, relativeTo: .body)
    }

    private var resolvedAsset: String {
        Self.assetName(for: agent)
    }

    static func assetName(for agent: String) -> String {
        let id = agent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let compact = String(id.filter { !$0.isWhitespace && $0 != "_" && $0 != "-" })

        switch compact {
        case "pi":
            return "afield-AgentPi"
        case "codex":
            return "afield-AgentCodex"
        case "claude", "claudecode":
            return "afield-AgentClaudeCode"
        case "dsh", "deepseek", "deepseekharness":
            return "afield-AgentDeepSeek"
        default:
            break
        }

        if let direct = AppSymbolAssets.agentMarks[id] { return direct }
        if let directCompact = AppSymbolAssets.agentMarks[compact] { return directCompact }
        if id.hasPrefix("claude") || compact.hasPrefix("claude") { return "afield-AgentClaudeCode" }
        if id.hasPrefix("codex") || compact.hasPrefix("codex") { return "afield-AgentCodex" }
        if id.hasPrefix("antigravity") || id == "agy" { return AppSymbolAssets.agentMarks["antigravity"] ?? "afield-Bot" }
        if id.hasPrefix("dsh") || id == "deepseek" { return "afield-AgentDeepSeek" }
        if id.hasPrefix("minimax") || id == "mcode" { return AppSymbolAssets.agentMarks["minimax"] ?? "afield-Bot" }
        if id.hasPrefix("workbuddy") || id == "wb" { return AppSymbolAssets.agentMarks["workbuddy"] ?? "afield-Bot" }
        if id.hasPrefix("pi-") { return "afield-AgentPi" }
        return "afield-Bot"
    }

    var body: some View {
        Image(resolvedAsset)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityLabel(Text(verbatim: Self.displayName(for: agent, fallback: name)))
    }

    static func displayName(for agent: String, fallback: String? = nil) -> String {
        if let fallback, !fallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return fallback
        }
        let id = agent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch id {
        case "claude", "claude-code", "claudecode": return "Claude Code"
        case "codex": return "Codex"
        case "antigravity", "agy": return "Antigravity"
        case "dsh", "deepseek", "deepseek-harness", "deepseekharness": return "DeepSeek Harness"
        case "copilot": return "GitHub Copilot"
        case "cursor": return "Cursor"
        case "devin": return "Devin"
        case "droid": return "Factory Droid"
        case "goose": return "Goose"
        case "grok": return "Grok"
        case "junie": return "Junie"
        case "kilo": return "Kilo Code"
        case "kimi": return "Kimi"
        case "minimax", "mcode": return "MiniMax"
        case "opencode": return "OpenCode"
        case "pi": return "Pi"
        case "qoder": return "Qoder"
        case "qwen": return "Qwen Code"
        case "amp": return "Amp"
        case "auggie": return "Auggie"
        case "dirac": return "Dirac"
        case "vibe": return "Mistral Vibe"
        case "vtcode": return "VT Code"
        case "workbuddy", "wb": return "WorkBuddy"
        default: return agent.isEmpty ? "Agent" : agent
        }
    }
}
