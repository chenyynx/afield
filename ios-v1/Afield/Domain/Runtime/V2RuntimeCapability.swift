import Foundation
import AfieldData

nonisolated struct V2RuntimeCapabilityResponse: Decodable, Hashable {
    let connectorId: V2ConnectorID
    let capabilitySet: V2RuntimeCapabilitySnapshot
    let serverTime: String
}
