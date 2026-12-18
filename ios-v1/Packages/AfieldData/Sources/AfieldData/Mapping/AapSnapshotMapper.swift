import Foundation
import MeshCall
import AfieldClientCore

public struct AapMappingContext: Sendable, Hashable {
    public var deviceID: String
    public var projectID: String?
    public var connectorStatus: V2ConnectorPresence
    /// When empty, the mapped snapshot falls back to `session.updated_at`.
    public var serverTime: String

    public init(
        deviceID: String,
        projectID: String? = nil,
        connectorStatus: V2ConnectorPresence = .online,
        serverTime: String = ""
    ) {
        self.deviceID = deviceID
        self.projectID = projectID
        self.connectorStatus = connectorStatus
        self.serverTime = serverTime
    }
}

public struct AapMappedInteraction: Sendable, Hashable {
    public let notice: V2RuntimeNotice
    public let approval: V2Approval?
}

/// Maps AAP v0.1 snapshots onto the v2 client model shapes consumed by the
/// existing frozen UI. AAP reactions are whole-item idempotent overwrites, so
/// mapped rows carry `revision = 1` and `updatedSeq` derived from their
/// `(turn.seq, item.seq)` order position.
public struct AapSnapshotMapper: Sendable {
    /// Room for item sequence numbers inside one turn when forming `orderSeq`.
    public static let orderStride = 1_000_000
    /// Half-stride added to a subagent slot row's `orderSeq`: slot turns have
    /// their own 1-based seq space that would otherwise tie main-timeline rows
    /// of the same turn. `(turn.seq, item.seq)` still reads back correctly
    /// (`orderSeq / orderStride` is the turn), so paging and slot pages work.
    public static let slotChildOrderOffset = 500_000

    public init() {}

    /// Order key for an AAP item. Deterministic from `(turn.seq, item.seq)` so
    /// later incremental item upserts keep stable positions without the whole
    /// set being re-ranked.
    public static func orderSeq(turnSeq: Int, itemSeq: Int) -> Int {
        max(0, turnSeq) * orderStride + max(0, itemSeq)
    }

    // MARK: - Snapshot

    public func map(
        snapshot: AapSnapshot,
        context: AapMappingContext,
        slotDocuments: [String: String] = [:],
        slotAux: AapSlotAux = AapSlotAux(),
        now: Date = Date()
    ) -> V2SessionSnapshot {
        let session = snapshot.session
        let ordered = orderedItems(snapshot.turns)
        var items = mapTimelineItems(
            sessionID: session.id,
            turns: snapshot.turns,
            slots: snapshot.slots,
            sessionUpdatedAt: session.updatedAt,
            slotAux: slotAux
        )
        let settledSlots = mapSettledSlotItems(
            sessionID: session.id,
            slots: snapshot.slots,
            turns: snapshot.turns,
            sessionUpdatedAt: session.updatedAt
        )
        if !settledSlots.isEmpty {
            // A finished subagent must stay readable as a settled card; the
            // active sidecar only ever holds running slots.
            let known = Set(items.map(\.id))
            items.append(contentsOf: settledSlots.filter { !known.contains($0.id) })
            items.sort { lhs, rhs in
                lhs.orderSeq == rhs.orderSeq ? lhs.id < rhs.id : lhs.orderSeq < rhs.orderSeq
            }
        }
        let maxOrderSeq = ordered.last?.orderSeq ?? 0
        // The watermark stays the real items' high sequence. Settled slot rows
        // carry mapper-invented order sequences above the last turn's band, so
        // counting them in would move a watermark the projection reads as the
        // server's (`applyLatest` keeps held rows newer than the page's
        // `nextSeq`, `settleDeferredNewer` compares it with a row's update).
        let nextSeq = maxOrderSeq + 1
        let meta = mapSessionMeta(
            session: session,
            turns: snapshot.turns,
            interactions: snapshot.interactions,
            slots: snapshot.slots,
            context: context
        )
        let state = mapRuntimeState(
            session: session,
            turns: snapshot.turns,
            interactions: snapshot.interactions,
            load: snapshot.load,
            epoch: snapshot.epoch,
            updatedSeq: maxOrderSeq
        )
        let mappedInteractions = snapshot.interactions.map {
            mapInteraction($0, sessionID: session.id, slots: snapshot.slots, slotDocuments: slotDocuments)
        }
        let capabilities = mapCapabilities(session: session)
        let activeCards = mapActiveAgentCards(
            sessionID: session.id,
            slots: snapshot.slots,
            turns: snapshot.turns,
            sessionUpdatedAt: session.updatedAt,
            confirmedAt: now
        )
        let serverTime = context.serverTime.isEmpty ? session.updatedAt : context.serverTime
        return V2SessionSnapshot(
            session: meta,
            state: state,
            timeline: V2TimelineSnapshot(
                items: items,
                nextSeq: nextSeq,
                hasMore: snapshot.hasMore
            ),
            approvals: mappedInteractions.compactMap(\.approval),
            notices: mappedInteractions.map(\.notice),
            effectiveCapabilities: capabilities,
            runtimeCapabilities: capabilities,
            catalogs: mapCatalogs(session: session),
            eventCursor: "seq:0",
            serverTime: serverTime,
            activeAgents: activeCards.map(\.item),
            // An AAP snapshot's main turns never carry subagent child rows:
            // each subagent slot has its own timeline, read on demand by the
            // SubAgent panel (`get_slot` / slot timeline paging). Saying so
            // lets the panel do that read instead of looking for child rows
            // in a window that cannot hold them.
            excludesAgentChildren: true,
            deferredActivity: nil,
            serverQueued: mapQueuedMessages(snapshot.queued)
        )
    }

    // MARK: - Queued messages

    /// Maps AAP server-queued prompts onto the v2 message content shape. Parts
    /// reuse `mapMessageContent`, so text, attachments, file references and
    /// command metadata flatten the same way a timeline user message does; an
    /// unknown/encrypted part stays in `content.parts` instead of dropping the
    /// whole queue row.
    public func mapQueuedMessages(_ queued: [AAPQueuedMessage]) -> [AapMappedQueuedMessage] {
        queued.map { message in
            AapMappedQueuedMessage(
                id: message.id,
                clientMsgID: message.clientMsgID,
                content: mapQueuedContent(parts: message.parts, command: message.command),
                createdAt: message.createdAt,
                origin: AapMappedQueuedMessage.serverOrigin
            )
        }
    }

