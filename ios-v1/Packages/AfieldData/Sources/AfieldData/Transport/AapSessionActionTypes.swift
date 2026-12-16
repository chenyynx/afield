import Foundation
import MeshCall
import AfieldClientCore

// Typed write-side transport for AAP v0.1 sessions. The protocol isolates the
// frozen UI / data layers from MeshCall so action forwarding and payload
// conversion are testable without a live tunnel.

public enum AapSendDelivery: String, Codable, Sendable, Hashable {
    case auto
    case steer
    case queue
}

public enum AapPromoteMode: String, Codable, Sendable, Hashable {
    case steer
    case interruptAndSend = "interrupt_and_send"
}

public enum AapRewindMode: String, Codable, Sendable, Hashable {
    case conversation
    case files
    case both
}

/// Backend surface for `AapSessionActions`. Every method maps 1:1 to an
/// official `aap.v1.Sessions` write RPC; implementations forward verbatim and
/// fakes can record the exact arguments.
public protocol AapSessionActionsBackend: Sendable {
    func send(
        sessionID: String,
        slotID: String?,
        clientMessageID: String,
        parts: [AAPContentPart],
        command: AAPCommandInvocation?,
        delivery: AapSendDelivery
    ) async throws -> AAPSendResult

    func cancelQueued(sessionID: String, queueID: String) async throws

    func promoteQueued(
        sessionID: String,
        queueID: String,
        mode: AapPromoteMode
    ) async throws -> AAPSendResult

    func interrupt(sessionID: String, slotID: String?) async throws

    func setSelections(
        sessionID: String,
        values: [String: JSONValue]
    ) async throws -> [AAPSelection]

    func interact(
        sessionID: String,
        interactionID: String,
        actionID: String,
        input: JSONValue?
    ) async throws -> Bool

    func runAction(
        sessionID: String,
        actionID: String,
        input: String?
    ) async throws -> JSONValue

    func runCommand(
        sessionID: String,
        commandID: String,
        args: String?
    ) async throws -> String?

    func fork(
        sessionID: String,
        uptoTurnID: String?,
        title: String?
    ) async throws -> AAPSession

    func rewind(
        sessionID: String,
        afterTurnID: String?,
        mode: AapRewindMode?
    ) async throws -> String

    func create(
        clientRequestID: String,
        agent: String?,
        cwd: String?,
        title: String?,
        selections: [String: JSONValue]?,
        initialSendParts: [AAPContentPart]?,
        initialClientMsgID: String?
    ) async throws -> AAPCreateSessionResponse

    func rename(sessionID: String, title: String) async throws -> AAPSession

    func delete(sessionID: String) async throws
}

/// Production backend over the typed `aap.v1.Sessions` MeshCall client.
public struct AapsClientSessionActionsBackend: AapSessionActionsBackend {
    private let client: AAPSessionsClient

    public init(client: AAPSessionsClient) {
        self.client = client
    }

    public func send(
        sessionID: String,
        slotID: String?,
        clientMessageID: String,
        parts: [AAPContentPart],
        command: AAPCommandInvocation?,
        delivery: AapSendDelivery
    ) async throws -> AAPSendResult {
        try await client.send(
            sessionID: sessionID,
            slotID: slotID,
            clientMsgID: clientMessageID,
            parts: parts,
            command: command,
            delivery: delivery.rawValue
        )
    }

    public func cancelQueued(sessionID: String, queueID: String) async throws {
        try await client.cancelQueued(sessionID: sessionID, queueID: queueID)
    }

    public func promoteQueued(
        sessionID: String,
        queueID: String,
        mode: AapPromoteMode
    ) async throws -> AAPSendResult {
        try await client.promoteQueued(sessionID: sessionID, queueID: queueID, mode: mode.rawValue)
    }

    public func interrupt(sessionID: String, slotID: String?) async throws {
        try await client.interrupt(sessionID: sessionID, slotID: slotID)
    }

    public func setSelections(
        sessionID: String,
        values: [String: JSONValue]
    ) async throws -> [AAPSelection] {
        try await client.setSelections(sessionID: sessionID, values: values.mapValues(\.meshValue))
    }

    public func interact(
        sessionID: String,
        interactionID: String,
        actionID: String,
        input: JSONValue?
    ) async throws -> Bool {
        try await client.interact(
            sessionID: sessionID,
            interactionID: interactionID,
            actionID: actionID,
            input: input?.meshValue
        )
    }

    public func runAction(
        sessionID: String,
        actionID: String,
        input: String?
    ) async throws -> JSONValue {
        JSONValue(mesh: try await client.runAction(sessionID: sessionID, actionID: actionID, input: input))
    }

    public func runCommand(
        sessionID: String,
        commandID: String,
        args: String?
    ) async throws -> String? {
        try await client.runCommand(sessionID: sessionID, commandID: commandID, args: args)
    }

    public func fork(
        sessionID: String,
        uptoTurnID: String?,
        title: String?
    ) async throws -> AAPSession {
        try await client.fork(sessionID: sessionID, uptoTurnID: uptoTurnID, title: title)
    }

    public func rewind(
        sessionID: String,
        afterTurnID: String?,
        mode: AapRewindMode?
    ) async throws -> String {
        try await client.rewind(
            sessionID: sessionID,
            afterTurnID: afterTurnID,
            mode: mode?.rawValue
        )
    }

    public func create(
        clientRequestID: String,
        agent: String?,
        cwd: String?,
        title: String?,
        selections: [String: JSONValue]?,
        initialSendParts: [AAPContentPart]?,
        initialClientMsgID: String?
    ) async throws -> AAPCreateSessionResponse {
        try await client.create(
            clientRequestID: clientRequestID,
            agent: agent,
            cwd: cwd,
            title: title,
            selections: selections?.mapValues(\.meshValue),
            initialSendParts: initialSendParts,
            initialClientMsgID: initialClientMsgID
        )
    }

    public func rename(sessionID: String, title: String) async throws -> AAPSession {
        try await client.rename(sessionID: sessionID, title: title)
    }

    public func delete(sessionID: String) async throws {
        try await client.delete(sessionID: sessionID)
    }
}

public extension DeviceTunnelPool {
    /// Typed AAP session write actions bound to one paired device's tunnel.
    func aapSessionActions(for deviceID: String) async throws -> AapSessionActions {
        let client = try await aapSessions(for: deviceID)
        return AapSessionActions(backend: AapsClientSessionActionsBackend(client: client))
    }
}
