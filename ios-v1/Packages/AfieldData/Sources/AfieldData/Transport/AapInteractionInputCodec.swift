import Foundation
import MeshCall
import AfieldClientCore

/// Converts the v2 notice form payloads produced by the frozen app UI back into
/// the input shapes AAP adapters expect on `aap.v1.Sessions/interact`.
///
/// The snapshot mapper preserves the raw `AapInteraction` inside
/// `V2RuntimeNotice.raw`; callers pass that interaction, the tapped `actionID`,
/// and the v2 payload.
public enum AapInteractionInputCodec {
    /// The payload an `interact` call sends, with or without the interaction
    /// still in the bridge state.
    ///
    /// Upstream v3 sends `interact(interaction_id, action_id, input)` and lets
    /// the server gate the answer atomically (`interaction_closed`); the client
    /// never refuses a tap because its local snapshot has moved on
    /// (`web-v3/lib/aap/web-client.ts:455-462`,
    /// `next-architecture-proposal.md:97`). When the bridge still holds the
    /// interaction the schema-driven `encode` is used; when it does not, the
    /// v2 `answers` wrapper is still flattened without the field schema so the
    /// values reach AAP in the shape adapters read.
    public static func encodeForInteract(
        interaction: AapInteraction?,
        actionID: String,
        v2Input: JSONValue?
    ) -> JSONValue? {
        if let interaction {
            return encode(interaction: interaction, actionID: actionID, v2Input: v2Input)
        }
        guard let v2Input, !v2Input.isNull else { return nil }
        return encodeWithoutSchema(v2Input)
    }

    /// Schema-less fallback: unwrap the v2 question-form `answers` wrapper and
    /// flatten `{optionIds, customText}` entries the way the schema-driven
    /// path does. A single selection becomes a string and several become an
    /// array — the one ambiguity left without the field's declared type.
    /// Anything else passes through untouched.
    private static func encodeWithoutSchema(_ v2Input: JSONValue) -> JSONValue {
        guard let object = v2Input.objectValue,
              let answers = object["answers"]?.objectValue else {
            return v2Input
        }
        var result: [String: JSONValue] = [:]
        for (key, value) in object where key != "answers" {
            result[key] = value
        }
        for (fieldID, value) in answers {
            if let converted = convertFieldValueWithoutSchema(value) {
                result[fieldID] = converted
            }
        }
        return .object(result)
    }

    private static func convertFieldValueWithoutSchema(_ value: JSONValue) -> JSONValue? {
        if value.isNull { return nil }
        guard let object = value.objectValue, isAnswerObject(object) else { return value }
        let optionIds = (object["optionIds"]?.arrayValue ?? []).compactMap { $0.stringValue }
        let customText = normalizedCustomText(object["customText"])
        // Several selections can only be a multi-select, whose schema path is
        // optionIds followed by the custom text; one or no selection keeps the
        // single-select/text rule (custom text wins, then the first option).
        if optionIds.count > 1 {
            var values: [JSONValue] = optionIds.map { .string($0) }
            if let customText { values.append(.string(customText)) }
            return .array(values)
        }
        if let customText { return .string(customText) }
        if let first = optionIds.first { return .string(first) }
        return nil
    }

    public static func encode(
        interaction: AapInteraction,
        actionID: String,
        v2Input: JSONValue?
    ) -> JSONValue? {
        guard let action = interaction.actions.first(where: { $0.id == actionID }) else {
            // Unknown action: keep the payload instead of silently dropping it.
            return v2Input
        }
        guard let v2Input, !v2Input.isNull else { return nil }
        switch action.kind {
        case "text_input":
            return textInput(v2Input)
        case "form":
            return formInput(interaction: interaction, action: action, v2Input: v2Input)
        case "button", "open_url":
            // Buttons and open_url acknowledgements carry no AAP input; an
            // open_url is opened locally and its follow-up action is a button.
            return nil
        default:
            return v2Input
        }
    }

    // MARK: - Text input

