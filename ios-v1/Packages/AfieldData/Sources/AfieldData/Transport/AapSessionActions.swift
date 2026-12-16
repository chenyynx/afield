import Foundation
import MeshCall
import AfieldClientCore

/// Package-level write adapter for one AAP session.
///
/// `delete` mirrors the upstream v3 client surface (`web-v3/lib/aap/web-client.ts:341-342`,
/// `ios-v3/.../AppModel.swift:861-870` call `aap.v1.Sessions/delete`). The
/// connector's `MultiAgentAapHub` advertises `delete` as `not_supported` and
/// rejects the call with `unsupported_capability` ("hide it instead"), so
/// callers see that failure; an adapter that can delete a conversation makes
/// the same call succeed.
public struct AapSessionActions: Sendable {
    private let backend: any AapSessionActionsBackend

    public init(backend: any AapSessionActionsBackend) {
        self.backend = backend
    }

    public init(client: AAPSessionsClient) {
        self.init(backend: AapsClientSessionActionsBackend(client: client))
    }

    public func send(
        sessionID: String,
        slotID: String? = nil,
        clientMessageID: String = UUID().uuidString,
        parts: [AAPContentPart],
        command: AAPCommandInvocation? = nil,
        delivery: AapSendDelivery = .auto
    ) async throws -> AAPSendResult {
        try await backend.send(
            sessionID: sessionID,
            slotID: slotID,
            clientMessageID: clientMessageID,
            parts: parts,
            command: command,
            delivery: delivery
        )
    }

    public func cancelQueued(sessionID: String, queueID: String) async throws {
        try await backend.cancelQueued(sessionID: sessionID, queueID: queueID)
    }

    public func promoteQueued(
        sessionID: String,
        queueID: String,
        mode: AapPromoteMode
    ) async throws -> AAPSendResult {
        try await backend.promoteQueued(sessionID: sessionID, queueID: queueID, mode: mode)
    }

    /// Interrupt the active turn; pass `slotID` to stop one SubAgent task only.
    public func interrupt(sessionID: String, slotID: String? = nil) async throws {
        try await backend.interrupt(sessionID: sessionID, slotID: slotID)
    }

    public func setSelections(
        sessionID: String,
        values: [String: JSONValue]
    ) async throws -> [AAPSelection] {
        try await backend.setSelections(sessionID: sessionID, values: values)
    }

    public func interact(
        sessionID: String,
        interactionID: String,
        actionID: String,
        input: JSONValue? = nil
    ) async throws -> Bool {
        try await backend.interact(
            sessionID: sessionID,
            interactionID: interactionID,
            actionID: actionID,
            input: input
        )
    }

    /// Respond to a notice interaction using the v2 UI payload shape, converting
    /// it to what AAP `interact` expects before sending.
    public func respond(
        sessionID: String,
        interaction: AapInteraction,
        actionID: String,
        v2Input: JSONValue? = nil
    ) async throws -> Bool {
        let input = AapInteractionInputCodec.encode(
            interaction: interaction,
            actionID: actionID,
            v2Input: v2Input
        )
        return try await interact(
            sessionID: sessionID,
            interactionID: interaction.id,
            actionID: actionID,
            input: input
        )
    }

    public func runAction(
        sessionID: String,
        actionID: String,
        input: String? = nil
    ) async throws -> JSONValue {
        try await backend.runAction(sessionID: sessionID, actionID: actionID, input: input)
    }

    public func runCommand(
        sessionID: String,
        commandID: String,
        args: String? = nil
    ) async throws -> String? {
        try await backend.runCommand(sessionID: sessionID, commandID: commandID, args: args)
    }

    public func fork(
        sessionID: String,
        uptoTurnID: String? = nil,
        title: String? = nil
    ) async throws -> AAPSession {
        try await backend.fork(sessionID: sessionID, uptoTurnID: uptoTurnID, title: title)
    }

    /// Rewind to just after `afterTurnID`; `nil` clears every turn.
    public func rewind(
        sessionID: String,
        afterTurnID: String?,
        mode: AapRewindMode? = nil
    ) async throws -> String {
        try await backend.rewind(sessionID: sessionID, afterTurnID: afterTurnID, mode: mode)
    }

    public func create(
        clientRequestID: String = UUID().uuidString,
        agent: String? = nil,
        cwd: String? = nil,
        title: String? = nil,
        selections: [String: JSONValue]? = nil,
        initialSendParts: [AAPContentPart]? = nil,
        initialClientMsgID: String? = nil
    ) async throws -> AAPCreateSessionResponse {
        try await backend.create(
            clientRequestID: clientRequestID,
            agent: agent,
            cwd: cwd,
            title: title,
            selections: selections,
            initialSendParts: initialSendParts,
            initialClientMsgID: initialClientMsgID
        )
    }

    public func rename(sessionID: String, title: String) async throws -> AAPSession {
        try await backend.rename(sessionID: sessionID, title: title)
    }

    public func delete(sessionID: String) async throws {
        try await backend.delete(sessionID: sessionID)
    }
}
