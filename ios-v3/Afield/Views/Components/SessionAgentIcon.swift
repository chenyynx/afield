import SwiftUI

/// Mirrors Web's SessionAgentIcon: the session's agent mark, or Lucide Bot for
/// runtimes without one. Paths come from the same SVGs as the Web sidebar.
struct SessionAgentIcon: View {
    let runtime: String
    let runtimeType: String?
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 18

    var body: some View {
        let agent = SessionAgentMark.resolve(runtime: runtime, runtimeType: runtimeType)
        Image(agent.asset).resizable().scaledToFit()
            .frame(width: size, height: size)
            .accessibilityLabel(Text(verbatim: agent.label))
    }
}

/// Which mark a runtime wears. Shared by the sidebar and the new-session empty
/// state so the two can never disagree about who the session is talking to.
enum SessionAgentMark {
    static func resolve(runtime: String, runtimeType: String?) -> (asset: String, label: String) {
        switch normalized(runtime: runtime, runtimeType: runtimeType) {
        case "codex": return ("afield-AgentCodex", "Codex")
        case "claude", "claudecode": return ("afield-AgentClaudeCode", "Claude Code")
        case "dsh", "deepseek", "deepseekharness": return ("afield-AgentDeepSeek", "DeepSeekRuntime")
        default: return ("afield-Bot", runtime)
        }
    }

    /// The mark's brand colour, where the brand has one that reads on both
    /// schemes. `nil` means "use the label colour" — Codex and the bot stay
    /// monochrome, which is the right reading for both.
    ///
    /// Claude's value is the capture's, converted from its Display P3 profile
    /// to sRGB: the raw screenshot pixels read (204, 124, 94), which is
    /// (217, 119, 87) — `#D97757` — once the profile is applied.
    static func tint(runtime: String, runtimeType: String?) -> Color? {
        switch normalized(runtime: runtime, runtimeType: runtimeType) {
        case "claude", "claudecode":
            return Color(red: 217 / 255, green: 119 / 255, blue: 87 / 255)
        case "dsh", "deepseek", "deepseekharness":
            return Color(red: 77 / 255, green: 107 / 255, blue: 254 / 255)
        default:
            return nil
        }
    }

    private static func normalized(runtime: String, runtimeType: String?) -> String {
        let source = runtimeType?.trimmingCharacters(in: .whitespacesAndNewlines)
        return String((source?.isEmpty == false ? source! : runtime).lowercased()
            .filter { !$0.isWhitespace && $0 != "_" && $0 != "-" })
    }
}

extension EnvironmentValues {
    /// 「显示Runtime角标」 as the sidebar resolved it (the user's choice, or
    /// on by default once two or more runtimes are configured). Off unless
    /// the sidebar says otherwise.
    @Entry var showsSessionRuntimeBadge = false
}

/// The sidebar's 20pt chat bubble with the session's runtime mark in its
/// bottom-right corner, so Claude / Codex / DSH sessions read apart at a
/// glance. The mark sits in a cut-out that follows its own outline (no disc,
/// no fill): the bubble is punched with the mark nudged around a small ring,
/// so whatever is behind the row (plain sidebar or the selection block) shows
/// through the gap.
struct SessionRuntimeBadgedIcon: View {
    let runtime: String
    let runtimeType: String?
    /// Ink for the bubble, and for marks without a brand tint (Codex).
    let ink: Color
    var showsBadge = true

    static let iconSide: CGFloat = 20
    static let badgeSide: CGFloat = 9
    /// Width of the cut-out around the mark.
    static let gap: CGFloat = 1.5
    /// Badge centre relative to the bubble's centre.
    static let badgeOffset = CGSize(width: 6, height: 5.5)

    /// Ring of offsets the knockout copies sit at; two radii keep the cut-out
    /// solid between the outer copies.
    private static let knockoutOffsets: [CGSize] = {
        var offsets = [CGSize.zero]
        for radius in [Self.gap / 2, Self.gap] {
            for step in 0..<12 {
                let angle = Double(step) * .pi / 6
                offsets.append(CGSize(width: radius * CGFloat(cos(angle)),
                                      height: radius * CGFloat(sin(angle))))
            }
        }
        return offsets
    }()

    var body: some View {
        let mark = SessionAgentMark.resolve(runtime: runtime, runtimeType: runtimeType)
        // Unknown runtimes resolve to the generic bot; they keep the plain
        // bubble rather than wear a badge that says nothing.
        let badged = self.showsBadge && mark.asset != "afield-Bot"
        ZStack {
            ZStack {
                bubble
                if badged {
                    ForEach(Self.knockoutOffsets.indices, id: \.self) { index in
                        markImage(mark.asset)
                            .foregroundStyle(Color.black)
                            .offset(x: Self.badgeOffset.width + Self.knockoutOffsets[index].width,
                                    y: Self.badgeOffset.height + Self.knockoutOffsets[index].height)
                            .blendMode(.destinationOut)
                    }
                }
            }
            .compositingGroup()
            if badged {
                markImage(mark.asset)
                    .foregroundStyle(SessionAgentMark.tint(runtime: runtime, runtimeType: runtimeType) ?? ink)
                    .offset(Self.badgeOffset)
            }
        }
        .frame(width: Self.iconSide, height: Self.iconSide)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: mark.label))
    }

    private var bubble: some View {
        Image("afield-IconChat")
            .resizable()
            .scaledToFit()
            .frame(width: Self.iconSide, height: Self.iconSide)
            .foregroundStyle(ink)
    }

    private func markImage(_ asset: String) -> some View {
        Image(asset)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: Self.badgeSide, height: Self.badgeSide)
    }
}

// Lives beside `SessionAgentMark` (Views) rather than in
// ProjectSidebarPreferences (Models): the unit-test target compiles Models
// without Views, so the Models file cannot name the mark.
extension ProjectSidebarPreferences {
    /// On once two or more kinds of runtime are configured. Counts by the mark
    /// each runtime wears, so aliases ("claude" / "claude-code") are one kind
    /// and unknown runtimes do not count. Sessions in the list count too: a
    /// device whose inventory was never loaded still shows what it runs.
    static func runtimeBadgeAutoDefault(configuredTypes: Data,
                                        sessionRuntimes: [(runtime: String, runtimeType: String?)]) -> Bool {
        let configured = (try? JSONDecoder().decode([String: [String]].self, from: configuredTypes)) ?? [:]
        var marks = Set<String>()
        for type in configured.values.joined() {
            marks.insert(SessionAgentMark.resolve(runtime: type, runtimeType: type).asset)
        }
        for session in sessionRuntimes {
            marks.insert(SessionAgentMark.resolve(runtime: session.runtime, runtimeType: session.runtimeType).asset)
            if marks.count > 2 { break }
        }
        marks.remove("afield-Bot")
        return marks.count >= 2
    }
}
