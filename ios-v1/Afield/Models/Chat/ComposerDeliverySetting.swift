import Foundation
import AfieldData

/// What a message sent while a turn is running does (pp 2026-11-17).
///
/// ONE persisted value drives both the settings row and the send key's
/// long-press menu; there is deliberately no per-send temporary override.
/// `steer` hands the message to the running turn (Claude reads it at its next
/// tool boundary); `queue` keeps it until the turn ends. Runtimes without
/// `session.steer` always fall back to the queue.
enum ComposerDelivery: String, CaseIterable, Identifiable {
    case steer
    case queue

    var id: String { rawValue }

    var title: String {
        switch self {
        case .steer: String(localized: "引导")
        case .queue: String(localized: "排队")
        }
    }

    /// The glyph the composer's long-press menu shows in front of each
    /// option: an arrow merging into the running work (steer), a clock for
    /// "after this turn" (queue).
    /// Official Anthropicon names (pp 2026-11-20): a curved arrow bending into
    /// the running work (steer), a clock for "after this turn" (queue).
    /// The steer asset ships as the light tier at 18 pt height: at the menu
    /// default (weight 4, 18 pt wide) it draws 20 pt tall with a 15 % heavier
    /// stroke than the clock, and the pair must read equal (pp 2026-11-20).
    var menuSymbol: String {
        switch self {
        case .steer: "anthropicon.arrowBendUpRight"
        case .queue: "anthropicon.clock"
        }
    }
}

/// Shows the commands (指令) key in the composer for runtimes that offer slash
/// commands. Off by default (2026-12-07). Settings → 编写器 → 显示指令按钮.
enum ComposerCommandsSetting {
    static let storageKey = "Afield.Composer.ShowCommandsKey"
    static let defaultValue = false
    /// The retired 「隐藏指令图标」 switch (2026-11-20 to 2026-12-07), which
    /// stored the inverse.
    static let legacyHiddenKey = "Afield.Composer.HideCommandsKey"

    /// Carries a choice the user made on the old switch over, inverted, before
    /// any view reads the new key; untouched installs get the new default.
    static func migrateIfNeeded(defaults: UserDefaults = .standard) {
        guard let hidden = defaults.object(forKey: legacyHiddenKey) as? Bool else { return }
        if defaults.object(forKey: storageKey) == nil {
            defaults.set(!hidden, forKey: storageKey)
        }
        defaults.removeObject(forKey: legacyHiddenKey)
    }
}

enum ComposerDeliverySetting {
    /// The single source of truth shared by the settings row and the
    /// composer's long-press menu.
    static let storageKey = "Afield.Composer.MidTurnDelivery"
    static let defaultValue = ComposerDelivery.steer

    /// An unknown value reads as the default instead of surfacing an
    /// unmigrated state to the composer.
    static func resolve(_ raw: String) -> ComposerDelivery {
        ComposerDelivery(rawValue: raw) ?? defaultValue
    }

    /// The mid-turn action one tap on the send key performs.
    ///
    /// One pure answer for both the send key's enablement and its action, so
    /// "the key is tappable" and "the key does something" cannot disagree:
    /// - `steer` uses the running turn when it can, otherwise the queue;
    /// - `queue` never steers, and is unavailable when the queue is.
    static func midTurnAction(
        _ setting: ComposerDelivery,
        canSteer: Bool,
        canQueue: Bool
    ) -> MidTurnDeliveryAction {
        switch setting {
        case .steer:
            if canSteer { return .steer }
            return canQueue ? .queue : .unavailable
        case .queue:
            return canQueue ? .queue : .unavailable
        }
    }
}

enum MidTurnDeliveryAction: Equatable {
    case steer
    case queue
    case unavailable
}

/// Whether a live turn may take a steering message.
///
/// A turn parked on a permission prompt (`waitingApproval`) or a question
/// (`waiting`) is still the same turn: the runtime holds the message until
/// that step completes and the model reads it inside the turn. Statuses that
/// close the turn window (pending/stopping/blocked/idle) do not steer.
/// What a steering message's optimistic row should say while it waits.
enum SteerPendingStatus: Equatable {
    case sending
    case waiting
    /// The turn is over and the runtime has not echoed the steer yet. It is
    /// NOT “not delivered”: a queued steer survives an interrupt and is read
    /// at the next turn's boundary (probe 2026-11-21, CLI 2.1.316). Only the
    /// interrupt response's `steerOutcomes` may declare it withdrawn.
    case heldForNextTurn
}

enum SteerPendingStatusResolver {
    /// Copy follows 发送中 / 正在等待 Claude / 已提交，下一轮送达. The last
    /// one replaces the official “未送达”: Afield cannot tell a lost steer from a
    /// queued one on its own, and claiming failure there caused a duplicate
    /// send (2026-11-21). `nil` means the record has its own failure UI
    /// (`uncertain`/`rejected`).
    static func resolve(
        delivery: V2PendingMessage.Delivery,
        runtimeStatus: V2RuntimeStatus?
    ) -> SteerPendingStatus? {
        switch delivery {
        case .sending:
            return .sending
        case .accepted, .confirmed:
            guard let runtimeStatus else { return .waiting }
            return runtimeStatus.isTurnInFlight ? .waiting : .heldForNextTurn
        case .uncertain, .rejected:
            return nil
        }
    }
}

/// Whether a steering message may carry attachments.
///
/// Declared by the runtime as a capability fact on `session.steer`
/// (`parameters.attachments`), never inferred from the provider name: a
/// runtime that does not declare it keeps the queue as the only path for a
/// draft carrying files. The fact is orthogonal to availability — the turn
/// window is still `ComposerSteerGate`'s answer.
enum SteerAttachmentGate {
    static func allows(_ capability: V2RuntimeCapability?) -> Bool {
        guard let capability, capability.supported, capability.allowed else { return false }
        return capability.parameters["attachments"]?.boolValue == true
    }
}

enum ComposerSteerGate {
    static let steerableStatuses: Set<V2RuntimeStatus> = [
        .running, .waiting, .waitingApproval,
    ]

    static func allows(
        status: V2RuntimeStatus?,
        capabilityAllowed: Bool,
        stopRequested: Bool,
        predictedIdle: Bool,
        isValid: Bool
    ) -> Bool {
        guard isValid, capabilityAllowed, !stopRequested, !predictedIdle else {
            return false
        }
        guard let status else { return false }
        return steerableStatuses.contains(status)
    }
}
