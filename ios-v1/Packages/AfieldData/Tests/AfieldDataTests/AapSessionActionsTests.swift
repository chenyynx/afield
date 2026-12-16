import Foundation
import MeshCall
import AfieldClientCore
import Testing
@testable import AfieldData

private func decodeJSON<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder().decode(type, from: Data(json.utf8))
}

private struct BackendResults: Sendable {
    let send: AAPSendResult
    let promote: AAPSendResult
    let selections: [AAPSelection]
    let interact: Bool
    let runAction: JSONValue
    let runCommand: String?
    let fork: AAPSession
    let rewind: String
    let create: AAPCreateSessionResponse
    let rename: AAPSession

    static func standard() throws -> BackendResults {
        BackendResults(
            send: try decodeJSON(
                AAPSendResult.self,
                #"{"outcome":"started","turn_id":"turn-1"}"#
            ),
            promote: try decodeJSON(
                AAPSendResult.self,
                #"{"outcome":"steered","turn_id":"turn-2"}"#
            ),
            selections: try decodeJSON(
                [AAPSelection].self,
                #"[{"id":"model","kind":"single","role":"model","label":"Model","value":"claude-opus"}]"#
            ),
            interact: true,
            runAction: .object(["ok": .bool(true)]),
            runCommand: "command accepted",
            fork: try decodeJSON(
                AAPSession.self,
                """
                {
                  "id": "s-fork",
                  "agent": {"id": "claude", "title": "Claude Code"},
                  "title": "Forked",
                  "status": "idle",
                  "created_at": "2026-12-15T00:00:00.000Z",
                  "updated_at": "2026-12-15T00:00:00.000Z"
                }
                """
            ),
            rewind: "ep_rewound",
            create: try decodeJSON(
                AAPCreateSessionResponse.self,
                """
                {
                  "session": {
                    "id": "s-created",
                    "agent": {"id": "claude", "title": "Claude Code"},
                    "title": "New",
                    "status": "idle",
                    "created_at": "2026-12-15T00:00:00.000Z",
                    "updated_at": "2026-12-15T00:00:00.000Z"
                  },
                  "send_result": {"outcome": "started", "turn_id": "turn-created"}
                }
                """
            ),
            rename: try decodeJSON(
                AAPSession.self,
                """
                {
                  "id": "s1",
                  "agent": {"id": "claude", "title": "Claude Code"},
                  "title": "Renamed",
                  "status": "idle",
                  "created_at": "2026-12-15T00:00:00.000Z",
                  "updated_at": "2026-12-15T00:00:00.000Z"
                }
                """
            )
        )
    }
}

