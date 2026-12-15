import Foundation
import AfieldData

nonisolated struct V2RuntimeNoticeSnapshot: Decodable, Hashable {
    let notices: [V2RuntimeNotice]
    let serverTime: String?
}

nonisolated struct V2RuntimeNoticeRespondRequest: Encodable, Hashable {
    let actionId: String
    let input: JSONValue?
}
