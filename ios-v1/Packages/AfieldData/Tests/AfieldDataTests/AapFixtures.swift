import Foundation
import Testing
@testable import AfieldData

enum AapFixtures {
    static let directory: URL = {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/AAP", isDirectory: true)
    }()

    static func data(_ name: String) throws -> Data {
        try Data(contentsOf: directory.appendingPathComponent(name))
    }

    static func decode<T: Decodable>(_ type: T.Type, from name: String) throws -> T {
        try JSONDecoder().decode(type, from: data(name))
    }

    static func snapshot(_ name: String) throws -> AapSnapshot {
        try decode(AapSnapshot.self, from: name)
    }

    static func decodeJSON<T: Decodable>(_ type: T.Type, from json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    static let deviceID = "8f9b5674-c776-4525-92a6-661d44670510"
    static let serverTime = "2026-12-15T00:00:00.000Z"

    static let context = AapMappingContext(
        deviceID: deviceID,
        projectID: "proj-test",
        connectorStatus: .online,
        serverTime: serverTime
    )
}