private actor FakeSessionActionsBackend: AapSessionActionsBackend {
    enum Call: Sendable, Equatable {
        case send(
            sessionID: String,
            slotID: String?,
            clientMessageID: String,
            parts: [AAPContentPart],
            command: AAPCommandInvocation?,
            delivery: AapSendDelivery
        )
        case cancelQueued(sessionID: String, queueID: String)
        case promoteQueued(sessionID: String, queueID: String, mode: AapPromoteMode)
        case interrupt(sessionID: String, slotID: String?)
        case setSelections(sessionID: String, values: [String: JSONValue])
        case interact(sessionID: String, interactionID: String, actionID: String, input: JSONValue?)
        case runAction(sessionID: String, actionID: String, input: String?)
        case runCommand(sessionID: String, commandID: String, args: String?)
        case fork(sessionID: String, uptoTurnID: String?, title: String?)
        case rewind(sessionID: String, afterTurnID: String?, mode: AapRewindMode?)
        case create(
            clientRequestID: String,
            agent: String?,
            cwd: String?,
            title: String?,
            selections: [String: JSONValue]?,
            initialSendParts: [AAPContentPart]?,
            initialClientMsgID: String?
        )
        case rename(sessionID: String, title: String)
        case delete(sessionID: String)
    }

    private(set) var calls: [Call] = []
    private let results: BackendResults

    init(results: BackendResults) {
        self.results = results
    }

    func recordedCalls() -> [Call] { calls }

    func send(
        sessionID: String,
        slotID: String?,
        clientMessageID: String,
        parts: [AAPContentPart],
        command: AAPCommandInvocation?,
        delivery: AapSendDelivery
    ) async throws -> AAPSendResult {
        calls.append(Call.send(
            sessionID: sessionID,
            slotID: slotID,
            clientMessageID: clientMessageID,
            parts: parts,
            command: command,
            delivery: delivery
        ))
        return results.send
    }

    func cancelQueued(sessionID: String, queueID: String) async throws {
        calls.append(Call.cancelQueued(sessionID: sessionID, queueID: queueID))
    }

    func promoteQueued(
        sessionID: String,
        queueID: String,
        mode: AapPromoteMode
    ) async throws -> AAPSendResult {
        calls.append(Call.promoteQueued(sessionID: sessionID, queueID: queueID, mode: mode))
        return results.promote
    }

    func interrupt(sessionID: String, slotID: String?) async throws {
        calls.append(Call.interrupt(sessionID: sessionID, slotID: slotID))
    }

    func setSelections(
        sessionID: String,
        values: [String: JSONValue]
    ) async throws -> [AAPSelection] {
        calls.append(Call.setSelections(sessionID: sessionID, values: values))
        return results.selections
    }

    func interact(
        sessionID: String,
        interactionID: String,
        actionID: String,
        input: JSONValue?
    ) async throws -> Bool {
        calls.append(Call.interact(
            sessionID: sessionID,
            interactionID: interactionID,
            actionID: actionID,
            input: input
        ))
        return results.interact
    }

    func runAction(
        sessionID: String,
        actionID: String,
        input: String?
    ) async throws -> JSONValue {
        calls.append(Call.runAction(sessionID: sessionID, actionID: actionID, input: input))
        return results.runAction
    }

    func runCommand(
        sessionID: String,
        commandID: String,
        args: String?
    ) async throws -> String? {
        calls.append(Call.runCommand(sessionID: sessionID, commandID: commandID, args: args))
        return results.runCommand
    }

    func fork(
        sessionID: String,
        uptoTurnID: String?,
        title: String?
    ) async throws -> AAPSession {
        calls.append(Call.fork(sessionID: sessionID, uptoTurnID: uptoTurnID, title: title))
        return results.fork
    }

    func rewind(
        sessionID: String,
        afterTurnID: String?,
        mode: AapRewindMode?
    ) async throws -> String {
        calls.append(Call.rewind(sessionID: sessionID, afterTurnID: afterTurnID, mode: mode))
        return results.rewind
    }

    func create(
        clientRequestID: String,
        agent: String?,
        cwd: String?,
        title: String?,
        selections: [String: JSONValue]?,
        initialSendParts: [AAPContentPart]?,
        initialClientMsgID: String?
    ) async throws -> AAPCreateSessionResponse {
        calls.append(Call.create(
            clientRequestID: clientRequestID,
            agent: agent,
            cwd: cwd,
            title: title,
            selections: selections,
            initialSendParts: initialSendParts,
            initialClientMsgID: initialClientMsgID
        ))
        return results.create
    }

    func rename(sessionID: String, title: String) async throws -> AAPSession {
        calls.append(Call.rename(sessionID: sessionID, title: title))
        return results.rename
    }

    func delete(sessionID: String) async throws {
        calls.append(Call.delete(sessionID: sessionID))
    }
}

@Suite("AapSessionActions")
struct AapSessionActionsTests {
    @Test("wire enums carry the AAP protocol raw values")
    func wireEnums() {
        #expect(AapSendDelivery.auto.rawValue == "auto")
        #expect(AapSendDelivery.steer.rawValue == "steer")
        #expect(AapSendDelivery.queue.rawValue == "queue")
        #expect(AapPromoteMode.steer.rawValue == "steer")
        #expect(AapPromoteMode.interruptAndSend.rawValue == "interrupt_and_send")
        #expect(AapRewindMode.conversation.rawValue == "conversation")
        #expect(AapRewindMode.files.rawValue == "files")
        #expect(AapRewindMode.both.rawValue == "both")
    }

