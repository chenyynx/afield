import Foundation
import AfieldClientCore

/// One v2-shaped synthetic session event produced from AAP state. The app wraps
/// these with its sequence/cursor envelope before feeding them to the existing
/// `V2SessionProjection`; payloads decode with the same v2 model decoders the
/// legacy realtime feed uses.
public struct AapSyntheticSessionEvent: Sendable, Hashable {
    public let type: String
    public let payload: JSONValue

    public init(type: String, payload: JSONValue = .object([:])) {
        self.type = type
        self.payload = payload
    }
}

/// One mapped AAP history page. `pageByTurn` is always true: AAP history reads
/// are bounded by whole turns (`max_turns` + `before_turn_seq`).
public struct AapMappedTimelinePage: Sendable, Hashable {
    public let sessionID: String
    public let items: [V2TimelineItem]
    public let nextSeq: Int
    public let hasMore: Bool
    public let epoch: String

    public init(sessionID: String, items: [V2TimelineItem], nextSeq: Int, hasMore: Bool, epoch: String) {
        self.sessionID = sessionID
        self.items = items
        self.nextSeq = nextSeq
        self.hasMore = hasMore
        self.epoch = epoch
    }
}

public enum AapSessionLiveAdapterError: Error, LocalizedError, Sendable, Equatable {
    case notLoaded

    public var errorDescription: String? {
        switch self {
        case .notLoaded:
            return "AAP session state is not loaded yet."
        }
    }
}

/// Encodes the frozen v2 settings catalog's single model-selection value into
/// the two AAP selections (`model` + `effort`) a set_selections call needs.
/// The unit separator cannot collide with normal model/effort ids.
public enum AapSelectionIDCodec {
    private static let separator: Character = "\u{1F}"

    public static func encode(model: String, effort: String?) -> String {
        guard let effort, !effort.isEmpty else { return model }
        return model + String(separator) + effort
    }

    public static func decode(_ raw: String) -> AapModelEffortSelection? {
        guard !raw.isEmpty else { return nil }
        if let index = raw.firstIndex(of: separator) {
            let model = String(raw[..<index])
            let effort = String(raw[raw.index(after: index)...])
            guard !model.isEmpty else { return nil }
            return AapModelEffortSelection(model: model, effort: effort.isEmpty ? nil : effort)
        }
        return AapModelEffortSelection(model: raw, effort: nil)
    }
}

public struct AapModelEffortSelection: Sendable, Hashable {
    public let model: String
    public let effort: String?

    public init(model: String, effort: String?) {
        self.model = model
        self.effort = effort
    }
}

// MARK: - Catalogs (AAP selections -> v2 model/permission catalog shapes)

public struct AapMappedReasoningItem: Sendable, Hashable {
    public let id: String
    public let displayName: String
    public let detail: String?
    public let selectionID: String
    public let isDefault: Bool
    public let metadata: JSONValue

    public init(id: String, displayName: String, detail: String?, selectionID: String, isDefault: Bool, metadata: JSONValue) {
        self.id = id
        self.displayName = displayName
        self.detail = detail
        self.selectionID = selectionID
        self.isDefault = isDefault
        self.metadata = metadata
    }
}

public struct AapMappedModelItem: Sendable, Hashable {
    public let id: String
    public let displayName: String
    public let detail: String?
    public let selectionID: String
    public let isDefault: Bool
    public let reasoningItems: [AapMappedReasoningItem]
    public let metadata: JSONValue

    public init(id: String, displayName: String, detail: String?, selectionID: String, isDefault: Bool, reasoningItems: [AapMappedReasoningItem], metadata: JSONValue) {
        self.id = id
        self.displayName = displayName
        self.detail = detail
        self.selectionID = selectionID
        self.isDefault = isDefault
        self.reasoningItems = reasoningItems
        self.metadata = metadata
    }
}

public struct AapMappedPermissionItem: Sendable, Hashable {
    public let id: String
    public let displayName: String
    public let detail: String?
    public let selectionID: String
    public let isDefault: Bool
    public let metadata: JSONValue