    /// Command-only queued rows have no text parts; synthesize the same
    /// `/name args` text the user typed so the bubble is not blank, while the
    /// raw `command` object stays on the content for structured consumers.
    private func mapQueuedContent(parts: [AAPContentPart], command: AAPCommandInvocation?) -> JSONValue {
        let mapped = mapMessageContent(parts: parts, command: command)
        guard let command,
              case let .object(fields) = mapped,
              (fields["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return mapped }
        let trimmedName = command.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawName = trimmedName.isEmpty
            ? command.id.trimmingCharacters(in: .whitespacesAndNewlines)
            : trimmedName
        guard !rawName.isEmpty else { return mapped }
        let head = rawName.hasPrefix("/") ? rawName : "/\(rawName)"
        let args = command.args?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let display = args.isEmpty ? head : "\(head) \(args)"
        var updated = fields
        updated["text"] = .string(display)
        return .object(updated)
    }

    // MARK: - Session meta

    public func mapSessionMeta(
        session: AapSession,
        turns: [AapTurn] = [],
        interactions: [AapInteraction] = [],
        slots: [AapSlotSummary] = [],
        context: AapMappingContext
    ) -> V2SessionMeta {
        let orderedTurns = sortedTurns(turns)
        let ordered = orderedItems(turns)
        let maxOrderSeq = ordered.last?.orderSeq ?? 0
        let status = mapStatus(session: session, turns: orderedTurns, interactions: interactions)
        // The last ENDED turn. A running turn has not ended, so a session whose
        // newest turn is still running keeps the previous terminal turn's id
        // and status here (nil when no turn has ended yet). The footer seal
        // (`latestTurnSeal`) and the turn-end cue both read this as the durable
        // "which turn ended, and how" fact.
        let latestTerminalTurn = orderedTurns.last { $0.status != "running" }
        let latestTurnId = latestTerminalTurn?.id
        let latestTurnStatus = latestTerminalTurn.flatMap { V2TurnStatus(rawValue: $0.status) }
        let latestTurnEndSeq: Int = {
            guard let latestTerminalTurn else { return 0 }
            return latestTerminalTurn.items
                .map { AapSnapshotMapper.orderSeq(turnSeq: latestTerminalTurn.seq, itemSeq: $0.seq) }
                .max() ?? 0
        }()
        let lastItem = ordered.last
        let lastItemAt: String? = lastItem.map { itemUpdatedAt(turn: $0.turn, sessionUpdatedAt: session.updatedAt) }
        let archived = session.isArchived
        return V2SessionMeta(
            id: session.id,
            connectorId: context.deviceID,
            projectId: context.projectID,
            runtime: session.agent.id,
            runtimeId: session.agent.id,
            runtimeType: session.agent.id,
            runtimeName: session.agent.title ?? session.agent.id,
            runtimeTypeDisplayName: session.agent.title,
            externalSessionId: session.nativeSessionID,
            title: session.title,
            cwd: session.cwd,
            status: status,
            backgroundTasks: nil,
            takeover: true,
            connectorStatus: context.connectorStatus,
            pinned: session.isPinned,
            pinnedAt: nil,
            archived: archived,
            archivedAt: nil,
            userArchived: archived,
            sourceAvailability: "available",
            sourceAvailabilityReason: nil,
            sourceAvailabilityUpdatedAt: nil,
            sourceObservationOrigin: nil,
            archiveSource: archived ? "user" : nil,
            unread: session.isUnread,
            lastReadSeq: 0,
            latestTurnEndSeq: latestTurnEndSeq,
            latestTurnId: latestTurnId,
            latestTurnStatus: latestTurnStatus,
            lastSyncedAt: session.updatedAt,
            sourceObservedAt: nil,
            lastActivityAt: session.updatedAt,
            lastItemAt: lastItemAt,
            lastItemOrderSeq: lastItem?.orderSeq,
            sortAt: session.updatedAt,
            updatedSeq: maxOrderSeq,
            createdAt: session.createdAt,
            sortKey: session.sortKey,
            hidden: session.isHidden,
            takeoverSupported: false,
            changesSupported: true
        )
    }

    public func mapStatus(
        session: AapSession,
        turns: [AapTurn],
        interactions: [AapInteraction]
    ) -> V2RuntimeStatus {
        switch session.status {
        case "idle":
            if turns.contains(where: { $0.status == "running" }) { return .running }
            return .idle
        case "running":
            // A session header can say "running" before the turn_upsert that
            // creates its running turn arrives (send watch burst: header
            // running, stale header idle, turn_upsert running). Only a running
            // turn makes the runtime actually in flight; trusting the bare
            // header flipped the composer send→stop→send→stop and counted a
            // false turn end during every send.
            return turns.contains(where: { $0.status == "running" }) ? .running : .idle
        case "waiting_interaction":
            if interactions.contains(where: { $0.role == "permission" || $0.role == "plan_approval" }) {
                return .waitingApproval
            }
            return .waiting
        case "error":
            return .error
        default:
            return .unknown
        }
    }

    // MARK: - Runtime state

    public func mapRuntimeState(
        session: AapSession,
        turns: [AapTurn],
        interactions: [AapInteraction],
        load: AAPLoadState?,
        epoch: String?,
        updatedSeq: Int
    ) -> V2RuntimeState {
        let orderedTurns = sortedTurns(turns)
        let status = runtimeStatus(
            sessionStatus: mapStatus(session: session, turns: orderedTurns, interactions: interactions),
            load: load,
            orderedTurns: orderedTurns
        )
        var aap: [String: JSONValue] = [:]
        if let epoch, !epoch.isEmpty { aap["epoch"] = .string(epoch) }
        if let load {
            aap["load"] = .string(load.state)
            if let error = load.error { aap["loadError"] = encodeJSON(error) }
        }
        var metadata: [String: JSONValue] = ["aap": .object(aap)]
        if let usage = session.usage { metadata["usage"] = encodeJSON(usage) }
        let turnError = orderedTurns.last(where: { $0.error != nil })?.error
        let runtimeError: V2RuntimeError? = {
            if let error = load?.error {
                return V2RuntimeError(code: error.code, message: error.message, params: nil)
            }
            if let turnError {
                return V2RuntimeError(code: turnError.code, message: turnError.message, params: nil)
            }
            return nil
        }()
        return V2RuntimeState(
            sessionId: session.id,
            runtime: session.agent.id,
            runtimeId: session.agent.id,
            runtimeType: session.agent.id,
            externalSessionId: session.nativeSessionID,
            status: status,
            selections: mapSelections(session),
            statusReason: load?.error?.message ?? turnError?.message,
            error: runtimeError,
            metadata: .object(metadata),
            updatedSeq: updatedSeq,
            createdAt: session.createdAt,
            updatedAt: session.updatedAt
        )
    }

    /// Runtime status with the two error shapes upstream v3 folds into it
    /// (`web-v3/lib/aap/timeline-adapter.ts:599-615`): a failed history load
    /// wins over the session's own status ("what is on screen is incomplete"),
    /// and adapters reset `session.status` to idle once a turn stops, recording
    /// the failure on the last turn — a session that is not running/waiting
    /// with an error-ending last turn reads as error.
    private func runtimeStatus(
        sessionStatus: V2RuntimeStatus,
        load: AAPLoadState?,
        orderedTurns: [AapTurn]
    ) -> V2RuntimeStatus {
        if load?.state == "failed" || sessionStatus == .error { return .error }
        switch sessionStatus {
        case .running, .waiting, .waitingApproval:
            return sessionStatus
        default:
            return orderedTurns.last?.status == "error" ? .error : sessionStatus
        }
    }

    public func mapSelections(_ session: AapSession) -> [V2RuntimeSelectionScope: V2SelectionID?] {
        mapSelections(session.selections)
    }

    /// Maps a raw selection list (for example the answer of `set_selections`,
    /// which is not wrapped in a full `AapSession`).
    public func mapSelections(_ selections: [AAPSelection]) -> [V2RuntimeSelectionScope: V2SelectionID?] {
        var result: [V2RuntimeSelectionScope: V2SelectionID?] = [:]
        for selection in selections {
            let scope = V2RuntimeSelectionScope(rawValue: selectionScopeKey(selection))
            if let value = selection.value?.stringValue {
                result[scope] = .some(value)
            } else if let values = selection.values, !values.isEmpty {
                result[scope] = .some(values.joined(separator: ","))
            } else if case let .bool(flag)? = selection.value {
                result[scope] = .some(flag ? "true" : "false")
            }
        }
        return result
    }

    // MARK: - Timeline

    public func mapTimelineItems(
        sessionID: String,
        turns: [AapTurn],
        slots: [AapSlotSummary] = [],
        sessionUpdatedAt: String,
        parentItemID: String? = nil,
        slotAux: AapSlotAux = AapSlotAux()
    ) -> [V2TimelineItem] {
        let byDispatch = dispatchSlotByItemID(slots)
        var items: [V2TimelineItem] = []
        var lastIndexByTurn: [String: Int] = [:]
        for entry in orderedItems(turns) {
            guard let mapped = mapTimelineItem(
                entry.item,
                turn: entry.turn,
                sessionID: sessionID,
                dispatchSlot: dispatchSlot(for: entry.item, in: byDispatch),
                sessionUpdatedAt: sessionUpdatedAt,
                orderSeq: entry.orderSeq,
                parentItemID: parentItemID,
                slots: slots,
                slotAux: slotAux
            ) else { continue }
            items.append(mapped)
            lastIndexByTurn[entry.turn.id] = items.count - 1
        }
        // An interrupted turn carries its durable stop marker on its last main
        // row (`content.turnInterrupted`), the shape the client's interrupted
        // notice anchors to. The adapter keeps `turn.status = "interrupted"` on
        // both the live end and the rebuilt history, so the marker survives a
        // reload and reaches every device that reads the snapshot.
        for turn in turns where turn.status == "interrupted" {
            guard let index = lastIndexByTurn[turn.id] else { continue }
            items[index] = markingTurnInterrupted(items[index])
        }
        return items
    }

    /// One slot-timeline item from a live `item_upsert`, mapped as a child row
    /// of `parentItemID`. `turnSeq` is the slot turn's own seq (it pins the
    /// row's order block; the slot band keeps it apart from main-timeline rows).
    public func mapSlotItem(
        _ item: AapTimelineItem,
        turnID: String,
        turnSeq: Int,
        sessionID: String,
        parentItemID: String
    ) -> V2TimelineItem? {
        let turn = AapTurn(
            id: turnID,
            stableID: nil,
            seq: turnSeq,
            status: "running",
            startedAt: "",
            endedAt: nil,
            error: nil,
            checkpoint: nil,
            items: [item],
            ext: nil
        )
        return mapTimelineItems(
            sessionID: sessionID,
            turns: [turn],
            sessionUpdatedAt: Date().ISO8601Format(),
            parentItemID: parentItemID
        ).first
    }

    /// Rebuilds an item with `content.turnInterrupted = true` (and its content
    /// hash refreshed) — the anchor the client's interrupted notice reads.
    private func markingTurnInterrupted(_ item: V2TimelineItem) -> V2TimelineItem {
        guard case .object(var raw) = item.raw else { return item }
        var content = raw["content"]?.objectValue ?? [:]
        if content["turnInterrupted"]?.boolValue == true { return item }
        content["turnInterrupted"] = .bool(true)
        raw["content"] = .object(content)
        raw["contentHash"] = .string(StableContentHash.hash(.object(content)))
        return (try? V2TimelineItem(json: .object(raw))) ?? item
    }

    /// Maps one AAP item in the context of its turn. Live `item_upsert`
    /// frames use this O(1) path instead of re-mapping the whole turn.
    ///
    /// Pass `slots` so a dispatch tool call renders as its subagent slot's
    /// card, exactly as the full-snapshot path does.
    public func mapTimelineItem(
        _ item: AapTimelineItem,
        turn: AapTurn,
        sessionID: String,
        slots: [AapSlotSummary] = [],
        sessionUpdatedAt: String,
        slotAux: AapSlotAux = AapSlotAux()
    ) -> V2TimelineItem? {
        mapTimelineItem(
            item,
            turn: turn,
            sessionID: sessionID,
            dispatchSlot: dispatchSlot(for: item, in: dispatchSlotByItemID(slots)),
            sessionUpdatedAt: sessionUpdatedAt,
            orderSeq: AapSnapshotMapper.orderSeq(turnSeq: turn.seq, itemSeq: item.seq),
            slots: slots,
            slotAux: slotAux
        )
    }

    /// The subagent/task slots a dispatch tool call stands for, keyed by the
    /// id of that call. Upstream v3 turns a tool item whose child slot names
    /// it into the slot's subagent card at the call's own position
    /// (`web-v3/lib/aap/timeline-adapter.ts` `mapAapItemToMessage`), so the
    /// card sits where the agent was dispatched instead of at the turn's end.
    /// First slot per anchor wins, matching the upstream `.find`.
    private func dispatchSlotByItemID(_ slots: [AapSlotSummary]) -> [String: AapSlotSummary] {
        var byAnchor: [String: AapSlotSummary] = [:]
        for slot in slots where slot.role == "subagent" || slot.role == "task" {
            guard let anchor = AapExtKeys.dispatchItemID(in: slot.ext) ?? slot.parentItemID else { continue }
            if byAnchor[anchor] == nil { byAnchor[anchor] = slot }
        }
        return byAnchor
    }

    private func dispatchSlot(
        for item: AapTimelineItem,
        in byAnchor: [String: AapSlotSummary]
    ) -> AapSlotSummary? {
        guard item.type == "tool" else { return nil }
        if let slot = byAnchor[item.id] { return slot }
        if let stableID = item.stableID, !stableID.isEmpty { return byAnchor[stableID] }
        return nil
    }

    // MARK: - Capabilities

    public func mapCapabilities(session: AapSession) -> V2RuntimeCapabilitySnapshot {
        let hasUsage = session.usage.map {
            $0.contextUsedTokens != nil || $0.contextLimitTokens != nil
        } ?? false
        return mapCapabilities(
            runtime: session.agent.id,
            sessionID: session.id,
            caps: session.capabilities,
            selections: session.selections,
            hasCommands: !session.commands.isEmpty,
            hasUsage: hasUsage,
            perTaskStopAffordance: session.ext?[AapExtKeys.perTaskStopAffordanceKey]?.boolValue
        )
    }

    /// Maps `aap.v1.Agents/inspect_context` capabilities (no session exists yet;
    /// `sessionID` is nil until the session is created).
    public func mapAgentCapabilities(
        agentID: String,
        capabilities: [String: AAPCapabilityState],
        selections: [AAPSelection],
        hasCommands: Bool,
        hasUsage: Bool = false
    ) -> V2RuntimeCapabilitySnapshot {
        mapCapabilities(
            runtime: agentID,
            sessionID: nil,
            caps: capabilities,
            selections: selections,
            hasCommands: hasCommands,
            hasUsage: hasUsage
        )
    }

    private func mapCapabilities(
        runtime: String,
        sessionID: String?,
        caps: [String: AAPCapabilityState],
        selections: [AAPSelection],
        hasCommands: Bool,
        hasUsage: Bool,
        perTaskStopAffordance: Bool? = nil
    ) -> V2RuntimeCapabilitySnapshot {
        var capabilities: [V2RuntimeCapability] = []

        func append(
            _ id: String,
            state: AAPCapabilityState?,
            scope: V2CapabilityScope = .session,
            parameters: JSONValue = .object([:])
        ) {
            guard let state else { return }
            let supported = state.supported
            let available = supported && state.available
            let allowed = supported && available
            capabilities.append(V2RuntimeCapability(
                capabilityId: id,
                version: "1",
                scope: scope,
                runtime: runtime,
                sessionId: sessionID,
                supported: supported,
                available: available,
                allowed: allowed,
                unavailableReason: state.reason,
                parameters: parameters
            ))
        }

        append("session.send_message", state: caps["send"])
        let steerAttachments = (caps["input_file"]?.supported ?? false) || (caps["input_image"]?.supported ?? false)
        append(
            "session.steer",
            state: caps["steer"],
            parameters: .object(["attachments": .bool(steerAttachments)])
        )
        append("session.queue", state: caps["queue"])
        append("session.interrupt", state: caps["interrupt"])
        // The per-task stop affordance is a session ext flag: the adapter
        // declares whether a task can be stopped on its own. Absent means the
        // runtime does not declare it, so no control is offered.
        if let perTaskStopAffordance {
            capabilities.append(V2RuntimeCapability(
                capabilityId: "session.subagent_control",
                version: "1",
                scope: .session,
                runtime: runtime,
                sessionId: sessionID,
                supported: true,
                available: perTaskStopAffordance,
                allowed: perTaskStopAffordance,
                unavailableReason: perTaskStopAffordance ? nil : "not_available",
                parameters: .object([:])
            ))
        }
        append("session.rename", state: caps["rename"])
        append("session.delete", state: caps["delete"])
        append("session.fork", state: caps["fork"])
        append("session.rewind", state: caps["rewind"])
        append("session.set_selections", state: caps["set_selections"])
        let runCommandState = caps["run_command"]
            ?? (hasCommands ? AAPCapabilityState(supported: true, available: true) : nil)
        append("session.commands", state: runCommandState)

        if caps["input_file"] != nil || caps["input_image"] != nil || caps["input_audio"] != nil {
            let inputStates = ["input_file", "input_image", "input_audio"].compactMap { caps[$0] }
            let supported = inputStates.contains { $0.supported }
            let available = inputStates.contains { $0.supported && $0.available }
            let reason = inputStates.first(where: { $0.supported && !$0.available })?.reason
            let parameters: JSONValue = .object([
                "file": .bool(caps["input_file"]?.supported ?? false),
                "image": .bool(caps["input_image"]?.supported ?? false),
                "audio": .bool(caps["input_audio"]?.supported ?? false),
            ])
            capabilities.append(V2RuntimeCapability(
                capabilityId: "runtime.attachment",
                version: "1",
                scope: .runtime,
                runtime: runtime,
                sessionId: sessionID,
                supported: supported,
                available: available,
                allowed: supported && available,
                unavailableReason: available ? nil : reason,
                parameters: parameters
            ))
        }

        capabilities.append(V2RuntimeCapability(
            capabilityId: "session.context_usage",
            version: "1",
            scope: .session,
            runtime: runtime,
            sessionId: sessionID,
            supported: hasUsage,
            available: hasUsage,
            allowed: hasUsage,
            unavailableReason: nil,
            parameters: .object([:])
        ))

        if selections.contains(where: { selectionScopeKey($0) == "model" }) {
            capabilities.append(V2RuntimeCapability(
                capabilityId: "catalog.model",
                version: "1",
                scope: .runtime,
                runtime: runtime,
                sessionId: sessionID,
                supported: true,
                available: true,
                allowed: true,
                unavailableReason: nil,
                parameters: .object([:])
            ))
        }
        if selections.contains(where: { selectionScopeKey($0) == "permission" }) {
            capabilities.append(V2RuntimeCapability(
                capabilityId: "catalog.permission",
                version: "1",
                scope: .runtime,
                runtime: runtime,
                sessionId: sessionID,
                supported: true,
                available: true,
                allowed: true,
                unavailableReason: nil,
                parameters: .object([:])
            ))
        }

        return V2RuntimeCapabilitySnapshot(revision: 1, capabilities: capabilities)
    }

    // MARK: - Usage

    public func mapUsage(_ session: AapSession) -> V2ContextUsage? {
        guard let usage = session.usage,
              usage.contextUsedTokens != nil || usage.contextLimitTokens != nil else {
            return nil
        }
        let model = session.selections
            .first(where: { selectionScopeKey($0) == "model" })?
            .value?.stringValue
        return V2ContextUsage(
            runtime: session.agent.id,
            totalTokens: usage.contextUsedTokens ?? 0,
            model: model,
            maxTokens: usage.contextLimitTokens,
            percentage: nil,
            detail: "summary",
            source: "runtime",
            measuredAt: session.updatedAt,
            categories: [],
            mcpTools: [],
            memoryFiles: [],
            agents: [],
            skills: []
        )
    }

    public func mapContextUsage(_ usage: AapContextUsage, session: AapSession) -> V2ContextUsage {
        let model = usage.model ?? session.selections
            .first(where: { selectionScopeKey($0) == "model" })?
            .value?.stringValue
        let maxTokens = usage.maxTokens.flatMap { $0 > 0 ? $0 : nil }
        return V2ContextUsage(
            runtime: session.agent.id,
            totalTokens: max(0, usage.totalTokens),
            model: model,
            maxTokens: maxTokens,
            percentage: usage.percentage,
            detail: usage.detail ?? "summary",
            source: usage.source ?? "runtime",
            measuredAt: usage.measuredAt ?? session.updatedAt,
            categories: usage.categories.map {
                V2ContextUsageCategory(name: $0.name, tokens: max(0, $0.tokens), kind: $0.kind)
            },
            mcpTools: usage.mcpTools.map {
                V2ContextUsageMcpTool(name: $0.name, serverName: $0.serverName, tokens: max(0, $0.tokens))
            },
            memoryFiles: usage.memoryFiles.map {
                V2ContextUsageMemoryFile(path: $0.path, tokens: max(0, $0.tokens), type: $0.type)
            },
            agents: usage.agents.map {
                V2ContextUsageAgent(agentType: $0.agentType, tokens: max(0, $0.tokens), source: $0.source)
            },
            skills: usage.skills.map {
                V2ContextUsageSkill(
                    name: $0.name,
                    tokens: max(0, $0.tokens),
                    source: $0.source,
                    pluginName: $0.pluginName
                )
            }
        )
    }

    // MARK: - Interactions

    public func mapInteraction(
        _ interaction: AapInteraction,
        sessionID: String,
        slots: [AapSlotSummary] = [],
        slotDocuments: [String: String] = [:]
    ) -> AapMappedInteraction {
        let planText = resolvePlanText(interaction, slots: slots, slotDocuments: slotDocuments)
        let notice = mapNotice(interaction, sessionID: sessionID, planText: planText, slots: slots)
        let approval = mapApproval(interaction, sessionID: sessionID, planText: planText)
        return AapMappedInteraction(notice: notice, approval: approval)
    }

    // MARK: - Slots / active SubAgent cards

    public func mapActiveAgentCards(
        sessionID: String,
        slots: [AapSlotSummary],
        turns: [AapTurn] = [],
        sessionUpdatedAt: String = "",
        confirmedAt: Date = Date()
    ) -> [V2ActiveAgentCard] {
        let ordered = orderedItems(turns)
        var parentOrder: [String: Int] = [:]
        var dispatchEntry: [String: OrderedItemEntry] = [:]
        for entry in ordered {
            parentOrder[entry.item.id] = entry.orderSeq
            if let stableID = entry.item.stableID, !stableID.isEmpty {
                parentOrder[stableID] = entry.orderSeq
            }
            if entry.item.type == "tool" {
                dispatchEntry[entry.item.id] = entry
                if let stableID = entry.item.stableID, !stableID.isEmpty {
                    dispatchEntry[stableID] = entry
                }
            }
        }
        let placedSlots = dispatchSlotByItemID(slots)
        let maxOrderSeq = ordered.last?.orderSeq ?? 0
        var fallbackOffset = 1
        var cards: [V2ActiveAgentCard] = []
        for slot in slots where slot.role == "subagent" || slot.role == "task" {
            // A nested subagent is attributed to the top-level card it runs
            // under: it renders inside that card's panel as a child row
            // (`mapSettledSlotItems`), never as a top-level card of its own
            // (the live sidecar holds top-level cards only).
            guard AapExtKeys.parentSlotID(in: slot.ext) == nil else { continue }
            let status = mapSlotStatus(slot.status)
            guard status != .done && status != .failed && status != .interrupted else { continue }
            // A top-level subagent no longer names a parent item; its dispatch
            // tool call (`claude/dispatch_item_id`, or the wire
            // `parent_item_id` ACP/Antigravity send) is where the card belongs.
            let anchor = AapExtKeys.dispatchItemID(in: slot.ext) ?? slot.parentItemID
            let item: V2TimelineItem?
            if let anchor, placedSlots[anchor]?.id == slot.id,
               let entry = dispatchEntry[anchor], case let .tool(tool) = entry.item.payload {
                // The same row the timeline renders in place of the dispatch
                // call (identity, content and timestamps all shared), so the
                // sidecar and the window never disagree about one card.
                item = mapDispatchSlotItem(
                    entry.item, tool: tool, turn: entry.turn, slot: slot,
                    sessionID: sessionID, sessionUpdatedAt: sessionUpdatedAt,
                    orderSeq: entry.orderSeq
                )
            } else {
                let orderSeq = anchor.flatMap { parentOrder[$0] } ?? (maxOrderSeq + fallbackOffset)
                fallbackOffset += 1
                let updatedAt = slot.updatedAt.isEmpty ? sessionUpdatedAt : slot.updatedAt
                item = makeSlotItem(
                    sessionID: sessionID,
                    slot: slot,
                    status: status,
                    orderSeq: orderSeq,
                    updatedAt: updatedAt,
                    isActive: true
                )
            }
            guard let item else { continue }
            cards.append(V2ActiveAgentCard(item: item, confirmedAt: confirmedAt))
        }
        return cards
    }

    /// Subagent/task slots that reached a terminal state but have no dispatch
    /// call row in the window to become, as settled card rows in their turn's
    /// band — plus the nested subagents, whose dispatch call lives in the
    /// parent slot's timeline rather than this window. A slot whose dispatch
    /// call is loaded is already that call's card row (`mapTimelineItems`
    /// renders the call as its slot card, upstream v3's subagent part), so it
    /// is skipped here.
    ///
    /// A nested subagent attaches to the top-level card it runs under
    /// (`claude/parent_slot_id`, followed to the top of the chain because v1
    /// renders one layer): its row carries `content.parentItemId` = that
    /// card's row id, so the card's panel shows it as a child row while the
    /// main timeline and the capsule ignore it. Its row id is the dispatch
    /// tool call the nested slot links, matching the row the parent's
    /// on-demand page draws for that call. A nested row is emitted while it
    /// runs too, so the panel follows it live.
    ///
    /// A slot whose dispatch call and parent turn are both outside the loaded
    /// window produces no row: its place in the timeline is in a turn the
    /// reader has not loaded, and parking it after the window put finished
    /// subagents below the newest messages (b11: a "ran 11 agents" row at the
    /// bottom of a turn that never dispatched them). The row appears in its
    /// turn once that page is loaded.
    public func mapSettledSlotItems(
        sessionID: String,
        slots: [AapSlotSummary],
        turns: [AapTurn],
        sessionUpdatedAt: String
    ) -> [V2TimelineItem] {
        let ordered = orderedItems(turns)
        // The calls that become slot cards in `mapTimelineItems`: keyed exactly
        // the way that pass matches them (tool items, first slot per anchor),
        // so the two never disagree about which slot is already placed.
        var callIDs: Set<String> = []
        for entry in ordered where entry.item.type == "tool" {
            callIDs.insert(entry.item.id)
            if let stableID = entry.item.stableID, !stableID.isEmpty { callIDs.insert(stableID) }
        }
        let byAnchor = dispatchSlotByItemID(slots)
        let placedSlotIDs = Set(byAnchor.filter { callIDs.contains($0.key) }.map(\.value.id))
        // Every settled row of one turn shares that turn's band as its counter
        // key, whether it was placed through its dispatch call or through
        // `parent_turn_id`: keying the call's own sequence and the turn's band
        // separately could hand two rows the same order sequence.
        var turnBandByItemID: [String: Int] = [:]
        for entry in ordered {
            let band = AapSnapshotMapper.orderSeq(turnSeq: entry.turn.seq, itemSeq: 0)
            turnBandByItemID[entry.item.id] = band
            if let stableID = entry.item.stableID, !stableID.isEmpty {
                turnBandByItemID[stableID] = band
            }
        }
        var turnSeqByID: [String: Int] = [:]
        for turn in turns { turnSeqByID[turn.id] = turn.seq }
        var usedInBand: [Int: Int] = [:]
        var rows: [V2TimelineItem] = []
        for slot in slots where slot.role == "subagent" || slot.role == "task" {
            guard !placedSlotIDs.contains(slot.id) else { continue }
            let status = mapSlotStatus(slot.status)
            let nestedParent = AapExtKeys.parentSlotID(in: slot.ext)
            let isActive = status != .done && status != .failed && status != .interrupted
            // A top-level fallback card is terminal only: while a top-level
            // slot runs it is a live sidecar card (`mapActiveAgentCards`).
            if nestedParent == nil {
                guard !isActive else { continue }
            }
            let anchor = AapExtKeys.dispatchItemID(in: slot.ext) ?? slot.parentItemID
            let band: Int?
            var nestedParentRowID: String?
            if nestedParent != nil {
                if let placement = nestedPlacement(
                    for: slot, slots: slots, turns: turns,
                    byAnchor: byAnchor, turnSeqByID: turnSeqByID
                ) {
                    band = placement.band
                    nestedParentRowID = placement.parentRowID
                } else {
                    band = nil
                    nestedParentRowID = nestedParent
                }
            } else if let anchor, let anchorBand = turnBandByItemID[anchor] {
                band = anchorBand
            } else if let turnID = slot.parentTurnID, let turnSeq = turnSeqByID[turnID] {
                band = AapSnapshotMapper.orderSeq(turnSeq: turnSeq, itemSeq: 0)
            } else {
                band = nil
            }
            // Not loaded yet: no row, rather than one in the wrong place.
            guard let band else { continue }
            // Fallback rows stay in their turn's band, after its rows: no turn
            // comes close to `settledSlotBand` item seqs, so the card sits in
            // the right turn without colliding.
            let index = usedInBand[band, default: 0]
            usedInBand[band] = index + 1
            let updatedAt = slot.updatedAt.isEmpty ? sessionUpdatedAt : slot.updatedAt
            let nestedRowID: String? = nestedParent == nil ? nil : (anchor ?? slot.id)
            guard let item = makeSlotItem(
                sessionID: sessionID,
                slot: slot,
                status: status,
                orderSeq: band + Self.settledSlotBand + index,
                itemID: nestedRowID,
                updatedAt: updatedAt,
                isActive: isActive,
                nestedParentRowID: nestedParentRowID
            ) else { continue }
            rows.append(item)
        }
        return rows
    }

    /// Where a nested slot's card row hangs: the top-level card it runs under
    /// (v1 renders one layer, so deeper nesting flattens onto that card) and
    /// the turn band the row settles in. When the parent summary is gone its
    /// raw id is kept and the slot's own turn is the only band left; nil when
    /// no ancestor exists and no turn can place it.
    private func nestedPlacement(
        for slot: AapSlotSummary,
        slots: [AapSlotSummary],
        turns: [AapTurn],
        byAnchor: [String: AapSlotSummary],
        turnSeqByID: [String: Int]
    ) -> (parentRowID: String, band: Int?)? {
        let slotByID = Dictionary(slots.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<String> = [slot.id]
        var current = slot
        var ancestor: AapSlotSummary?
        for _ in 0..<16 {
            guard let parentID = AapExtKeys.parentSlotID(in: current.ext), !parentID.isEmpty else { break }
            guard seen.insert(parentID).inserted, let next = slotByID[parentID] else {
                let band = slot.parentTurnID.flatMap { turnSeqByID[$0] }
                    .map { AapSnapshotMapper.orderSeq(turnSeq: $0, itemSeq: 0) }
                return (parentID, band)
            }
            ancestor = next
            current = next
        }
        guard let ancestor else { return nil }
        let rowID = slotCardRowID(ancestor, turns: turns, byAnchor: byAnchor)
        let band = slotBand(ancestor, turns: turns, byAnchor: byAnchor, turnSeqByID: turnSeqByID)
        return (rowID, band)
    }

    /// The row id a top-level subagent slot's card renders as in this window:
    /// the dispatch call's row when that call is loaded and takes the slot,
    /// otherwise the slot-id fallback row.
    private func slotCardRowID(
        _ slot: AapSlotSummary,
        turns: [AapTurn],
        byAnchor: [String: AapSlotSummary]
    ) -> String {
        if let anchor = AapExtKeys.dispatchItemID(in: slot.ext) ?? slot.parentItemID,
           byAnchor[anchor]?.id == slot.id {
            for turn in turns {
                if let item = turn.items.first(where: {
                    $0.id == anchor || (($0.stableID ?? "").isEmpty == false && $0.stableID == anchor)
                }) {
                    return Self.mappedItemID(item)
                }
            }
        }
        return slot.id
    }

    /// The turn band a top-level slot's card sits in: its loaded dispatch
    /// call's turn, else its declared parent turn.
    private func slotBand(
        _ slot: AapSlotSummary,
        turns: [AapTurn],
        byAnchor: [String: AapSlotSummary],
        turnSeqByID: [String: Int]
    ) -> Int? {
        if let anchor = AapExtKeys.dispatchItemID(in: slot.ext) ?? slot.parentItemID,
           byAnchor[anchor]?.id == slot.id {
            for turn in turns where turn.items.contains(where: {
                $0.id == anchor || (($0.stableID ?? "").isEmpty == false && $0.stableID == anchor)
            }) {
                return AapSnapshotMapper.orderSeq(turnSeq: turn.seq, itemSeq: 0)
            }
        }
        if let turnID = slot.parentTurnID, let seq = turnSeqByID[turnID] {
            return AapSnapshotMapper.orderSeq(turnSeq: seq, itemSeq: 0)
        }
        return nil
    }

    /// Offset inside a turn's order band for settled slot cards: high enough
    /// to follow every real item seq of that turn, below the 1_000_000 stride.
    static let settledSlotBand = 900_000

    // MARK: - Private helpers

    private struct OrderedItemEntry {
        let turn: AapTurn
        let item: AapTimelineItem
        let orderSeq: Int
    }

    private struct MappedItemPayload {
        let type: String
        let role: String?
        let status: String
        let content: JSONValue
    }

    private func sortedTurns(_ turns: [AapTurn]) -> [AapTurn] {
        turns.enumerated().sorted { lhs, rhs in
            if lhs.element.seq != rhs.element.seq { return lhs.element.seq < rhs.element.seq }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private func orderedItems(_ turns: [AapTurn]) -> [OrderedItemEntry] {
        var result: [OrderedItemEntry] = []
        for turn in sortedTurns(turns) {
            let items = turn.items.enumerated().sorted { lhs, rhs in
                if lhs.element.seq != rhs.element.seq { return lhs.element.seq < rhs.element.seq }
                return lhs.offset < rhs.offset
            }.map(\.element)
            for item in items {
                result.append(OrderedItemEntry(
                    turn: turn,
                    item: item,
                    orderSeq: AapSnapshotMapper.orderSeq(turnSeq: turn.seq, itemSeq: item.seq)
                ))
            }
        }
        return result
    }

    private func selectionScopeKey(_ selection: AAPSelection) -> String {
        let role = selection.role.lowercased()
        let id = selection.id.lowercased()
        if role == "mode" || role == "permission" || id == "mode" || id == "permission" { return "permission" }
        if role == "model" || id == "model" { return "model" }
        if role == "effort" || id == "effort" { return "effort" }
        return selection.role.isEmpty ? selection.id : selection.role
    }

    private func itemUpdatedAt(turn: AapTurn, sessionUpdatedAt: String) -> String {
        if let ended = turn.endedAt, !ended.isEmpty { return ended }
        if !turn.startedAt.isEmpty { return turn.startedAt }
        return sessionUpdatedAt
    }

    private func mapTimelineItem(
        _ item: AapTimelineItem,
        turn: AapTurn,
        sessionID: String,
        dispatchSlot slot: AapSlotSummary?,
        sessionUpdatedAt: String,
        orderSeq: Int,
        parentItemID: String? = nil,
        slots: [AapSlotSummary] = [],
        slotAux: AapSlotAux = AapSlotAux()
    ) -> V2TimelineItem? {
        if let slot, case let .tool(tool) = item.payload {
            return mapDispatchSlotItem(
                item,
                tool: tool,
                turn: turn,
                slot: slot,
                sessionID: sessionID,
                sessionUpdatedAt: sessionUpdatedAt,
                orderSeq: orderSeq
            )
        }
        let payload = item.payload
        let mapped = mapPayload(item, payload: payload, turn: turn, slots: slots, slotAux: slotAux)
        // A slot timeline's rows are one subagent card's child rows: stamp the
        // card row they belong to (`content.parentItemId`, the v2 child-row
        // convention) so the SubAgent panel's lineage filter picks them up.
        // The hash covers the stamped content, like the interrupted marker.
        var content = mapped.content
        if let parentItemID, !parentItemID.isEmpty, case let .object(rawContent) = content {
            var stamped = rawContent
            stamped["parentItemId"] = .string(parentItemID)
            content = .object(stamped)
        }
        let itemID = item.stableID.flatMap { $0.isEmpty ? nil : $0 } ?? item.id
        // A slot timeline's rows sit in the upper half of their slot turn's
        // order block so they never tie a main-timeline row of the same turn.
        let effectiveOrderSeq: Int = {
            guard let parentItemID, !parentItemID.isEmpty else { return orderSeq }
            return orderSeq + AapSnapshotMapper.slotChildOrderOffset
        }()
        var source: [String: JSONValue] = [
            "turnId": .string(turn.id),
            "turnSeq": .number(Double(turn.seq)),
            "itemSeq": .number(Double(item.seq)),
            "itemType": .string(item.type),
            "rawType": .string(item.type),
            // The row's own item id (the `nativeItemId` of the AA wire): the
            // Code planner's group key falls back to it when a runtime
            // declares no assistant message id.
            "itemId": .string(itemID),
        ]
        if let stableID = item.stableID, !stableID.isEmpty { source["stableId"] = .string(stableID) }
        // Ordering hints the Claude adapter declares on an assistant message's
        // blocks (`afield/native_message_id`, `afield/content_block_index`,
        // `afield/content_block_index_source`). Promoted into `source` so the
        // Code page groups one message's rows (`nativeMessageId ?? itemId`) and
        // keeps the message's real block order when every row of the group
        // declares a trustworthy (`source == "message"`) unique index; without
        // one it keeps the RBT fallback. The raw ext stays too.
        if let native = item.ext?["afield/native_message_id"]?.stringValue, !native.isEmpty {
            source["nativeMessageId"] = .string(native)
        }
        if let blockIndex = item.ext?["afield/content_block_index"]?.intValue {
            source["contentBlockIndex"] = .number(Double(blockIndex))
        }
        if let origin = item.ext?["afield/content_block_index_source"]?.stringValue, !origin.isEmpty {
            source["contentBlockIndexSource"] = .string(origin)
        }
        if let ext = item.ext { source["ext"] = .object(ext) }
        if case let .user(clientMsgID, _, _) = payload {
            if let clientMsgID { source["clientMessageId"] = .string(clientMsgID) }
        }
        let createdAt = turn.startedAt.isEmpty ? sessionUpdatedAt : turn.startedAt
        let updatedAt = itemUpdatedAt(turn: turn, sessionUpdatedAt: sessionUpdatedAt)
        let completedAt: String? = {
            guard turn.status != "running", let ended = turn.endedAt, !ended.isEmpty else { return nil }
            return ended
        }()
        var object: [String: JSONValue] = [
            "id": .string(itemID),
            "sessionId": .string(sessionID),
            "turnId": .string(turn.id),
            "type": .string(mapped.type),
            "status": .string(mapped.status),
            "content": content,
            "source": .object(source),
            "orderSeq": .number(Double(effectiveOrderSeq)),
            "revision": .number(1),
            "contentHash": .string(StableContentHash.hash(content)),
            "updatedSeq": .number(Double(effectiveOrderSeq)),
            "createdAt": .string(createdAt),
            "updatedAt": .string(updatedAt),
        ]
        if let role = mapped.role { object["role"] = .string(role) }
        if let completedAt { object["completedAt"] = .string(completedAt) }
        return try? V2TimelineItem(json: .object(object))
    }

    /// A dispatch tool call whose slot is known renders as the slot's subagent
    /// card at the call's own position — upstream v3 replaces the tool item
    /// with a `subagent` part (`web-v3/lib/aap/timeline-adapter.ts`
    /// `mapAapItemToMessage`). Keeping the call as a generic tool row and
    /// adding the settled card at the end of the turn showed the subagents
    /// after the final reply ("运行了 3 个智能体" at the bottom of a turn that
    /// dispatched them mid-turn). The status comes from the slot, which is
    /// the truth for the run: the dispatch call itself succeeds as soon as the
    /// agent starts.
    private func mapDispatchSlotItem(
        _ item: AapTimelineItem,
        tool: AapToolItem,
        turn: AapTurn,
        slot: AapSlotSummary,
        sessionID: String,
        sessionUpdatedAt: String,
        orderSeq: Int
    ) -> V2TimelineItem? {
        let status = mapSlotStatus(slot.status)
        let isActive = status != .done && status != .failed && status != .interrupted
        let createdAt = turn.startedAt.isEmpty ? sessionUpdatedAt : turn.startedAt
        let updatedAt = slot.updatedAt.isEmpty
            ? itemUpdatedAt(turn: turn, sessionUpdatedAt: sessionUpdatedAt)
            : slot.updatedAt
        return makeSlotItem(
            sessionID: sessionID,
            slot: slot,
            status: status,
            orderSeq: orderSeq,
            itemID: Self.mappedItemID(item),
            createdAt: createdAt,
            updatedAt: updatedAt,
            isActive: isActive,
            dispatch: SlotDispatch(item: item, tool: tool, turn: turn)
        )
    }

    /// The row id a timeline item maps to: its stable id when it has one, else
    /// the wire item id. Shared by every path that must agree on row identity
    /// (a slot card replaces its dispatch call under the call's id).
    static func mappedItemID(_ item: AapTimelineItem) -> String {
        item.stableID.flatMap { $0.isEmpty ? nil : $0 } ?? item.id
    }

    /// Resolves a SubAgent card row id to the slot id `get_slot` takes.
    ///
    /// A card row that replaced its dispatch tool call carries the call's item
    /// id (upstream v3 keeps the tool item as the message and names the slot
    /// inside the part); a fallback row without a loaded call carries the slot
    /// id itself, which passes through unchanged.
    public static func slotID(
        forCardRowID cardID: String,
        slots: [AapSlotSummary],
        turns: [AapTurn]
    ) -> String {
        if slots.contains(where: { $0.id == cardID }) { return cardID }
        var rawItemID = cardID
        for turn in turns {
            if let item = turn.items.first(where: { mappedItemID($0) == cardID }) {
                rawItemID = item.id
                break
            }
        }
        if let slot = slots.first(where: {
            (AapExtKeys.dispatchItemID(in: $0.ext) ?? $0.parentItemID) == rawItemID
        }) {
            return slot.id
        }
        return cardID
    }

    /// The card row id a subagent slot renders as — the inverse of
    /// `slotID(forCardRowID:slots:turns:)`.
    ///
    /// The dispatch tool call the slot names (`claude/dispatch_item_id`, else
    /// the wire `parent_item_id`) is the card's row id; a fallback card without
    /// a dispatch call uses the slot id itself. Slot-timeline rows are stamped
    /// with this id in `content.parentItemId` so the SubAgent panel's lineage
    /// filter finds them.
    public static func cardRowID(for slot: AapSlotSummary, turns: [AapTurn]) -> String {
        guard let dispatch = AapExtKeys.dispatchItemID(in: slot.ext) ?? slot.parentItemID else {
            return slot.id
        }
        for turn in turns {
            if let item = turn.items.first(where: {
                $0.id == dispatch || (($0.stableID ?? "").isEmpty == false && $0.stableID == dispatch)
            }) {
                return mappedItemID(item)
            }
        }
        return dispatch
    }

    private func mapPayload(
        _ item: AapTimelineItem,
        payload: AapTimelineItemPayload,
        turn: AapTurn,
        slots: [AapSlotSummary] = [],
        slotAux: AapSlotAux = AapSlotAux()
    ) -> MappedItemPayload {
        switch payload {
        case let .user(_, command, parts):
            return MappedItemPayload(
                type: "message",
                role: "user",
                status: "done",
                content: mapMessageContent(parts: parts, command: command)
            )
        case let .message(parts):
            return MappedItemPayload(
                type: "message",
                role: "assistant",
                status: "done",
                content: mapMessageContent(parts: parts, command: nil)
            )
        case let .thinking(text, redacted):
            var content: [String: JSONValue] = [
                "kind": .string("reasoning"),
                "text": .string(text),
                "rawText": .string(text),
            ]
            if redacted { content["redacted"] = .bool(true) }
            return MappedItemPayload(type: "reasoning", role: "assistant", status: "done", content: .object(content))
        case let .tool(tool):
            var content = mapToolContent(tool, item: item)
            if let log = backgroundLog(for: item, slots: slots, slotAux: slotAux) {
                content = Self.mergingBackgroundLog(log, into: content)
            }
            return MappedItemPayload(
                type: "tool",
                role: "assistant",
                status: mapToolStatus(tool.status).rawValue,
                content: content
            )
        case let .slotRef(slotRef):
            if let slot = slots.first(where: { $0.id == slotRef.slotID }),
               slot.kind == "checklist",
               let entries = slotAux.checklists[slotRef.slotID] {
                return mapChecklistSlotRef(slotRef, slot: slot, entries: entries)
            }
            let content: [String: JSONValue] = [
                "kind": .string("slot_ref"),
                "title": .string(slotRef.title),
                "text": .string(slotRef.title),
                "slotId": .string(slotRef.slotID),
                "role": .string(slotRef.role ?? "other"),
                "variant": .string("slot"),
            ]
            return MappedItemPayload(type: "marker", role: nil, status: "done", content: .object(content))
        case let .notice(notice):
            return mapNoticeItem(notice)
        case let .custom(type, title, data):
            let content: [String: JSONValue] = [
                "kind": .string(type),
                "title": .string(title),
                "data": data,
            ]
            return MappedItemPayload(type: "unknown", role: nil, status: "done", content: .object(content))
        case let .unknown(raw):
            let content: [String: JSONValue] = [
                "kind": .string(item.type),
                "raw": raw,
            ]
            return MappedItemPayload(type: "unknown", role: nil, status: "done", content: .object(content))
        }
    }

    /// A `slot_ref` item that names a checklist slot: the ACP/Antigravity plan
    /// update row. Mapped to the existing todo tool row (`update_plan`) whose
    /// `input.todos` the Code tool-output view already renders, with the slot's
    /// entries as the list. Without fetched entries the row stays the plain
    /// `slot_ref` marker.
    private func mapChecklistSlotRef(
        _ slotRef: AapSlotRefItem,
        slot: AapSlotSummary,
        entries: [AAPChecklistEntry]
    ) -> MappedItemPayload {
        let title = !slot.title.isEmpty ? slot.title : slotRef.title
        let todos: [JSONValue] = entries.map { entry in
            .object([
                "id": .string(entry.id),
                "content": .string(entry.text),
                "status": .string(entry.status),
            ])
        }
        var content: [String: JSONValue] = [
            "kind": .string("todo"),
            "toolName": .string("update_plan"),
            "name": .string("update_plan"),
            "title": .string(title),
            "description": .string(title),
            "action": .string("invoke"),
            "slotId": .string(slotRef.slotID),
            "slotRole": .string(slotRef.role ?? slot.role),
            "todos": .array(todos),
            "input": .object(["todos": .array(todos)]),
        ]
        if let summary = slot.summary, !summary.isEmpty { content["summary"] = .string(summary) }
        return MappedItemPayload(
            type: "tool",
            role: "assistant",
            status: mapSlotStatus(slot.status).rawValue,
            content: .object(content)
        )
    }

    /// The log slot snapshot for the background task this tool call launched,
    /// when one was fetched: the log slot's `parent_item_id` names the tool
    /// call (Claude's background Bash call).
    private func backgroundLog(
        for item: AapTimelineItem,
        slots: [AapSlotSummary],
        slotAux: AapSlotAux
    ) -> AapLogSlotContent? {
        guard !slotAux.logs.isEmpty else { return nil }
        var ids: Set<String> = [item.id]
        if let stable = item.stableID, !stable.isEmpty { ids.insert(stable) }
        for slot in slots where slot.kind == "log" {
            guard let parent = slot.parentItemID, ids.contains(parent),
                  let log = slotAux.logs[slot.id] else { continue }
            return log
        }
        return nil
    }

    /// The background task's output appended to the tool row's own output (the
    /// v1 tool-output view renders `output`). A missing output becomes the log
    /// text; a structured output is never flattened to a guessed string — the
    /// log sits beside it under `backgroundLog` instead.
    static func mergingBackgroundLog(_ log: AapLogSlotContent, into content: JSONValue) -> JSONValue {
        guard case var .object(fields) = content else { return content }
        var logText = log.text
        if let code = log.exitCode {
            logText = logText.isEmpty ? "exit code: \(code)" : "\(logText)\n\nexit code: \(code)"
        }
        guard !logText.isEmpty else { return content }
        let existing = fields["output"]
        if existing == nil || existing?.isNull == true {
            fields["output"] = .string(logText)
        } else if let text = existing?.stringValue, !text.isEmpty {
            fields["output"] = .string("\(text)\n\n\(logText)")
        } else {
            fields["backgroundLog"] = .object([
                "text": .string(log.text),
                "exitCode": log.exitCode.map { .number(Double($0)) } ?? .null,
                "truncated": .bool(log.truncated == true),
            ])
            return .object(fields)
        }
        if let code = log.exitCode { fields["backgroundExitCode"] = .number(Double(code)) }
        if log.truncated == true { fields["backgroundLogTruncated"] = .bool(true) }
        return .object(fields)
    }

    private func mapNoticeItem(_ notice: AapNoticeItem) -> MappedItemPayload {
        if notice.kind == "compaction" || notice.kind == "compact" {
            var content: [String: JSONValue] = [
                "kind": .string("compact"),
                "title": .string(notice.title),
                "text": .string(notice.detail ?? notice.title),
            ]
            if let detail = notice.detail { content["detail"] = .string(detail) }
            return MappedItemPayload(type: "marker", role: nil, status: "done", content: .object(content))
        }
        var content: [String: JSONValue] = [
            "kind": .string(notice.kind == "error" ? "error" : "notice"),
            "noticeKind": .string(notice.kind),
            "title": .string(notice.title),
            "text": .string(notice.detail ?? notice.title),
        ]
        if let detail = notice.detail { content["detail"] = .string(detail) }
        return MappedItemPayload(
            type: "marker",
            role: nil,
            status: notice.kind == "error" ? "failed" : "done",
            content: .object(content)
        )
    }

    private func mapMessageContent(parts: [AAPContentPart], command: AAPCommandInvocation?) -> JSONValue {
        var texts: [String] = []
        var attachments: [JSONValue] = []
        var otherParts: [JSONValue] = []
        for part in parts {
            switch part {
            case let .text(text):
                texts.append(text)
            case let .snippet(text, language, sourcePath):
                texts.append(text)
                var raw: [String: JSONValue] = [
                    "type": .string("snippet"),
                    "text": .string(text),
                ]
                if let language { raw["language"] = .string(language) }
                if let sourcePath { raw["source_path"] = .string(sourcePath) }
                otherParts.append(.object(raw))
            case let .fileRef(path, label, startLine, endLine):
                var raw: [String: JSONValue] = [
                    "type": .string("file_ref"),
                    "path": .string(path),
                ]
                if let label { raw["label"] = .string(label) }
                if let startLine { raw["start_line"] = .number(Double(startLine)) }
                if let endLine { raw["end_line"] = .number(Double(endLine)) }
                otherParts.append(.object(raw))
                var attachment: [String: JSONValue] = [
                    "fileId": .string(path),
                    "path": .string(path),
                ]
                if let label { attachment["name"] = .string(label) }
                attachments.append(.object(attachment))
            case let .attachment(path, mediaType, name, sizeBytes):
                var raw: [String: JSONValue] = [
                    "type": .string("attachment"),
                    "path": .string(path),
                ]
                if let mediaType { raw["media_type"] = .string(mediaType) }
                if let name { raw["name"] = .string(name) }
                if let sizeBytes { raw["size_bytes"] = .number(Double(sizeBytes)) }
                otherParts.append(.object(raw))
                var attachment: [String: JSONValue] = [
                    "fileId": .string(path),
                    "path": .string(path),
                ]
                if let name { attachment["name"] = .string(name) }
                if let mediaType { attachment["mediaType"] = .string(mediaType) }
                if let sizeBytes { attachment["size"] = .number(Double(sizeBytes)) }
                attachments.append(.object(attachment))
            case let .unknown(raw):
                otherParts.append(JSONValue(mesh: raw))
            }
        }
        var content: [String: JSONValue] = [
            "kind": .string("markdown"),
            "format": .string("markdown"),
            "text": .string(texts.joined(separator: "\n\n")),
        ]
        if !attachments.isEmpty { content["attachments"] = .array(attachments) }
        if !otherParts.isEmpty { content["parts"] = .array(otherParts) }
        if let command { content["command"] = encodeJSON(command) }
        return .object(content)
    }

    private func mapToolContent(_ tool: AapToolItem, item: AapTimelineItem) -> JSONValue {
        let toolName = AapExtKeys.toolName(in: item.ext) ?? tool.title
        let wireKind = v2ToolKind(aapKind: tool.kind, toolName: toolName)
        var content: [String: JSONValue] = [
            "kind": .string(wireKind),
            "aapKind": .string(tool.kind),
            "aapStatus": .string(tool.status),
            "title": .string(tool.title),
            "name": .string(toolName),
            "toolName": .string(toolName),
        ]
        if let input = tool.input, input != .null { content["input"] = input }
        if let output = tool.output, output != .null { content["output"] = output }
        if let ext = item.ext {
            content["ext"] = .object(ext)
            // Line statistics are tri-state on the wire (`counted` / `skipped`
            // / `uncounted`). Only a counted result carries numbers; the other
            // two must reach the reader as the verdict it already knows
            // (`lineStat.skipped` / `lineStat.uncounted`), because a missing
            // `lineStat` makes the Code page fall back to prefix-counting the
            // row's pseudo diff — a guessed number for a case the runtime
            // refused to count. A `counted` state without both numbers is
            // treated as uncounted for the same reason. The raw state stays
            // under `lineStatState`.
            if let stat = ext[AapExtKeys.lineStatKey]?.objectValue {
                let kind = stat["kind"]?.stringValue
                if kind == "counted",
                   let added = stat["added"]?.intValue,
                   let removed = stat["removed"]?.intValue {
                    content["lineStat"] = .object([
                        "addedLineCount": .number(Double(added)),
                        "removedLineCount": .number(Double(removed)),
                    ])
                } else if kind == "skipped" {
                    content["lineStat"] = .object(["skipped": .bool(true)])
                } else {
                    content["lineStat"] = .object(["uncounted": .bool(true)])
                }
                content["lineStatState"] = .object(stat)
            }
        }
        if !tool.locations.isEmpty { content["locations"] = encodeJSON(tool.locations) }
        if !tool.diffs.isEmpty { content["diffs"] = encodeJSON(tool.diffs) }
        let inputObject = tool.input?.objectValue
        if wireKind == "command" {
            if let command = inputObject?["command"]?.stringValue ?? inputObject?["cmd"]?.stringValue {
                content["command"] = .string(command)
            }
        }
        if wireKind == "web_search" {
            if let query = inputObject?["query"]?.stringValue ?? inputObject?["q"]?.stringValue {
                content["query"] = .string(query)
            }
            if let url = inputObject?["url"]?.stringValue { content["url"] = .string(url) }
        }
        if wireKind == "mcp", toolName.hasPrefix("mcp__") {
            let components = toolName.components(separatedBy: "__")
            if components.count >= 3 {
                content["server"] = .string(components[1])
                content["tool"] = .string(components.dropFirst(2).joined(separator: "__"))
            }
        }
        if wireKind == "file_change" {
            content["changes"] = .array(mapFileChanges(
                tool: tool,
                toolName: toolName,
                aapKind: tool.kind,
                input: tool.input
            ))
        }
        return .object(content)
    }

    private func v2ToolKind(aapKind: String, toolName: String) -> String {
        switch aapKind {
        case "execute":
            return "command"
        case "edit", "write", "delete":
            return "file_change"
        case "mcp":
            return "mcp"
        case "fetch":
            return "web_search"
        case "search":
            let lower = toolName.lowercased()
            if lower.contains("websearch") || lower.contains("web_search")
                || lower.contains("webfetch") || lower.contains("web_fetch") {
                return "web_search"
            }
            return "tool_call"
        default:
            return "tool_call"
        }
    }

    private func mapToolStatus(_ raw: String) -> V2TimelineItemStatus {
        switch raw {
        case "pending": return .pending
        case "in_progress": return .running
        case "completed": return .done
        case "failed": return .failed
        default: return .unknown
        }
    }

    private func mapFileChanges(
        tool: AapToolItem,
        toolName: String,
        aapKind: String,
        input: JSONValue?
    ) -> [JSONValue] {
        let inputObject = input?.objectValue
        let fallbackPath = inputObject?["file_path"]?.stringValue
            ?? inputObject?["notebook_path"]?.stringValue
            ?? inputObject?["path"]?.stringValue
            ?? tool.locations.first?.path
            ?? ""
        let action: String
        switch aapKind {
        case "write": action = "add"
        case "delete": action = "delete"
        default: action = "update"
        }
        var changes: [JSONValue] = []
        for diff in tool.diffs {
            var entry: [String: JSONValue] = [
                "path": .string(diff.path),
                "action": .string(action),
                "toolName": .string(toolName),
            ]
            if let patch = unifiedDiff(path: diff.path, oldText: diff.oldText, newText: diff.newText) {
                entry["diff"] = .string(patch)
            }
            changes.append(.object(entry))
        }
        if changes.isEmpty, !fallbackPath.isEmpty {
            var entry: [String: JSONValue] = [
                "path": .string(fallbackPath),
                "action": .string(action),
                "toolName": .string(toolName),
            ]
            if aapKind == "write", let newText = inputObject?["content"]?.stringValue,
               let patch = unifiedDiff(path: fallbackPath, oldText: nil, newText: newText) {
                entry["diff"] = .string(patch)
            }
            changes.append(.object(entry))
        }
        return changes
    }

    private func unifiedDiff(path: String, oldText: String?, newText: String) -> String? {
        let oldLines = splitLines(oldText ?? "")
        let newLines = splitLines(newText)
        guard oldText != nil || !newLines.isEmpty else { return nil }
        let normalizedPath = String(path.drop(while: { $0 == "/" }))
        var lines: [String] = [
            "--- a/\(normalizedPath)",
            "+++ b/\(normalizedPath)",
            "@@ -1,\(oldLines.count) +1,\(newLines.count) @@",
        ]
        lines.append(contentsOf: oldLines.map { "-\($0)" })
        lines.append(contentsOf: newLines.map { "+\($0)" })
        return lines.joined(separator: "\n")
    }

    private func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    private func resolvePlanText(
        _ interaction: AapInteraction,
        slots: [AapSlotSummary],
        slotDocuments: [String: String]
    ) -> String? {
        if let slotID = interaction.slotID, let document = slotDocuments[slotID], !document.isEmpty {
            return document
        }
        if interaction.role == "plan_approval", let summary = nonEmpty(interaction.summary) {
            return summary
        }
        if let slotID = interaction.slotID,
           let slot = slots.first(where: { $0.id == slotID }),
           slot.kind == "document",
           let summary = nonEmpty(slot.summary) {
            return summary
        }
        return nil
    }

    private func mapApproval(
        _ interaction: AapInteraction,
        sessionID: String,
        planText: String?
    ) -> V2Approval? {
        guard interaction.role == "permission" || interaction.role == "plan_approval" else { return nil }
        var payload = encodeJSON(interaction)
        if let planText {
            var object = payload.objectValue ?? [:]
            object["plan"] = .string(planText)
            object["slotText"] = .string(planText)
            payload = .object(object)
        }
        return V2Approval(
            id: interaction.id,
            sessionId: sessionID,
            turnId: interaction.turnID,
            status: "open",
            kind: interaction.role,
            targetItemId: interaction.itemID,
            title: interaction.title,
            description: planText ?? interaction.summary,
            payload: payload,
            choices: interaction.actions.map(\.id),
            source: mapNoticeSource(interaction),
            createdAt: interaction.createdAt,
            resolvedAt: nil,
            updatedSeq: 0
        )
    }

    private func mapNotice(
        _ interaction: AapInteraction,
        sessionID: String,
        planText: String?,
        slots: [AapSlotSummary]
    ) -> V2RuntimeNotice {
        let severity: String
        switch interaction.role {
        case "permission", "plan_approval": severity = "warning"
        default: severity = "info"
        }
        let message = planText ?? nonEmpty(interaction.summary)
        var context: [String: JSONValue] = ["aapRole": .string(interaction.role)]
        if let turnID = interaction.turnID { context["turnId"] = .string(turnID) }
        if let itemID = interaction.itemID {
            context["itemId"] = .string(itemID)
            context["timelineItemId"] = .string(itemID)
        }
        if let slotID = interaction.slotID {
            context["slotId"] = .string(slotID)
            if let slot = slots.first(where: { $0.id == slotID }) {
                context["slotKind"] = .string(slot.kind)
                context["slotRole"] = .string(slot.role)
            }
        }
        if let planText { context["plan"] = .string(planText) }
        if let toolName = AapExtKeys.toolName(in: interaction.ext) {
            context["toolName"] = .string(toolName)
        }
        if let toolInput = AapExtKeys.toolInput(in: interaction.ext) {
            context["toolInput"] = toolInput
            if let object = toolInput.objectValue,
               let command = object["command"]?.stringValue ?? object["cmd"]?.stringValue {
                context["command"] = .string(command)
            }
        }
        var metadata: [String: JSONValue] = [
            "source": .string("aap"),
            "role": .string(interaction.role),
        ]
        if let ext = interaction.ext { metadata["ext"] = .object(ext) }
        if let badge = interaction.badge { metadata["badge"] = encodeJSON(badge) }
        if let metrics = interaction.metrics { metadata["metrics"] = encodeJSON(metrics) }
        let actions = interaction.actions.map {
            mapNoticeAction($0, role: interaction.role, actions: interaction.actions)
        }
        return V2RuntimeNotice(
            raw: encodeJSON(interaction),
            noticeId: interaction.id,
            type: "interaction",
            sessionId: sessionID,
            source: mapNoticeSource(interaction),
            title: interaction.title,
            message: message,
            severity: severity,
            status: .open,
            interactionType: mapInteractionType(interaction.role),
            blocking: interaction.blocking
                ? V2RuntimeNoticeBlocking(scope: "session", targetId: sessionID)
                : nil,
            responseRequired: !interaction.actions.isEmpty,
            actions: actions,
            context: .object(context),
            metadata: .object(metadata),
            expiresAt: interaction.expiresAt,
            revision: 1,
            createdAt: interaction.createdAt,
            resolvedAt: nil
        )
    }

    private func mapNoticeSource(_ interaction: AapInteraction) -> JSONValue {
        var source: [String: JSONValue] = [
            "component": .string("aap.\(interaction.role)"),
            "aapRole": .string(interaction.role),
        ]
        if let itemID = interaction.itemID { source["timelineItemId"] = .string(itemID) }
        if let turnID = interaction.turnID { source["turnId"] = .string(turnID) }
        if let slotID = interaction.slotID { source["slotId"] = .string(slotID) }
        if let toolName = AapExtKeys.toolName(in: interaction.ext) {
            source["toolName"] = .string(toolName)
        }
        return .object(source)
    }

    private func mapInteractionType(_ role: String) -> String {
        switch role {
        case "permission", "plan_approval": return "approval"
        case "question": return "input_request"
        case "external_action": return "confirmation"
        default: return "unknown"
        }
    }

    private func mapNoticeAction(
        _ action: AapInteractionAction,
        role: String,
        actions: [AapInteractionAction]
    ) -> V2RuntimeNoticeAction {
        V2RuntimeNoticeAction(
            actionId: action.id,
            label: action.label,
            style: mapTone(action.tone),
            input: mapActionInput(action, role: role, actions: actions)
        )
    }

    private func mapTone(_ tone: String?) -> String {
        switch tone {
        case "accent", "primary": return "primary"
        case "danger": return "danger"
        default: return "secondary"
        }
    }

    private func mapActionInput(
        _ action: AapInteractionAction,
        role: String,
        actions: [AapInteractionAction]
    ) -> V2RuntimeNoticeActionInput {
        switch action.kind {
        case "text_input":
            return V2RuntimeNoticeActionInput(
                required: true,
                schema: textInputSchema(action),
                uiSchema: nil
            )
        case "form":
            let fields = action.fields ?? []
            if role == "question" {
                return V2RuntimeNoticeActionInput(
                    required: true,
                    schema: nil,
                    uiSchema: inputRequestUISchema(fields: fields, actions: actions)
                )
            }
            let (schema, uiSchema) = genericFormSchema(fields: fields)
            return V2RuntimeNoticeActionInput(
                required: !fields.isEmpty,
                schema: schema,
                uiSchema: uiSchema
            )
        case "open_url":
            var uiSchema: [String: JSONValue] = ["component": .string("open_url")]
            if let url = action.url { uiSchema["url"] = .string(url) }
            if let confirmLabel = action.confirmLabel { uiSchema["confirmLabel"] = .string(confirmLabel) }
            return V2RuntimeNoticeActionInput(
                required: false,
                schema: nil,
                uiSchema: .object(uiSchema)
            )
        default:
            return V2RuntimeNoticeActionInput(required: false, schema: nil, uiSchema: nil)
        }
    }

    private func textInputSchema(_ action: AapInteractionAction) -> JSONValue {
        var property: [String: JSONValue] = [
            "type": .string("string"),
            "title": .string(action.label),
        ]
        if let placeholder = action.placeholder { property["description"] = .string(placeholder) }
        if let initialValue = action.initialValue { property["default"] = .string(initialValue) }
        return .object([
            "type": .string("object"),
            "required": .array([.string("text")]),
            "properties": .object(["text": .object(property)]),
        ])
    }

    private func inputRequestUISchema(
        fields: [AAPFormField],
        actions: [AapInteractionAction]
    ) -> JSONValue {
        let questions: [JSONValue] = fields.map { field in
            var question: [String: JSONValue] = [
                "id": .string(field.id),
                "prompt": .string(field.label),
                // A runtime may mark a field optional or secret; keep both so
                // the card does not force an optional answer or send a secret
                // through a plain, echoed field.
                "required": .bool(field.required == true),
            ]
            if field.input.secret == true {
                question["secret"] = .bool(true)
            }
            if let description = field.description, !description.isEmpty {
                question["header"] = .string(description)
            }
            switch field.input.type {
            case "single_select":
                question["multiple"] = .bool(false)
                question["allowCustom"] = .bool(field.input.allowCustom ?? false)
                question["options"] = .array(selectionOptions(field.input.options))
            case "multi_select":
                question["multiple"] = .bool(true)
                question["allowCustom"] = .bool(field.input.allowCustom ?? false)
                question["options"] = .array(selectionOptions(field.input.options))
            default:
                question["multiple"] = .bool(false)
                question["allowCustom"] = .bool(true)
                question["options"] = .array([])
            }
            return .object(question)
        }
        var uiSchema: [String: JSONValue] = [
            "component": .string("inputRequest"),
            "version": .number(1),
            "questions": .array(questions),
        ]
        if actions.contains(where: {
            $0.kind == "button" && ["decline", "cancel", "skip"].contains($0.id)
        }) {
            uiSchema["allowSkip"] = .bool(true)
        }
        return .object(uiSchema)
    }

    private func selectionOptions(_ options: [AAPSelectChoice]?) -> [JSONValue] {
        (options ?? []).map { option in
            var object: [String: JSONValue] = [
                "id": .string(option.value),
                "label": .string(option.label),
            ]
            if let description = option.description, !description.isEmpty {
                object["description"] = .string(description)
            }
            return .object(object)
        }
    }

    private func genericFormSchema(fields: [AAPFormField]) -> (JSONValue?, JSONValue?) {
        var properties: [String: JSONValue] = [:]
        var required: [JSONValue] = []
        var ui: [String: JSONValue] = [:]
        for field in fields {
            var property: [String: JSONValue] = ["title": .string(field.label)]
            if let description = field.description, !description.isEmpty {
                property["description"] = .string(description)
            }
            switch field.input.type {
            case "text":
                property["type"] = .string("string")
                if let defaultValue = field.input.defaultValue {
                    property["default"] = .string(defaultValue)
                }
                if field.input.secret == true {
                    ui[field.id] = .object(["component": .string("password")])
                }
            case "single_select":
                property["type"] = .string("string")
                property["enum"] = .array((field.input.options ?? []).map { .string($0.value) })
                if let defaultValue = field.input.defaultValue {
                    property["default"] = .string(defaultValue)
                }
            case "multi_select":
                property["type"] = .string("array")
                property["items"] = .object([
                    "type": .string("string"),
                    "enum": .array((field.input.options ?? []).map { .string($0.value) }),
                ])
            default:
                property["type"] = .string("string")
            }
            properties[field.id] = .object(property)
            if field.required == true { required.append(.string(field.id)) }
        }
        var schema: [String: JSONValue] = [
            "type": .string("object"),
            "properties": .object(properties),
        ]
        if !required.isEmpty { schema["required"] = .array(required) }
        let uiSchema: JSONValue? = ui.isEmpty ? nil : .object(ui)
        return (.object(schema), uiSchema)
    }

    private func mapSlotStatus(_ raw: String) -> V2TimelineItemStatus {
        switch raw {
        case "running": return .running
        case "waiting_interaction": return .waitingApproval
        case "ready", "completed": return .done
        case "failed": return .failed
        case "cancelled": return .interrupted
        default: return .unknown
        }
    }

    /// The dispatch tool item a slot's card row replaces. Nil for cards that
    /// are not anchored to a loaded call (the active sidecar copy and the
    /// settled fallback rows).
    private struct SlotDispatch {
        let item: AapTimelineItem
        let tool: AapToolItem
        let turn: AapTurn
    }

    private func makeSlotItem(
        sessionID: String,
        slot: AapSlotSummary,
        status: V2TimelineItemStatus,
        orderSeq: Int,
        itemID: String? = nil,
        createdAt: String? = nil,
        updatedAt: String,
        isActive: Bool,
        nestedParentRowID: String? = nil,
        dispatch: SlotDispatch? = nil
    ) -> V2TimelineItem? {
        let title = !slot.title.isEmpty ? slot.title : (dispatch?.tool.title ?? "")
        let toolInput = dispatch?.tool.input?.objectValue
        let subagentType = AapExtKeys.subagentType(in: slot.ext)
            ?? toolInput?["subagent_type"]?.stringValue
        var content: [String: JSONValue] = [
            "kind": .string("agent_call"),
            // The frozen step summary reads `action` to tell a dispatch from a
            // control call (`TimelineTurnActions.isDispatchAgentCall`), so a
            // running slot reads 「正在运行 N 个智能体」 rather than a finished
            // count.
            "action": .string("invoke"),
            "name": .string(title),
            "title": .string(title),
            "description": .string(title),
            "slotId": .string(slot.id),
            "slotKind": .string(slot.kind),
            "slotRole": .string(slot.role),
        ]
        if let summary = slot.summary { content["summary"] = .string(summary) }
        // Only a genuinely nested subagent (`claude/parent_slot_id`, a slot
        // id) names a parent. A wire `parent_item_id` is the dispatch tool
        // call the slot hangs off — upstream v3 attaches the slot to the tool
        // item whose id equals `parent_item_id`
        // (`web-v3/lib/aap/timeline-adapter.ts:439`), the same link Claude
        // states as `claude/dispatch_item_id` — so it never reads as a parent:
        // its id is an item id no card carries, which would orphan the row.
        let parent = AapExtKeys.parentSlotID(in: slot.ext)
        if let nestedParentRowID {
            // A nested subagent's row hangs under the top-level card it runs
            // under (v1 renders one layer, so deeper nesting flattens onto
            // that card): the panel's lineage filter picks it up as a child
            // row of that card. The immediate slot link stays for reference.
            content["parentItemId"] = .string(nestedParentRowID)
            if let parent { content["parentSlotId"] = .string(parent) }
        } else if isActive {
            // A running slot has no timeline row to nest into, and the client
            // keeps only top-level cards in its live sidecar: a running card
            // that names a parent is dropped, so the subagent would vanish
            // while it works (no capsule, no panel, no stop control) and only
            // reappear as a child row once it settles. The link is carried as
            // `parentSlotId` for the wave that renders nesting inside the
            // parent's panel.
            if let parent { content["parentSlotId"] = .string(parent) }
        } else if let parent {
            // A settled row is an ordinary child row of the card that owns it.
            content["parentItemId"] = .string(parent)
        }
        if isActive, status == .running {
            // The live-task map the stop control reads (`content.agents`, keyed
            // by task id, `status` in the runtime's live set). One running slot
            // is one live task, and its id is what `interrupt(slotID:)` takes,
            // so a card with this entry grows exactly one stop control.
            var entry: [String: JSONValue] = [
                "taskId": .string(slot.id),
                "status": .string("running"),
            ]
            if let subagentType { entry["subagentType"] = .string(subagentType) }
            content["agents"] = .object([slot.id: .object(entry)])
        }
        // The dispatch tool call the card links to: `claude/dispatch_item_id`
        // or, for the adapters that send it (ACP/Antigravity), the wire
        // `parent_item_id` (their dispatch tool call's item id).
        if let dispatchID = AapExtKeys.dispatchItemID(in: slot.ext) ?? slot.parentItemID ?? dispatch?.item.id {
            content["dispatchItemId"] = .string(dispatchID)
        }
        if let dispatch {
            // The replaced call's payload, in the frozen Agent-call card shape
            // (`SubAgentProgress` reads `prompt`, the step detail reads `input`).
            if let prompt = toolInput?["prompt"]?.stringValue, !prompt.isEmpty {
                content["prompt"] = .string(prompt)
            }
            if let background = toolInput?["run_in_background"]?.boolValue {
                content["runInBackground"] = .bool(background)
            }
            if let input = dispatch.tool.input, input != .null { content["input"] = input }
            if let output = dispatch.tool.output, output != .null { content["output"] = output }
        }
        if let subagentType { content["agentType"] = .string(subagentType) }
        if let agentID = AapExtKeys.agentID(in: slot.ext) { content["agentId"] = .string(agentID) }
        if let capabilities = slot.capabilities { content["capabilities"] = encodeJSON(capabilities) }
        if let ext = slot.ext { content["ext"] = .object(ext) }
        var source: [String: JSONValue] = [
            "slotId": .string(slot.id),
            "itemType": .string("slot_summary"),
            "slotKind": .string(slot.kind),
            "slotRole": .string(slot.role),
        ]
        if let dispatch {
            source["turnId"] = .string(dispatch.turn.id)
            source["turnSeq"] = .number(Double(dispatch.turn.seq))
            source["itemSeq"] = .number(Double(dispatch.item.seq))
            source["rawType"] = .string("tool")
            if let stableID = dispatch.item.stableID, !stableID.isEmpty { source["stableId"] = .string(stableID) }
            if let ext = dispatch.item.ext { source["ext"] = .object(ext) }
        } else if let turnID = slot.parentTurnID {
            source["turnId"] = .string(turnID)
        }
        let contentValue = JSONValue.object(content)
        var object: [String: JSONValue] = [
            "id": .string(itemID ?? slot.id),
            "sessionId": .string(sessionID),
            "type": .string("tool"),
            "status": .string(status.rawValue),
            "role": .string("assistant"),
            "content": contentValue,
            "source": .object(source),
            "orderSeq": .number(Double(orderSeq)),
            "revision": .number(1),
            "contentHash": .string(StableContentHash.hash(contentValue)),
            "updatedSeq": .number(Double(orderSeq)),
            "createdAt": .string(createdAt ?? updatedAt),
            "updatedAt": .string(updatedAt),
        ]
        if let dispatch { object["turnId"] = .string(dispatch.turn.id) }
        else if let turnID = slot.parentTurnID { object["turnId"] = .string(turnID) }
        return try? V2TimelineItem(json: .object(object))
    }

    private func mapCatalogs(session: AapSession) -> [String: JSONValue] {
        [
            "selections": encodeJSON(session.selections),
            "commands": encodeJSON(session.commands),
            "actions": encodeJSON(session.actions),
        ]
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private func encodeJSON<T: Encodable>(_ value: T) -> JSONValue {
        (try? JSONValue(encoding: value)) ?? .null
    }
}

enum AapExtKeys {
    static let toolNameKeys = ["claude/tool"]
    static let toolInputKeys = ["claude/input"]
    static let subagentTypeKeys = ["claude/subagent_type"]
    static let agentIDKeys = ["claude/agent_id"]
    static let dispatchItemIDKeys = ["claude/dispatch_item_id"]
    static let parentSlotIDKeys = ["claude/parent_slot_id"]
    static let lineStatKey = "afield/line_stat"
    static let perTaskStopAffordanceKey = "afield/per_task_stop_affordance"

    static func toolName(in ext: [String: JSONValue]?) -> String? {
        firstString(in: ext, keys: toolNameKeys)
    }

    static func toolInput(in ext: [String: JSONValue]?) -> JSONValue? {
        guard let ext else { return nil }
        for key in toolInputKeys {
            if let value = ext[key], value != .null { return value }
        }
        return nil
    }

    static func subagentType(in ext: [String: JSONValue]?) -> String? {
        firstString(in: ext, keys: subagentTypeKeys)
    }

    static func agentID(in ext: [String: JSONValue]?) -> String? {
        firstString(in: ext, keys: agentIDKeys)
    }

    static func dispatchItemID(in ext: [String: JSONValue]?) -> String? {
        firstString(in: ext, keys: dispatchItemIDKeys)
    }

    static func parentSlotID(in ext: [String: JSONValue]?) -> String? {
        firstString(in: ext, keys: parentSlotIDKeys)
    }

    private static func firstString(in ext: [String: JSONValue]?, keys: [String]) -> String? {
        guard let ext else { return nil }
        for key in keys {
            if let value = ext[key]?.stringValue, !value.isEmpty { return value }
        }
        return nil
    }
}

enum StableContentHash {
    static func hash(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "" }
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }
}