    @Test("send and queued actions forward every argument and return backend values")
    func sendAndQueued() async throws {
        let results = try BackendResults.standard()
        let backend = FakeSessionActionsBackend(results: results)
        let actions = AapSessionActions(backend: backend)

        let parts: [AAPContentPart] = [
            .text("hello"),
            .fileRef(path: "/tmp/a.swift", label: "a.swift", startLine: 1, endLine: 2),
        ]
        let command = AAPCommandInvocation(id: "compact", name: "compact", args: "keep")
        let sendResult = try await actions.send(
            sessionID: "s1",
            slotID: "slot-1",
            clientMessageID: "cmid-1",
            parts: parts,
            command: command,
            delivery: .queue
        )
        #expect(sendResult == results.send)

        let defaultedSend = try await actions.send(
            sessionID: "s2",
            clientMessageID: "cmid-2",
            parts: [.text("default")]
        )
        #expect(defaultedSend == results.send)

        try await actions.cancelQueued(sessionID: "s1", queueID: "q-2")

        let promoteResult = try await actions.promoteQueued(
            sessionID: "s1",
            queueID: "q-3",
            mode: .interruptAndSend
        )
        #expect(promoteResult == results.promote)

        let calls = await backend.recordedCalls()
        let expected: [FakeSessionActionsBackend.Call] = [
            .send(
                sessionID: "s1",
                slotID: "slot-1",
                clientMessageID: "cmid-1",
                parts: parts,
                command: command,
                delivery: .queue
            ),
            .send(
                sessionID: "s2",
                slotID: nil,
                clientMessageID: "cmid-2",
                parts: [.text("default")],
                command: nil,
                delivery: .auto
            ),
            .cancelQueued(sessionID: "s1", queueID: "q-2"),
            .promoteQueued(sessionID: "s1", queueID: "q-3", mode: .interruptAndSend),
        ]
        #expect(calls == expected)
    }

    @Test("interrupt, selections, interaction, action and command forward exact inputs")
    func sessionControlActions() async throws {
        let results = try BackendResults.standard()
        let backend = FakeSessionActionsBackend(results: results)
        let actions = AapSessionActions(backend: backend)

        try await actions.interrupt(sessionID: "s1", slotID: "subagent-7")
        try await actions.interrupt(sessionID: "s2")
        let selections = try await actions.setSelections(
            sessionID: "s1",
            values: ["model": .string("claude-opus"), "mode": .string("plan")]
        )
        #expect(selections == results.selections)

        let interactionInput: JSONValue = .object(["answers": .object(["q0": .string("a")])])
        let resolved = try await actions.interact(
            sessionID: "s1",
            interactionID: "int-1",
            actionID: "submit",
            input: interactionInput
        )
        #expect(resolved == results.interact)

        let actionResult = try await actions.runAction(
            sessionID: "s1",
            actionID: "archive",
            input: "final"
        )
        #expect(actionResult == results.runAction)

        let notice = try await actions.runCommand(
            sessionID: "s1",
            commandID: "compact",
            args: "--keep 3"
        )
        #expect(notice == results.runCommand)

        let calls = await backend.recordedCalls()
        let expected: [FakeSessionActionsBackend.Call] = [
            .interrupt(sessionID: "s1", slotID: "subagent-7"),
            .interrupt(sessionID: "s2", slotID: nil),
            .setSelections(
                sessionID: "s1",
                values: ["model": .string("claude-opus"), "mode": .string("plan")]
            ),
            .interact(
                sessionID: "s1",
                interactionID: "int-1",
                actionID: "submit",
                input: interactionInput
            ),
            .runAction(sessionID: "s1", actionID: "archive", input: "final"),
            .runCommand(sessionID: "s1", commandID: "compact", args: "--keep 3"),
        ]
        #expect(calls == expected)
    }

    @Test("fork, rewind, create and rename forward optional fields and return values")
    func sessionLifecycleActions() async throws {
        let results = try BackendResults.standard()
        let backend = FakeSessionActionsBackend(results: results)
        let actions = AapSessionActions(backend: backend)

        let forked = try await actions.fork(sessionID: "s1", uptoTurnID: "turn-2", title: "Branch")
        #expect(forked == results.fork)

        let rewound = try await actions.rewind(sessionID: "s1", afterTurnID: "turn-1", mode: .files)
        #expect(rewound == results.rewind)
        let cleared = try await actions.rewind(sessionID: "s1", afterTurnID: nil, mode: nil)
        #expect(cleared == results.rewind)

        let created = try await actions.create(
            clientRequestID: "req-1",
            agent: "claude",
            cwd: "/tmp/project",
            title: "New",
            selections: ["model": .string("m1")],
            initialSendParts: [.text("start")],
            initialClientMsgID: "cmid-initial"
        )
        #expect(created == results.create)

        let renamed = try await actions.rename(sessionID: "s1", title: "Renamed")
        #expect(renamed == results.rename)

        // Upstream v3's client surface calls `aap.v1.Sessions/delete`
        // (`web-v3/lib/aap/web-client.ts:341-342`); the action forwards it.
        try await actions.delete(sessionID: "s1")

        let calls = await backend.recordedCalls()
        let expected: [FakeSessionActionsBackend.Call] = [
            .fork(sessionID: "s1", uptoTurnID: "turn-2", title: "Branch"),
            .rewind(sessionID: "s1", afterTurnID: "turn-1", mode: .files),
            .rewind(sessionID: "s1", afterTurnID: nil, mode: nil),
            .create(
                clientRequestID: "req-1",
                agent: "claude",
                cwd: "/tmp/project",
                title: "New",
                selections: ["model": .string("m1")],
                initialSendParts: [.text("start")],
                initialClientMsgID: "cmid-initial"
            ),
            .rename(sessionID: "s1", title: "Renamed"),
            .delete(sessionID: "s1"),
        ]
        #expect(calls == expected)
    }