    public init(id: String, displayName: String, detail: String?, selectionID: String, isDefault: Bool, metadata: JSONValue) {
        self.id = id
        self.displayName = displayName
        self.detail = detail
        self.selectionID = selectionID
        self.isDefault = isDefault
        self.metadata = metadata
    }
}

public struct AapMappedSessionCatalogs: Sendable, Hashable {
    public let runtime: String
    public let models: [AapMappedModelItem]
    public let permissions: [AapMappedPermissionItem]

    public init(runtime: String, models: [AapMappedModelItem], permissions: [AapMappedPermissionItem]) {
        self.runtime = runtime
        self.models = models
        self.permissions = permissions
    }
}

public extension AapSnapshotMapper {
    /// Maps the AAP session's live `selections` into the v2 catalog shapes the
    /// frozen settings UI reads. AAP keeps model, effort and permission mode as
    /// separate selections; the v2 UI carries effort inside each model's
    /// reasoning list, so each reasoning item's selection id encodes both
    /// values (`AapSelectionIDCodec`).
    func mapSelectionCatalogs(session: AapSession, scopes: Set<String>? = nil) -> AapMappedSessionCatalogs {
        mapSelectionCatalogs(runtime: session.agent.id, selections: session.selections, scopes: scopes)
    }

    /// Maps a raw selection list (for example `aap.v1.Agents/inspect_context`
    /// before any session exists) into the same v2 catalogs.
    func mapSelectionCatalogs(
        runtime: String,
        selections rawSelections: [AAPSelection],
        scopes: Set<String>? = nil
    ) -> AapMappedSessionCatalogs {
        func scopeKey(_ selection: AAPSelection) -> String {
            let role = selection.role.lowercased()
            let id = selection.id.lowercased()
            if role == "mode" || role == "permission" || id == "mode" || id == "permission" { return "permission" }
            if role == "model" || id == "model" { return "model" }
            if role == "effort" || id == "effort" { return "effort" }
            return selection.role.isEmpty ? selection.id : selection.role
        }
        func metadata(_ option: AAPSelectionOption) -> JSONValue {
            var object: [String: JSONValue] = [:]
            if let short = option.shortLabel { object["shortLabel"] = .string(short) }
            if let group = option.group { object["group"] = .string(group) }
            if let tone = option.tone { object["tone"] = .string(tone) }
            if let badges = option.badges { object["badges"] = .array(badges.map { .string($0) }) }
            return .object(object)
        }

        let modelSelection = rawSelections.first { scopeKey($0) == "model" }
        let effortSelection = rawSelections.first { scopeKey($0) == "effort" }
        let permissionSelection = rawSelections.first { scopeKey($0) == "permission" }
        let currentModel = modelSelection?.value?.stringValue
        let currentEffort = effortSelection?.value?.stringValue
        let currentPermission = permissionSelection?.value?.stringValue

        var models: [AapMappedModelItem] = []
        if scopes?.contains("model") != false, let modelSelection {
            let effortOptions = effortSelection?.options ?? []
            for option in modelSelection.options ?? [] {
                let reasoning = effortOptions.map { effort in
                    AapMappedReasoningItem(
                        id: effort.value,
                        displayName: effort.label,
                        detail: effort.description,
                        selectionID: AapSelectionIDCodec.encode(model: option.value, effort: effort.value),
                        isDefault: effort.value == currentEffort,
                        metadata: metadata(effort)
                    )
                }
                models.append(AapMappedModelItem(
                    id: option.value,
                    displayName: option.label,
                    detail: option.description,
                    selectionID: option.value,
                    isDefault: option.value == currentModel,
                    reasoningItems: reasoning,
                    metadata: metadata(option)
                ))
            }
        }

        var permissions: [AapMappedPermissionItem] = []
        if scopes?.contains("permission") != false, let permissionSelection {
            permissions = (permissionSelection.options ?? []).map { option in
                AapMappedPermissionItem(
                    id: option.value,
                    displayName: option.label,
                    detail: option.description,
                    selectionID: option.value,
                    isDefault: option.value == currentPermission,
                    metadata: metadata(option)
                )
            }
        }
        return AapMappedSessionCatalogs(runtime: runtime, models: models, permissions: permissions)
    }
}

// MARK: - Live adapter

