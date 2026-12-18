import AfieldData
import Foundation
import Testing
@testable import AfieldAppCore

@Suite struct QuestionCardTests {
    private static func decodeNotice(uiSchema: [String: Any]) throws -> V2RuntimeNotice {
        let payload: [String: Any] = [
            "noticeId": "notice_1",
            "type": "interaction",
            "sessionId": "session-1",
            "source": ["timelineItemId": "tool-q"],
            "title": "Claude has questions",
            "severity": "info",
            "status": "open",
            "interactionType": "input_request",
            "responseRequired": true,
            "actions": [
                [
                    "actionId": "submit",
                    "label": "Answer",
                    "input": ["required": true, "uiSchema": uiSchema],
                ],
                [
                    "actionId": "decline",
                    "label": "Skip",
                    "input": ["required": false],
                ],
            ],
            "context": [:],
            "metadata": [:],
            "revision": 1,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return try JSONDecoder().decode(V2RuntimeNotice.self, from: data)
    }

    @Test func noticeInputFormParsesRequiredSecretAndPayload() throws {
        let notice = try Self.decodeNotice(uiSchema: [
            "component": "inputRequest",
            "version": 1,
            "allowSkip": true,
            "questions": [
                [
                    "id": "q0",
                    "prompt": "Pick",
                    "header": "Header",
                    "multiple": false,
                    "allowCustom": true,
                    "required": true,
                    "options": [
                        ["id": "a", "label": "A"],
                        ["id": "b", "label": "B"],
                    ],
                ],
                [
                    "id": "q1",
                    "prompt": "Note",
                    "multiple": false,
                    "allowCustom": true,
                    "required": false,
                    "secret": true,
                    "options": [],
                ],
            ],
        ])
        let form = try #require(NoticeInputForm(notice))
        #expect(form.allowSkip)
        #expect(form.questions.count == 2)
        #expect(form.questions[0].required)
        #expect(!form.questions[0].secret)
        #expect(form.questions[0].options.map(\.id) == ["a", "b"])
        #expect(!form.questions[1].required)
        #expect(form.questions[1].secret)

        // Required question unanswered: invalid even when the optional one has text.
        #expect(form.payload(choices: [:], custom: ["q1": "token"]) == nil)

        let both = try #require(
            form.payload(choices: ["q0": ["b"]], custom: ["q1": "token"])
        )
        #expect(both["answers"]?["q0"]?["optionIds"]?.arrayValue?.compactMap(\.stringValue) == ["b"])
        #expect(both["answers"]?["q1"]?["customText"]?.stringValue == "token")

        // An optional blank question is omitted rather than forcing an answer.
        let optionalBlank = try #require(form.payload(choices: ["q0": ["a"]], custom: [:]))
        #expect(optionalBlank["answers"]?["q0"]?["optionIds"]?.arrayValue?.compactMap(\.stringValue) == ["a"])
        #expect(optionalBlank["answers"]?["q1"] == nil)

        // Skipped required question is omitted when the other answers.
        let skipped = try #require(
            form.payload(choices: [:], custom: ["q1": "x"], skipped: ["q0"])
        )
        #expect(skipped["answers"]?["q0"] == nil)
        #expect(skipped["answers"]?["q1"]?["customText"]?.stringValue == "x")
    }

    @Test func questionAnsweredModelReadsAnswersSkippedAndDeclined() throws {
        let answered = try TestFixtures.item(
            "q-answered",
            type: "tool",
            order: 1,
            content: [
                "toolName": "AskUserQuestion",
                "questions": [["question": "Pick?"], ["question": "Skip?"]],
                "answers": ["Pick?": "B"],
            ]
        )
        let model = try #require(QuestionAnsweredModel(item: answered))
        #expect(model.pairs.map(\.question) == ["Pick?", "Skip?"])
        #expect(model.pairs[0].answer == "B")
        #expect(model.pairs[1].answer == nil)
        #expect(!model.isDeclined)

        // The nested output shape (adapter tool output before flattening) works too.
        let nested = try TestFixtures.item(
            "q-nested",
            type: "tool",
            order: 2,
            content: [
                "toolName": "AskUserQuestion",
                "output": [
                    "questions": [["question": "Pick?"]],
                    "answers": ["Pick?": ["A", "B"]],
                ],
            ]
        )
        let nestedModel = try #require(QuestionAnsweredModel(item: nested))
        #expect(nestedModel.pairs.first?.answer == "A, B")

        let declined = try TestFixtures.item(
            "q-declined",
            type: "tool",
            order: 3,
            content: [
                "toolName": "AskUserQuestion",
                "questions": [["question": "Pick?"]],
                "declined": true,
            ]
        )
        let declinedModel = try #require(QuestionAnsweredModel(item: declined))
        #expect(declinedModel.isDeclined)
        #expect(declinedModel.pairs.count == 1)
        #expect(declinedModel.pairs[0].answer == nil)

        // Pending / unanswered rows stay hidden (the dock owns the live card).
        let pending = try TestFixtures.item(
            "q-pending",
            type: "tool",
            order: 4,
            content: [
                "toolName": "AskUserQuestion",
                "questions": [["question": "Pick?"]],
            ]
        )
        #expect(QuestionAnsweredModel(item: pending) == nil)
    }
}