    @Test("respond converts the v2 payload through the codec and forwards the interaction id")
    func respondUsesCodec() async throws {
        let results = try BackendResults.standard()
        let backend = FakeSessionActionsBackend(results: results)
        let actions = AapSessionActions(backend: backend)
        let interaction = try decodeJSON(
            AapInteraction.self,
            """
            {
              "id": "int_plan",
              "role": "plan_approval",
              "blocking": true,
              "title": "Plan",
              "actions": [
                {"id": "approve", "kind": "button", "label": "Approve"},
                {"id": "revise", "kind": "text_input", "label": "Keep planning", "submit_label": "Send"}
              ],
              "created_at": "2026-12-15T00:00:00.000Z"
            }
            """
        )

        let resolved = try await actions.respond(
            sessionID: "s1",
            interaction: interaction,
            actionID: "revise",
            v2Input: .object(["text": .string("change the tests")])
        )
        #expect(resolved == results.interact)

        let approved = try await actions.respond(
            sessionID: "s1",
            interaction: interaction,
            actionID: "approve",
            v2Input: nil
        )
        #expect(approved == results.interact)

        let calls = await backend.recordedCalls()
        let expected: [FakeSessionActionsBackend.Call] = [
            .interact(
                sessionID: "s1",
                interactionID: "int_plan",
                actionID: "revise",
                input: .string("change the tests")
            ),
            .interact(
                sessionID: "s1",
                interactionID: "int_plan",
                actionID: "approve",
                input: nil
            ),
        ]
        #expect(calls == expected)
    }
}

@Suite("AapInteractionInputCodec")
struct AapInteractionInputCodecTests {
    private static let questionInteractionJSON = """
    {
      "id": "int_question",
      "role": "question",
      "blocking": true,
      "title": "Questions",
      "actions": [
        {
          "id": "submit",
          "kind": "form",
          "label": "Answer",
          "fields": [
            {
              "id": "q0",
              "label": "Choice",
              "input": {
                "type": "single_select",
                "options": [{"value": "a", "label": "A"}, {"value": "b", "label": "B"}],
                "allow_custom": true
              }
            },
            {
              "id": "q1",
              "label": "Many",
              "input": {
                "type": "multi_select",
                "options": [{"value": "x", "label": "X"}, {"value": "y", "label": "Y"}],
                "allow_custom": true
              }
            },
            {"id": "q2", "label": "Note", "input": {"type": "text"}},
            {
              "id": "q3",
              "label": "Skip me",
              "input": {"type": "single_select", "options": [{"value": "c", "label": "C"}]}
            }
          ]
        },
        {"id": "decline", "kind": "button", "label": "Skip"}
      ],
      "created_at": "2026-12-15T00:00:00.000Z"
    }
    """

    private static let planInteractionJSON = """
    {
      "id": "int_plan",
      "role": "plan_approval",
      "blocking": true,
      "title": "Plan",
      "actions": [
        {"id": "approve", "kind": "button", "label": "Approve"},
        {"id": "revise", "kind": "text_input", "label": "Keep planning"}
      ],
      "created_at": "2026-12-15T00:00:00.000Z"
    }
    """

    private static let genericFormInteractionJSON = """
    {
      "id": "int_form",
      "role": "permission",
      "blocking": true,
      "title": "Configure",
      "actions": [
        {
          "id": "apply",
          "kind": "form",
          "label": "Apply",
          "fields": [
            {"id": "name", "label": "Name", "input": {"type": "text"}},
            {
              "id": "env",
              "label": "Env",
              "input": {
                "type": "multi_select",
                "options": [{"value": "dev", "label": "Dev"}, {"value": "prod", "label": "Prod"}]
              }
            }
          ]
        },
        {"id": "cancel", "kind": "button", "label": "Cancel"}
      ],
      "created_at": "2026-12-15T00:00:00.000Z"
    }
    """