/// Stateful, pure adapter from AAP snapshots/watch events to the v2 shapes the
/// existing session repository consumes. One instance per session; the app
/// actor owns it off the main thread.
public struct AapSessionLiveAdapter: Sendable {
    private let mapper: AapSnapshotMapper
    public private(set) var state: AapSessionViewState?
    private var lastMeta: V2SessionMeta?
    private var lastState: V2RuntimeState?
    private var lastCapabilities: V2RuntimeCapabilitySnapshot?
    private var lastNotices: [V2RuntimeNotice]?
    private var lastActiveAgents: [V2TimelineItem] = []
    private var lastQueued: [AapMappedQueuedMessage]?
    private var lastItemsByID: [V2TimelineItemID: V2TimelineItem] = [:]
    /// Row ids the last accepted snapshot carried (merged older history pages
    /// are not in here), so a reconnect snapshot that drops a row is seen as a
    /// change even though the older pages stay in `lastItemsByID`.
    private var lastSnapshotItemIDs: Set<V2TimelineItemID> = []

    public init(mapper: AapSnapshotMapper = AapSnapshotMapper()) {
        self.mapper = mapper
    }

    public var session: AapSession? { state?.session }
    public var epoch: String? { state?.epoch }
    public var snapshot: AapSnapshot? { state?.snapshot }

    /// Replaces the cached session summary (rename / selection write answers
    /// arrive before the next watch `session_upsert`).
    public mutating func updateSession(_ session: AapSession) {
        guard let current = state else { return }
        var snapshot = current.snapshot
        snapshot.session = session
        state = AapSessionViewState(snapshot: snapshot)
    }

    public mutating func updateSelections(_ selections: [AAPSelection]) {
        guard let current = state else { return }
        var session = current.session
        session.selections = selections
        updateSession(session)
    }

    public func currentMeta(context: AapMappingContext) -> V2SessionMeta? {
        guard let state else { return nil }
        return mapper.mapSessionMeta(
            session: state.session, turns: state.turns, interactions: state.interactions,
            slots: state.slots, context: context
        )
    }

    public func currentState(context: AapMappingContext) -> V2RuntimeState? {
        guard let state else { return nil }
        return mapper.mapRuntimeState(
            session: state.session, turns: state.turns, interactions: state.interactions,
            load: state.load, epoch: state.epoch, updatedSeq: Self.maxOrderSeq(state.turns)
        )
    }

    public func currentCapabilities() -> V2RuntimeCapabilitySnapshot? {
        guard let state else { return nil }
        return mapper.mapCapabilities(session: state.session)
    }

    public func currentNotices(slotDocuments: [String: String] = [:]) -> [V2RuntimeNotice]? {
        guard let state else { return nil }
        return state.interactions.map {
            mapper.mapInteraction(
                $0, sessionID: state.session.id, slots: state.slots,
                slotDocuments: slotDocuments
            ).notice
        }
    }

