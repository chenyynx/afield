import Foundation
import MeshCall

/// Canonical client JSON value shared by the app and AfieldData's v2 model
/// layer. Mirrors the app's historical `JSONValue` semantics (a single
/// `.number(Double)` case; `stringValue` stringifies numbers and bools) so
/// cached archives and v2 wire decoding stay behaviour compatible.
public enum JSONValue: Codable, Hashable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        // Each failed probe allocates a DecodingError with its coding path, so
        // probe in the order wire payloads actually use: strings and objects
        // dominate timeline items, numbers follow, arrays and booleans are rare.
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .bool(try container.decode(Bool.self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value):
            try container.encode(value)
        case let .number(value):
            try container.encode(value)
        case let .bool(value):
            try container.encode(value)
        case let .object(value):
            try container.encode(value)
        case let .array(value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        }
    }

    public var stringValue: String? {
        switch self {
        case let .string(value):
            return value
        case let .number(value):
            return String(value)
        case let .bool(value):
            return String(value)
        default:
            return nil
        }
    }

    public var objectValue: [String: JSONValue]? {
        switch self {
        case let .object(value):
            return value
        default:
            return nil
        }
    }

    public var boolValue: Bool? {
        switch self {
        case let .bool(value):
            return value
        default:
            return nil
        }
    }

    public var arrayValue: [JSONValue]? {
        switch self {
        case let .array(value):
            return value
        default:
            return nil
        }
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    /// Whole numbers only, matching `Decodable` `Int` semantics for wire sequences.
    public var intValue: Int? {
        if case let .number(value) = self { return Int(exactly: value) }
        return nil
    }

    public var displayString: String {
        switch self {
        case let .string(value):
            return value
        case let .number(value):
            return String(value)
        case let .bool(value):
            return String(value)
        case let .array(value):
            return value.map(\.displayString).joined(separator: ", ")
        case let .object(value):
            if let detail = value["detail"]?.displayString {
                return detail
            }
            if let message = value["message"]?.displayString {
                return message
            }
            return String(localized: "Request failed")
        case .null:
            return String(localized: "Request failed")
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case let .object(object) = self {
            return object[key]
        }
        return nil
    }

    /// Whole-number accessor used by the v2 attachment parser: strings and
    /// integral numbers both qualify.
    public var v2IntValue: Int? {
        switch self {
        case let .number(value):
            return Int(value)
        case let .string(value):
            return Int(value)
        default:
            return nil
        }
    }

    /// Positive whole number for image pixel dimensions. Strings, booleans,
    /// fractional, zero and negative values do not qualify.
    public var v2PositivePixelValue: Int? {
        guard case let .number(value) = self, value.isFinite, value > 0,
              let int = Int(exactly: value) else { return nil }
        return int
    }

    // MARK: - Wire interop (MeshCall JSONValue)

    /// Converts a MeshCall wire JSON value (core AAP models / generated
    /// clients) into the canonical client representation.
    public init(mesh: MeshCall.JSONValue) {
        switch mesh {
        case .null:
            self = .null
        case let .bool(value):
            self = .bool(value)
        case let .int(value):
            self = .number(Double(value))
        case let .double(value):
            self = .number(value)
        case let .string(value):
            self = .string(value)
        case let .array(value):
            self = .array(value.map(JSONValue.init(mesh:)))
        case let .object(value):
            self = .object(value.mapValues(JSONValue.init(mesh:)))
        }
    }

    /// Converts back to the MeshCall wire representation for RPC parameters
    /// and generated-core fields.
    public var meshValue: MeshCall.JSONValue {
        switch self {
        case .null:
            return .null
        case let .bool(value):
            return .bool(value)
        case let .number(value):
            if value.isFinite, value == value.rounded(), abs(value) < 9_007_199_254_740_992,
               let int = Int64(exactly: value) {
                return .int(int)
            }
            return .double(value)
        case let .string(value):
            return .string(value)
        case let .array(value):
            return .array(value.map(\.meshValue))
        case let .object(value):
            return .object(value.mapValues(\.meshValue))
        }
    }

    // MARK: - JSON helpers matching the previous MeshCall JSONValue surface

    public init(json data: Data) throws {
        self = try JSONDecoder().decode(JSONValue.self, from: data)
    }

    public init<T: Encodable>(encoding value: T) throws {
        if let json = value as? JSONValue {
            self = json
            return
        }
        let data = try JSONEncoder().encode(value)
        self = try JSONDecoder().decode(JSONValue.self, from: data)
    }

    public func jsonData() throws -> Data {
        try JSONEncoder().encode(self)
    }

    public func decode<T: Decodable>(as type: T.Type = T.self) throws -> T {
        if let json = self as? T { return json }
        return try JSONDecoder().decode(T.self, from: try JSONEncoder().encode(self))
    }
}
