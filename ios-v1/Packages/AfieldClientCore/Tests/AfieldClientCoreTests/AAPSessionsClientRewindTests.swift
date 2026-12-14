import Foundation
import MeshCall
import Testing
@testable import AfieldClientCore

private final class RecordingMeshCallRPC: MeshCallRPC, @unchecked Sendable {
    struct RecordedCall: Sendable {
        let service: String
        let method: String
        let request: JSONValue
        let options: CallOptions
    }

    private let lock = NSLock()
    private var calls: [RecordedCall] = []
    private let response: JSONValue

    init(response: JSONValue) {
        self.response = response
    }

    var recordedCalls: [RecordedCall] {
        lock.withLock { calls }
    }

    func unary<Request: Encodable & Sendable, Response: Decodable & Sendable>(
        _ service: String,
        _ method: String,
        _ request: Request,
        as: Response.Type,
        options: CallOptions
    ) async throws -> Response {
        let encoded = try JSONValue(encoding: request)
        lock.withLock {
            calls.append(RecordedCall(service: service, method: method, request: encoded, options: options))
        }
        return try response.decode(as: Response.self)
    }

    func serverStream<Request: Encodable & Sendable, Item: Decodable & Sendable>(
        _ service: String,
        _ method: String,
        _ request: Request,
        of: Item.Type,
        options: CallOptions
    ) async throws -> ServerStream<Item> {
        throw MeshCallError(.internal, "serverStream is not used by these tests")
    }

    func clientStream<Request: Encodable & Sendable, Items: AsyncSequence & Sendable, Response: Decodable & Sendable>(
        _ service: String,
        _ method: String,
        _ request: Request,
        items: Items,
        as: Response.Type,
        options: CallOptions
    ) async throws -> Response where Items.Element: Encodable & Sendable {
        throw MeshCallError(.internal, "clientStream is not used by these tests")
    }

    func duplex<Request: Encodable & Sendable, Input: Encodable & Sendable, Output: Decodable & Sendable>(
        _ service: String,
        _ method: String,
        _ request: Request,
        input: Input.Type,
        output: Output.Type,
        options: DuplexCallOptions
    ) async throws -> DuplexCall<Input, Output> {
        throw MeshCallError(.internal, "duplex is not used by these tests")
    }

    func withCallOptions(_ options: CallOptions) -> any MeshCallRPC {
        self
    }
}

@Suite("AAPSessionsClient rewind")
struct AAPSessionsClientRewindTests {
    @Test("rewind encodes an explicit null after_turn_id and returns the epoch")
    func rewindEncodesNullAfterTurnID() async throws {
        let rpc = RecordingMeshCallRPC(response: .object(["epoch": .string("ep_x")]))
        let client = AAPSessionsClient(rpc)

        let epoch = try await client.rewind(sessionID: "session-1", afterTurnID: nil, mode: "conversation")

        #expect(epoch == "ep_x")
        let call = try #require(rpc.recordedCalls.first)
        #expect(call.service == "aap.v1.Sessions")
        #expect(call.method == "rewind")
        let request = try #require(call.request.objectValue)
        #expect(request["session_id"] == .string("session-1"))
        #expect(request.keys.contains("after_turn_id"))
        #expect(request["after_turn_id"] == .null)
        #expect(request["mode"] == .string("conversation"))
        #expect(call.options.idempotent == false)
    }

    @Test("rewind forwards a turn id and omits an absent mode")
    func rewindEncodesTurnIDAndOmitsNilMode() async throws {
        let rpc = RecordingMeshCallRPC(response: .object(["epoch": .string("ep_y")]))
        let client = AAPSessionsClient(rpc)

        let epoch = try await client.rewind(sessionID: "session-2", afterTurnID: "turn-7")

        #expect(epoch == "ep_y")
        let call = try #require(rpc.recordedCalls.first)
        let request = try #require(call.request.objectValue)
        #expect(request["session_id"] == .string("session-2"))
        #expect(request["after_turn_id"] == .string("turn-7"))
        #expect(request["mode"] == nil)
    }
}
