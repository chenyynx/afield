import Foundation

/// An AAP turn's status (`Turn.status`), as the client consumes it.
///
/// The terminal statuses end a turn: `completed` is a normal reply end,
/// `interrupted` a user stop, `error` a failed turn. The footer and the
/// changes band settle on any of them; only `completed` is a completion cue.
public enum V2TurnStatus: String, Codable, Hashable, Sendable {
    case running
    case completed
    case interrupted
    case error

    public var isTerminal: Bool { self != .running }
}