    /// Maps a full snapshot and seeds the live state/summary caches from it.
    @discardableResult
    public mutating func loadSnapshot(
        _ snapshot: AapSnapshot,
        context: AapMappingContext,
        slotDocuments: [String: String] = [:],
        slotAux: AapSlotAux = AapSlotAux(),
        now: Date = Date(),
        trackQueued: Bool = true
    ) -> V2SessionSnapshot {
        let mapped = mapper.map(
            snapshot: snapshot, context: context, slotDocuments: slotDocuments,
            slotAux: slotAux, now: now
        )
        state = AapSessionViewState(snapshot: snapshot)
        lastMeta = mapped.session
        lastState = mapped.state
        lastCapabilities = mapped.effectiveCapabilities
        lastNotices = mapped.notices
        lastActiveAgents = mapped.activeAgents
        // Reads whose mapped snapshot the caller discards must not advance the
        // queued baseline; otherwise the next watch snapshot/queued_upsert equal
        // to that discarded queue would be suppressed while the projection kept
        // the older queue.
        if trackQueued { lastQueued = mapped.serverQueued }
        lastItemsByID = Dictionary(
            mapped.timeline.items.map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        lastSnapshotItemIDs = Set(mapped.timeline.items.map(\.id))
        return mapped
    }

    /// Merges an older AAP history slice into the view state and maps the slice
    /// turns into one v2 history page.
    public mutating func mergeHistory(
        _ slice: AapTimelineSlice,
        sessionUpdatedAt: String,
        slotAux: AapSlotAux = AapSlotAux()
    ) throws -> AapMappedTimelinePage {
        guard let current = state else { throw AapSessionLiveAdapterError.notLoaded }
        let merged = try current.merging(slice)
        let items = mapper.mapTimelineItems(
            sessionID: merged.session.id,
            turns: slice.turns,
            slots: merged.slots,
            sessionUpdatedAt: sessionUpdatedAt,
            slotAux: slotAux
        )
        for item in items {
            if let old = lastItemsByID[item.id], old.updatedSeq > item.updatedSeq { continue }
            lastItemsByID[item.id] = item
        }
        state = merged
        return AapMappedTimelinePage(
            sessionID: merged.session.id,
            items: items,
            nextSeq: (items.map(\.orderSeq).max() ?? 0) + 1,
            hasMore: slice.hasMore,
            epoch: slice.epoch
        )
    }

    /// Applies one AAP watch event and returns the v2-shaped events the changes
    /// require. No event is emitted when nothing observable changed.
    public mutating func ingest(
        _ event: AapWatchEvent,
        context: AapMappingContext,
        slotDocuments: [String: String] = [:],
        slotAux: AapSlotAux = AapSlotAux(),
        now: Date = Date()
    ) -> [AapSyntheticSessionEvent] {
        if event.type == "snapshot" {
            guard let snapshot = event.snapshot else { return [] }
            return ingestSnapshot(snapshot, context: context, slotDocuments: slotDocuments, slotAux: slotAux, now: now)
        }
        guard let previous = state else { return [] }
        let updated = previous.applying(event)

        switch event.type {
        case "item_upsert":
            guard event.epoch == previous.epoch,
                  let turnID = event.turnID,
                  let incoming = event.item,
                  let turn = updated.turns.first(where: { $0.id == turnID }),
                  let placed = turn.items.first(where: { $0.id == incoming.id }),
                  let mapped = mapper.mapTimelineItem(
                    placed,
                    turn: turn,
                    sessionID: updated.session.id,
                    slots: updated.slots,
                    sessionUpdatedAt: updated.session.updatedAt,
                    slotAux: slotAux
                  ) else {
                return []
            }
            state = updated
            return itemEvents(mapped)

        case "turn_upsert":
            guard event.epoch == previous.epoch, let incoming = event.turn else { return [] }
            let oldTurn = previous.turns.first(where: { $0.id == incoming.id })
            guard let newTurn = updated.turns.first(where: { $0.id == incoming.id }) else { return [] }
            let oldKeys = Set((oldTurn?.items ?? []).map(Self.itemKey))
            let newKeys = Set(newTurn.items.map(Self.itemKey))
            state = updated
            if !oldKeys.subtracting(newKeys).isEmpty {
                refreshSummaryCaches(updated, context: context, now: now)
                return [AapSyntheticSessionEvent(type: "session.refetch_required")]
            }
            var events: [AapSyntheticSessionEvent] = []
            let items = mapper.mapTimelineItems(
                sessionID: updated.session.id,
                turns: [newTurn],
                slots: updated.slots,
                sessionUpdatedAt: updated.session.updatedAt,
                slotAux: slotAux
            )
            for item in items { events.append(contentsOf: itemEvents(item)) }
            events.append(contentsOf: summaryEvents(
                updated, context: context, slotDocuments: slotDocuments, now: now,
                includeMeta: true, includeState: true, includeCapabilities: false,
                includeNotices: false, includeActiveAgents: true
            ))
            return events

        case "session_upsert":
            state = updated
            return summaryEvents(
                updated, context: context, slotDocuments: slotDocuments, now: now,
                includeMeta: true, includeState: true, includeCapabilities: true,
                includeNotices: false, includeActiveAgents: false
            )

        case "load_upsert":
            state = updated
            return summaryEvents(
                updated, context: context, slotDocuments: slotDocuments, now: now,
                includeMeta: false, includeState: true, includeCapabilities: false,
                includeNotices: false, includeActiveAgents: false
            )

        case "interactions_upsert":
            state = updated
            return summaryEvents(
                updated, context: context, slotDocuments: slotDocuments, now: now,
                includeMeta: true, includeState: true, includeCapabilities: false,
                includeNotices: true, includeActiveAgents: false
            )

        case "slot_summary_upsert":
            state = updated
            var events = summaryEvents(
                updated, context: context, slotDocuments: slotDocuments, now: now,
                includeMeta: false, includeState: false, includeCapabilities: false,
                includeNotices: true, includeActiveAgents: true
            )
            // A slot with a dispatch call in the window is that call's card row
            // (`mapTimelineItems`); re-map the call so its status / outcome
            // updates in the same frame. A slot whose dispatch call is not
            // loaded falls through to the settled fallback rows below.
            if let slot = event.slot,
               let located = dispatchItem(for: slot, in: updated.turns),
               let mapped = mapper.mapTimelineItem(
                   located.item,
                   turn: located.turn,
                   sessionID: updated.session.id,
                   slots: updated.slots,
                   sessionUpdatedAt: updated.session.updatedAt,
                   slotAux: slotAux
               ) {
                events.append(contentsOf: itemEvents(mapped))
            }
            if let slot = event.slot {
                // A background task's log slot: re-map the tool call that
                // launched it so the merged output / exit code reaches the row
                // in the same frame as the slot's terminal summary.
                if slot.kind == "log", let parentID = slot.parentItemID,
                   let located = toolItem(for: parentID, in: updated.turns),
                   let mapped = mapper.mapTimelineItem(
                       located.item,
                       turn: located.turn,
                       sessionID: updated.session.id,
                       slots: updated.slots,
                       sessionUpdatedAt: updated.session.updatedAt,
                       slotAux: slotAux
                   ) {
                    events.append(contentsOf: itemEvents(mapped))
                }
                // A checklist slot's entries changed: re-map the plan-update
                // rows (`slot_ref`) that render it as a todo tool row.
                if slot.kind == "checklist" {
                    for ref in slotRefItems(forSlotID: slot.id, in: updated.turns) {
                        if let mapped = mapper.mapTimelineItem(
                            ref.item,
                            turn: ref.turn,
                            sessionID: updated.session.id,
                            slots: updated.slots,
                            sessionUpdatedAt: updated.session.updatedAt,
                            slotAux: slotAux
                        ) {
                            events.append(contentsOf: itemEvents(mapped))
                        }
                    }
                }
            }
            // A slot that just finished leaves the active sidecar; its settled
            // card row has to arrive in the same frame or the outcome is lost
            // until the next snapshot.
            for item in mapper.mapSettledSlotItems(
                sessionID: updated.session.id,
                slots: updated.slots,
                turns: updated.turns,
                sessionUpdatedAt: updated.session.updatedAt
            ) {
                events.append(contentsOf: itemEvents(item))
            }
            return events

        case "slot_deleted":
            state = updated
            return summaryEvents(
                updated, context: context, slotDocuments: slotDocuments, now: now,
                includeMeta: false, includeState: false, includeCapabilities: false,
                includeNotices: true, includeActiveAgents: true
            )

        case "queued_upsert":
            state = updated
            return queuedEvents(updated)

        case "session_deleted":
            state = updated
            return []

        default:
            return []
        }
    }

    // MARK: - Internals

    /// The loaded dispatch tool call a slot's card stands for, when one is in
    /// the window (the mapper's `dispatchSlotByItemID` rule: Claude names it
    /// `claude/dispatch_item_id`, ACP/Antigravity the wire `parent_item_id`).
    private func dispatchItem(
        for slot: AapSlotSummary,
        in turns: [AapTurn]
    ) -> (turn: AapTurn, item: AapTimelineItem)? {
        guard let anchor = AapExtKeys.dispatchItemID(in: slot.ext) ?? slot.parentItemID else { return nil }
        for turn in turns {
            if let item = turn.items.first(where: {
                $0.type == "tool" && ($0.id == anchor || $0.stableID == anchor)
            }) {
                return (turn, item)
            }
        }
        return nil
    }

    /// The loaded tool call a background log slot names as its parent.
    private func toolItem(
        for rawID: String,
        in turns: [AapTurn]
    ) -> (turn: AapTurn, item: AapTimelineItem)? {
        for turn in turns {
            if let item = turn.items.first(where: {
                $0.type == "tool" && ($0.id == rawID || $0.stableID == rawID)
            }) {
                return (turn, item)
            }
        }
        return nil
    }

    /// The timeline `slot_ref` rows that point at one slot.
    private func slotRefItems(
        forSlotID slotID: String,
        in turns: [AapTurn]
    ) -> [(turn: AapTurn, item: AapTimelineItem)] {
        var out: [(turn: AapTurn, item: AapTimelineItem)] = []
        for turn in turns {
            for item in turn.items where item.type == "slot_ref" {
                guard case let .slotRef(ref) = item.payload, ref.slotID == slotID else { continue }
                out.append((turn, item))
            }
        }
        return out
    }

    private mutating func ingestSnapshot(
        _ snapshot: AapSnapshot,
        context: AapMappingContext,
        slotDocuments: [String: String],
        slotAux: AapSlotAux = AapSlotAux(),
        now: Date
    ) -> [AapSyntheticSessionEvent] {
        let mapped = mapper.map(
            snapshot: snapshot, context: context, slotDocuments: slotDocuments,
            slotAux: slotAux, now: now
        )
        let items = mapped.timeline.items
        let incomingIDs = Set(items.map(\.id))
        guard let previous = state else {
            let reset = AapSessionViewState(snapshot: snapshot)
            state = reset
            lastMeta = nil
            lastState = nil
            lastCapabilities = nil
            lastNotices = nil
            lastActiveAgents = []
            lastQueued = nil
            lastItemsByID = [:]
            lastSnapshotItemIDs = []
            var events = snapshotEvents(items, preserveOlder: false)
            lastItemsByID = Dictionary(
                items.map { ($0.id, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            lastSnapshotItemIDs = incomingIDs
            events.append(contentsOf: summaryEvents(
                reset, context: context,
                slotDocuments: slotDocuments, now: now,
                includeMeta: true, includeState: true, includeCapabilities: true,
                includeNotices: true, includeActiveAgents: true
            ))
            events.append(contentsOf: queuedEvents(reset))
            return events
        }

        // Upstream v3 replaces its view with a watch snapshot and, on a
        // same-epoch reconnect, carries over the rows older than the
        // snapshot's first row (`web-v3/lib/mobile-embed/aap-chat-controller.ts`
        // `applySnapshot`). Rows the snapshot no longer mentions inside its
        // range are gone — the earlier upsert-only diff left them as ghosts
        // until the next full hydrate. A new epoch (rewind/rewrite) is an
        // authoritative reset: the snapshot replaces the whole view and
        // nothing is carried across.
        let epochChanged = previous.epoch != snapshot.epoch
        let itemsChanged = epochChanged
            || incomingIDs != lastSnapshotItemIDs
            || items.contains { lastItemsByID[$0.id] != $0 }
        let current = AapSessionViewState(snapshot: snapshot)
        state = current
        lastSnapshotItemIDs = incomingIDs
        if epochChanged {
            lastItemsByID = Dictionary(
                items.map { ($0.id, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
        } else {
            for item in items { lastItemsByID[item.id] = item }
        }
        var events: [AapSyntheticSessionEvent] = []
        if itemsChanged {
            events.append(contentsOf: snapshotEvents(items, preserveOlder: !epochChanged))
        }
        events.append(contentsOf: summaryEvents(
            current, context: context,
            slotDocuments: slotDocuments, now: now,
            includeMeta: true, includeState: true, includeCapabilities: true,
            includeNotices: true, includeActiveAgents: true
        ))
        events.append(contentsOf: queuedEvents(current))
        return events
    }

    /// One `timeline.snapshot` event carrying the whole mapped window. The
    /// projection replaces the window with these rows; `preserveOlder` keeps
    /// the rows the reader already held below the snapshot's first row (v3's
    /// `prependOlder` after `applySnapshot`) and is off for an epoch reset.
    private func snapshotEvents(
        _ items: [V2TimelineItem],
        preserveOlder: Bool
    ) -> [AapSyntheticSessionEvent] {
        [AapSyntheticSessionEvent(
            type: "timeline.snapshot",
            payload: .object([
                "items": .array(items.map(\.raw)),
                "preserveOlder": .bool(preserveOlder),
            ])
        )]
    }

    /// Emits one `session.queued.updated` carrying the complete server queue
    /// when (and only when) the mapped queue changed. The payload always
    /// replaces the app's mirrored rows wholesale, so add/replace/remove all
    /// converge from the same event.
    private mutating func queuedEvents(_ state: AapSessionViewState) -> [AapSyntheticSessionEvent] {
        let queued = mapper.mapQueuedMessages(state.queued)
        guard queued != lastQueued else { return [] }
        lastQueued = queued
        return [AapSyntheticSessionEvent(
            type: "session.queued.updated",
            payload: .object(["queued": .array(queued.map { Self.encode($0) })])
        )]
    }

    private mutating func itemEvents(_ item: V2TimelineItem) -> [AapSyntheticSessionEvent] {
        let payload = JSONValue.object(["item": item.raw])
        if let old = lastItemsByID[item.id] {
            guard old != item else { return [] }
            lastItemsByID[item.id] = item
            return [AapSyntheticSessionEvent(type: "timeline.item_updated", payload: payload)]
        }
        lastItemsByID[item.id] = item
        return [AapSyntheticSessionEvent(type: "timeline.item_created", payload: payload)]
    }

    private mutating func refreshSummaryCaches(_ state: AapSessionViewState, context: AapMappingContext, now: Date) {
        lastMeta = mapper.mapSessionMeta(
            session: state.session, turns: state.turns, interactions: state.interactions,
            slots: state.slots, context: context
        )
        lastState = mapper.mapRuntimeState(
            session: state.session, turns: state.turns, interactions: state.interactions,
            load: state.load, epoch: state.epoch, updatedSeq: Self.maxOrderSeq(state.turns)
        )
        lastCapabilities = mapper.mapCapabilities(session: state.session)
        lastNotices = state.interactions.map {
            mapper.mapInteraction($0, sessionID: state.session.id, slots: state.slots).notice
        }
        lastActiveAgents = mapper.mapActiveAgentCards(
            sessionID: state.session.id, slots: state.slots, turns: state.turns,
            sessionUpdatedAt: state.session.updatedAt, confirmedAt: now
        ).map(\.item)
    }

    private mutating func summaryEvents(
        _ state: AapSessionViewState,
        context: AapMappingContext,
        slotDocuments: [String: String],
        now: Date,
        includeMeta: Bool,
        includeState: Bool,
        includeCapabilities: Bool,
        includeNotices: Bool,
        includeActiveAgents: Bool
    ) -> [AapSyntheticSessionEvent] {
        var events: [AapSyntheticSessionEvent] = []
        if includeMeta {
            let meta = mapper.mapSessionMeta(
                session: state.session, turns: state.turns, interactions: state.interactions,
                slots: state.slots, context: context
            )
            if meta != lastMeta {
                lastMeta = meta
                events.append(AapSyntheticSessionEvent(
                    type: "session.meta.updated",
                    payload: .object(["session": Self.encode(meta)])
                ))
            }
        }
        if includeState {
            let runtimeState = mapper.mapRuntimeState(
                session: state.session, turns: state.turns, interactions: state.interactions,
                load: state.load, epoch: state.epoch, updatedSeq: Self.maxOrderSeq(state.turns)
            )
            if runtimeState != lastState {
                lastState = runtimeState
                events.append(AapSyntheticSessionEvent(
                    type: "runtime.state.updated",
                    payload: .object(["state": Self.encode(runtimeState)])
                ))
            }
        }
        if includeCapabilities {
            let capabilities = mapper.mapCapabilities(session: state.session)
            if capabilities != lastCapabilities {
                lastCapabilities = capabilities
                events.append(AapSyntheticSessionEvent(
                    type: "runtime.capability.updated",
                    payload: .object(["capabilitySet": Self.encodeCapabilities(capabilities)])
                ))
            }
        }
        if includeNotices {
            let notices = state.interactions.map {
                mapper.mapInteraction(
                    $0, sessionID: state.session.id, slots: state.slots,
                    slotDocuments: slotDocuments
                ).notice
            }
            if notices != lastNotices {
                lastNotices = notices
                events.append(AapSyntheticSessionEvent(
                    type: "runtime.notice.snapshot",
                    payload: .object(["notices": .array(notices.map(Self.encodeNotice))])
                ))
            }
        }
        if includeActiveAgents {
            let cards = mapper.mapActiveAgentCards(
                sessionID: state.session.id, slots: state.slots, turns: state.turns,
                sessionUpdatedAt: state.session.updatedAt, confirmedAt: now
            ).map(\.item)
            if cards != lastActiveAgents {
                lastActiveAgents = cards
                events.append(AapSyntheticSessionEvent(
                    type: "timeline.active_agents",
                    payload: .object(["items": .array(cards.map(\.raw))])
                ))
            }
        }
        return events
    }

    private static func itemKey(_ item: AapTimelineItem) -> String {
        if let stable = item.stableID, !stable.isEmpty { return stable }
        return item.id
    }

    private static func maxOrderSeq(_ turns: [AapTurn]) -> Int {
        var result = 0
        for turn in turns {
            for item in turn.items {
                result = max(result, AapSnapshotMapper.orderSeq(turnSeq: turn.seq, itemSeq: item.seq))
            }
        }
        return result
    }

    private static func encode<T: Encodable>(_ value: T) -> JSONValue {
        (try? JSONValue(encoding: value)) ?? .null
    }

    private static func encodeCapabilities(_ snapshot: V2RuntimeCapabilitySnapshot) -> JSONValue {
        .object([
            "revision": .number(Double(snapshot.revision)),
            "capabilities": .array(snapshot.capabilities.map { capability in
                var object: [String: JSONValue] = [
                    "capabilityId": .string(capability.capabilityId),
                    "version": .string(capability.version),
                    "scope": .string(capability.scope.rawValue),
                    "supported": .bool(capability.supported),
                    "available": .bool(capability.available),
                    "allowed": .bool(capability.allowed),
                    "parameters": capability.parameters,
                ]
                if let runtime = capability.runtime { object["runtime"] = .string(runtime) }
                if let sessionId = capability.sessionId { object["sessionId"] = .string(sessionId) }
                if let reason = capability.unavailableReason { object["unavailableReason"] = .string(reason) }
                return .object(object)
            }),
        ])
    }

    private static func encodeNotice(_ notice: V2RuntimeNotice) -> JSONValue {
        var object: [String: JSONValue] = [
            "noticeId": .string(notice.noticeId),
            "type": .string(notice.type),
            "sessionId": .string(notice.sessionId),
            "source": notice.source,
            "title": .string(notice.title),
            "severity": .string(notice.severity),
            "status": .string(notice.status.rawValue),
            "responseRequired": .bool(notice.responseRequired),
            "actions": .array(notice.actions.map(encodeNoticeAction)),
            "context": notice.context,
            "metadata": notice.metadata,
            "revision": .number(Double(notice.revision)),
        ]
        if let message = notice.message { object["message"] = .string(message) }
        if let interactionType = notice.interactionType { object["interactionType"] = .string(interactionType) }
        if let blocking = notice.blocking {
            object["blocking"] = .object([
                "scope": .string(blocking.scope),
                "targetId": .string(blocking.targetId),
            ])
        }
        if let expiresAt = notice.expiresAt { object["expiresAt"] = .string(expiresAt) }
        if let createdAt = notice.createdAt { object["createdAt"] = .string(createdAt) }
        if let resolvedAt = notice.resolvedAt { object["resolvedAt"] = .string(resolvedAt) }
        return .object(object)
    }

    private static func encodeNoticeAction(_ action: V2RuntimeNoticeAction) -> JSONValue {
        var input: [String: JSONValue] = ["required": .bool(action.input.required)]
        if let schema = action.input.schema { input["schema"] = schema }
        if let uiSchema = action.input.uiSchema { input["uiSchema"] = uiSchema }
        var object: [String: JSONValue] = [
            "actionId": .string(action.actionId),
            "label": .string(action.label),
            "input": .object(input),
        ]
        if let style = action.style { object["style"] = .string(style) }
        return .object(object)
    }
}