    private static let externalActionInteractionJSON = """
    {
      "id": "int_external",
      "role": "external_action",
      "blocking": true,
      "title": "Authorize",
      "actions": [
        {
          "id": "accept",
          "kind": "open_url",
          "label": "Open",
          "url": "https://example.test/auth",
          "confirm_label": "Done"
        },
        {"id": "decline", "kind": "button", "label": "Cancel"}
      ],
      "created_at": "2026-12-15T00:00:00.000Z"
    }
    """

    @Test("question answers map to flat AAP values and skipped fields stay omitted")
    func questionAnswers() throws {
        let interaction = try decodeJSON(AapInteraction.self, Self.questionInteractionJSON)
        let converted = AapInteractionInputCodec.encode(
            interaction: interaction,
            actionID: "submit",
            v2Input: .object([
                "answers": .object([
                    "q0": .object(["optionIds": .array([.string("b")])]),
                    "q1": .object([
                        "optionIds": .array([.string("x"), .string("y")]),
                        "customText": .string("extra"),
                    ]),
                    "q2": .object(["optionIds": .array([]), "customText": .string("note")]),
                ]),
            ])
        )
        #expect(converted == .object([
            "q0": .string("b"),
            "q1": .array([.string("x"), .string("y"), .string("extra")]),
            "q2": .string("note"),
        ]))
    }

    @Test("question single selects prefer custom text and custom-only multi selects become arrays")
    func questionCustomText() throws {
        let interaction = try decodeJSON(AapInteraction.self, Self.questionInteractionJSON)
        let converted = AapInteractionInputCodec.encode(
            interaction: interaction,
            actionID: "submit",
            v2Input: .object([
                "answers": .object([
                    "q0": .object([
                        "optionIds": .array([.string("a")]),
                        "customText": .string("  my answer  "),
                    ]),
                    "q1": .object(["customText": .string("only custom")]),
                    "q3": .object(["optionIds": .array([]), "customText": .string("   ")]),
                ]),
            ])
        )
        #expect(converted == .object([
            "q0": .string("my answer"),
            "q1": .array([.string("only custom")]),
        ]))
    }

    @Test("direct field maps are accepted and unknown values are preserved")
    func directQuestionFieldMap() throws {
        let interaction = try decodeJSON(AapInteraction.self, Self.questionInteractionJSON)
        let converted = AapInteractionInputCodec.encode(
            interaction: interaction,
            actionID: "submit",
            v2Input: .object([
                "q0": .object(["optionIds": .array([.string("a"), .string("b")])]),
                "q1": .array([.string("x")]),
                "q2": .string("already flat"),
                "q3": .object(["optionIds": .array([.string("c")])]),
                "unknownField": .object(["keep": .bool(true)]),
            ])
        )
        #expect(converted == .object([
            "q0": .string("a"),
            "q1": .array([.string("x")]),
            "q2": .string("already flat"),
            "q3": .string("c"),
            "unknownField": .object(["keep": .bool(true)]),
        ]))
    }

    @Test("text_input accepts field objects and raw strings without trimming")
    func textInput() throws {
        let interaction = try decodeJSON(AapInteraction.self, Self.planInteractionJSON)
        #expect(AapInteractionInputCodec.encode(
            interaction: interaction,
            actionID: "revise",
            v2Input: .object(["text": .string("  split step 2  ")])
        ) == .string("  split step 2  "))
        #expect(AapInteractionInputCodec.encode(
            interaction: interaction,
            actionID: "revise",
            v2Input: .string("raw text")
        ) == .string("raw text"))
        #expect(AapInteractionInputCodec.encode(
            interaction: interaction,
            actionID: "approve",
            v2Input: nil
        ) == nil)
    }

    @Test("non-question generic forms pass field-id payloads through unchanged")
    func genericFormPassThrough() throws {
        let interaction = try decodeJSON(AapInteraction.self, Self.genericFormInteractionJSON)
        let payload: JSONValue = .object([
            "name": .string("worker"),
            "env": .array([.string("dev"), .string("prod")]),
        ])
        #expect(AapInteractionInputCodec.encode(
            interaction: interaction,
            actionID: "apply",
            v2Input: payload
        ) == payload)
    }

    @Test("forms with fields present convert answers wrappers outside the question role")
    func answersWrapperOnNonQuestionRole() throws {
        let interaction = try decodeJSON(AapInteraction.self, Self.genericFormInteractionJSON)
        let converted = AapInteractionInputCodec.encode(
            interaction: interaction,
            actionID: "apply",
            v2Input: .object([
                "answers": .object([
                    "name": .object(["optionIds": .array([]), "customText": .string("worker")]),
                    "env": .object([
                        "optionIds": .array([.string("dev"), .string("prod")]),
                        "customText": .string("qa"),
                    ]),
                ]),
            ])
        )
        #expect(converted == .object([
            "name": .string("worker"),
            "env": .array([.string("dev"), .string("prod"), .string("qa")]),
        ]))
    }

    @Test("button and open_url actions ignore input")
    func buttonAndOpenURL() throws {
        let interaction = try decodeJSON(AapInteraction.self, Self.externalActionInteractionJSON)
        #expect(AapInteractionInputCodec.encode(
            interaction: interaction,
            actionID: "accept",
            v2Input: .object(["anything": .string("ignored")])
        ) == nil)
        #expect(AapInteractionInputCodec.encode(
            interaction: interaction,
            actionID: "decline",
            v2Input: .object(["anything": .bool(true)])
        ) == nil)
        #expect(AapInteractionInputCodec.encode(
            interaction: interaction,
            actionID: "decline",
            v2Input: nil
        ) == nil)
    }

    @Test("encodeForInteract without the interaction flattens answers without a schema")
    func interactWithoutInteraction() throws {
        let interaction = try decodeJSON(AapInteraction.self, Self.questionInteractionJSON)
        let payload: JSONValue = .object([
            "answers": .object([
                "q0": .object(["optionIds": .array([.string("b")])]),
                "q1": .object([
                    "optionIds": .array([.string("x"), .string("y")]),
                    "customText": .string("extra"),
                ]),
                "q2": .object(["optionIds": .array([]), "customText": .string("  note  ")]),
                "q3": .object(["optionIds": .array([]), "customText": .string("   ")]),
            ]),
        ])
        // With the interaction the schema decides the shape.
        let withSchema = AapInteractionInputCodec.encodeForInteract(
            interaction: interaction,
            actionID: "submit",
            v2Input: payload
        )
        #expect(withSchema == AapInteractionInputCodec.encode(
            interaction: interaction,
            actionID: "submit",
            v2Input: payload
        ))
        #expect(withSchema == .object([
            "q0": .string("b"),
            "q1": .array([.string("x"), .string("y"), .string("extra")]),
            "q2": .string("note"),
        ]))
        // Without it (a notice the local snapshot has moved past) the same
        // answers still flatten: one selection → string, several → array,
        // custom text → string, empty/skipped → omitted.
        let withoutSchema = AapInteractionInputCodec.encodeForInteract(
            interaction: nil,
            actionID: "submit",
            v2Input: payload
        )
        #expect(withoutSchema == .object([
            "q0": .string("b"),
            "q1": .array([.string("x"), .string("y"), .string("extra")]),
            "q2": .string("note"),
        ]))
    }

    @Test("encodeForInteract without the interaction leaves other payloads untouched")
    func interactWithoutInteractionPassthrough() throws {
        #expect(AapInteractionInputCodec.encodeForInteract(interaction: nil, actionID: "approve", v2Input: nil) == nil)
        #expect(AapInteractionInputCodec.encodeForInteract(interaction: nil, actionID: "approve", v2Input: .null) == nil)
        // A generic form payload is already keyed by field id: unchanged.
        let form: JSONValue = .object(["field": .string("value"), "flag": .bool(true)])
        #expect(AapInteractionInputCodec.encodeForInteract(interaction: nil, actionID: "submit", v2Input: form) == form)
        // A text input object is not the question `answers` wrapper: unchanged.
        let text: JSONValue = .object(["text": .string("hello")])
        #expect(AapInteractionInputCodec.encodeForInteract(interaction: nil, actionID: "revise", v2Input: text) == text)
        let raw: JSONValue = .string("hello")
        #expect(AapInteractionInputCodec.encodeForInteract(interaction: nil, actionID: "revise", v2Input: raw) == raw)
        // Non-answer keys next to `answers` are carried through, other values
        // in `answers` pass unchanged.
        let mixed: JSONValue = .object([
            "comment": .string("note"),
            "answers": .object([
                "q0": .object(["optionIds": .array([.string("a")])]),
                "q1": .string("already flat"),
            ]),
        ])
        #expect(AapInteractionInputCodec.encodeForInteract(interaction: nil, actionID: "submit", v2Input: mixed) == .object([
            "comment": .string("note"),
            "q0": .string("a"),
            "q1": .string("already flat"),
        ]))
    }
}
