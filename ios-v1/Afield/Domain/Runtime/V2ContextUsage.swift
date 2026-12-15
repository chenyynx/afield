import Foundation
import AfieldData

nonisolated struct V2ContextUsageResponse: Decodable {
    let usage: V2ContextUsage
    let serverTime: String
}

nonisolated enum V2ContextUsageDetail: String, Sendable {
    case summary
    case full
}

/// Token counts as the official sheet prints them: plain below 1,000, then
/// 万 with one decimal (whole 万 without one).
nonisolated enum ContextTokenFormat {
    static func wan(_ value: Int) -> String {
        guard value >= 1_000 else { return "\(value)" }
        let tenThousands = Double(value) / 10_000
        if abs(tenThousands - tenThousands.rounded()) < 0.05 {
            return "\(Int(tenThousands.rounded()))万"
        }
        return String(format: "%.1f万", tenThousands)
    }
}