    /// `NoticeActionForm` renders `text_input` as a one-property schema and
    /// submits `{"text": "..."}`; callers may also pass the raw string. AAP
    /// adapters read a plain string and apply their own trimming (the Claude
    /// adapter trims plan/permission feedback), so the codec preserves the exact
    /// user text rather than trimming or dropping it. Unrecognized payloads
    /// pass through unchanged so content is never silently discarded.
    private static func textInput(_ input: JSONValue) -> JSONValue {
        switch input {
        case .string:
            return input
        case let .object(object):
            if let text = object["text"]?.stringValue {
                return .string(text)
            }
            return input
        default:
            return input
        }
    }

    // MARK: - Forms

    private static func formInput(
        interaction: AapInteraction,
        action: AapInteractionAction,
        v2Input: JSONValue
    ) -> JSONValue {
        guard let object = v2Input.objectValue else { return v2Input }
        var fields: [String: AAPFormField] = [:]
        for field in action.fields ?? [] {
            fields[field.id] = field
        }
        // A generic schema may legitimately declare a field named "answers";
        // only treat that key as NoticeInputForm's wrapper when it is not a
        // schema field of its own.
        if fields["answers"] == nil, let answers = object["answers"]?.objectValue {
            var result: [String: JSONValue] = [:]
            for (key, value) in object where key != "answers" {
                result[key] = value
            }
            mergeAnswers(answers, fields: fields, into: &result)
            return .object(result)
        }
        // Question-role forms use NoticeInputForm (`answers` wrapper above, or
        // a direct object keyed by field id). Non-question generic forms already
        // submit schema field ids/types and are passed through untouched unless
        // they carry explicit v2 answer entries.
        if interaction.role == "question" || containsAnswerEntries(object) {
            var result: [String: JSONValue] = [:]
            mergeAnswers(object, fields: fields, into: &result)
            return .object(result)
        }
        return v2Input
    }

    private static func mergeAnswers(
        _ answers: [String: JSONValue],
        fields: [String: AAPFormField],
        into result: inout [String: JSONValue]
    ) {
        for (fieldID, value) in answers {
            guard let field = fields[fieldID] else {
                // Unknown/other field ids keep their original value.
                result[fieldID] = value
                continue
            }
            if let converted = convertFieldValue(value, field: field) {
                result[fieldID] = converted
            }
            // Nil means a skipped or empty answer entry: omitted entirely.
        }
    }

    private static func convertFieldValue(_ value: JSONValue, field: AAPFormField) -> JSONValue? {
        if value.isNull { return nil }
        guard let object = value.objectValue else {
            // Already-flat direct values (string/array/etc.) pass through.
            return value
        }
        guard isAnswerObject(object) else {
            // Unknown object shapes are preserved rather than dropped.
            return value
        }
        let optionIds = (object["optionIds"]?.arrayValue ?? []).compactMap { $0.stringValue }
        let customText = normalizedCustomText(object["customText"])
        switch field.input.type {
        case "multi_select":
            var values: [JSONValue] = optionIds.map { .string($0) }
            if let customText { values.append(.string(customText)) }
            return values.isEmpty ? nil : .array(values)
        case "single_select", "text":
            if let customText { return .string(customText) }
            if let first = optionIds.first { return .string(first) }
            return nil
        default:
            // Unknown field types keep the raw answer value.
            return value
        }
    }

    private static func isAnswerObject(_ object: [String: JSONValue]) -> Bool {
        guard !object.isEmpty else { return false }
        return object.keys.allSatisfy { $0 == "optionIds" || $0 == "customText" }
    }

    private static func containsAnswerEntries(_ object: [String: JSONValue]) -> Bool {
        object.values.contains { value in
            guard let entry = value.objectValue else { return false }
            return isAnswerObject(entry)
        }
    }

    /// `NoticeInputForm` already trims custom text; direct callers get the same
    /// normalization so whitespace-only custom answers count as empty.
    private static func normalizedCustomText(_ value: JSONValue?) -> String? {
        guard let raw = value?.stringValue else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
