import Foundation
import AfieldData

nonisolated struct V2RuntimeStateResponse: Decodable, Hashable {
    let state: V2RuntimeState
    let serverTime: String?
}

nonisolated struct V2RuntimeSelectionUpdateResponse: Decodable, Hashable {
    let ok: Bool
    let state: V2RuntimeState?
    let connectorResult: JSONValue?
    let serverTime: String
}

nonisolated struct V2RuntimeSelectionUpdateRequest: Encodable, Hashable {
    let selections: [V2RuntimeSelectionScope: V2SelectionID?]

    enum CodingKeys: String, CodingKey {
        case selections
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        let rawSelections = Dictionary(uniqueKeysWithValues: selections.map { scope, value in
            (scope.rawValue, value)
        })
        try container.encode(rawSelections, forKey: .selections)
    }
}
