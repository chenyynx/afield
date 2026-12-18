import AfieldClientCore
import AfieldData
import Foundation
import MeshCall

/// Context for one AAP session: which paired device owns it and how the frozen
/// v2 UI metadata should describe that device.
typealias AapSessionContextResolver = @MainActor @Sendable (String) -> AapMappingContext?

nonisolated struct AapSessionExportResult: Sendable {
    let snapshot: V2SessionSnapshot
    let items: [V2TimelineItem]
    let nextSeq: Int
    let hasMore: Bool
}

/// App-side bridge between the frozen session repository/UI and the AAP
/// transport, mapper and reducer in `AfieldData`.
///
/// All network reads and mapping run here on the actor (off the main thread).
/// The repository keeps its own projection, paging windows, persistence and
/// footer logic; this bridge feeds it the same v2 snapshot/page/event shapes the
/// legacy `/api/v2` endpoints produced.
actor AapSessionService {
    /// Recent turns requested for the opening snapshot and the watch stream.
    /// Both must use the same bound so the watch's leading snapshot matches the
    /// hydrated window instead of looking like a shorter/older timeline.
    /// Upstream v3: `INITIAL_WATCH_MAX_TURNS = 12`
    /// (`web-v3/lib/mesh/device-tunnel.ts:133`).
    static let snapshotMaxTurns = 12
    /// Upstream v3 history page: `HISTORY_PAGE_MAX_TURNS = 10`, capped at
    /// `HISTORY_PAGE_MAX_TURNS_CAP = 25` (`device-tunnel.ts:134-135, 1320`).
    static let historyPageMaxTurns = 10
    static let historyPageMaxTurnsCap = 25
    /// Upstream v3 `SLOT_WATCH_MAX_TURNS = 10` (`device-tunnel.ts:136`): slot
    /// snapshots / slot watches (`getSlot` `:1637`, `watchSlot` `:1652`).
    static let slotWatchMaxTurns = 10

    /// The v3 page bound: `Math.max(1, Math.min(max_turns, 25))`.
    static func clampedPageTurns(_ turns: Int) -> Int {
        max(1, min(turns, historyPageMaxTurnsCap))
    }
    private static let exportPageTurns = 50
    private static let maximumExportPages = 500

    private struct BridgeState {
        var context: AapMappingContext?
        var adapter = AapSessionLiveAdapter()
        var slotDocuments: [String: String] = [:]
        /// Checklist entries and background log output read from the session's
        /// slot snapshots (`get_slot`); consumed by the mapper so existing v1
        /// rows can render them.
        var slotAux = AapSlotAux()
    }

    private let runtime: V1SessionRuntime
    private let resolveContext: AapSessionContextResolver
    private let snapshotCache: AapOfflineSnapshotCache?
    private let protection: AapSnapshotProtection?
    private let mapper = AapSnapshotMapper()
    private let transfer: AttachmentTransferService
    private var bridges: [String: BridgeState] = [:]
    private var sequences: [String: Int64] = [:]
    private var uploadedRefs: [String: [String: UploadedAttachmentRef]] = [:]
    private var pendingSnapshotSaves: [String: Task<Void, Never>] = [:]
    /// Guards in-flight snapshot writes against lifecycle invalidations:
    /// `reset()` bumps the global epoch (sign-out/account switch) and
    /// `forgetDevice` bumps the device epoch (device removal / encryption-mode
    /// switch) so a write that suspended before the cleanup cannot recreate a
    /// snapshot that was just deleted.
    private var cacheEpoch = 0
    private var deviceEpochs: [String: Int] = [:]
    private var sessionWriteEpochs: [String: Int] = [:]
    private static let snapshotSaveDebounce: Duration = .seconds(3)
    /// Watch events that mutate the bridge's view state and should therefore
    /// refresh the cached raw snapshot (debounced; snapshot frames persist
    /// immediately).
    private static let snapshotSavingEventTypes: Set<String> = [
        "item_upsert", "turn_upsert", "session_upsert", "load_upsert",
        "interactions_upsert", "slot_summary_upsert", "slot_deleted", "queued_upsert",
    ]

    init(
        runtime: V1SessionRuntime,
        snapshots: AapOfflineSnapshotCache? = nil,
        protection: AapSnapshotProtection? = nil,
        resolveContext: @escaping AapSessionContextResolver
    ) {
        self.runtime = runtime
        self.snapshotCache = snapshots
        self.protection = protection
        self.resolveContext = resolveContext
        self.transfer = AttachmentTransferService(auth: runtime.auth, tunnels: runtime.pool)
    }

    // MARK: - Context

    private func resolvedContext(for sessionID: String) async throws -> AapMappingContext {
        if let fresh = await resolveContext(sessionID) {
            bridges[sessionID, default: BridgeState()].context = fresh
            return fresh
        }
        if let cached = bridges[sessionID]?.context { return cached }
        // Cold launch can restore the open conversation before the dashboard
        // library has published the row that names its device. Wait briefly
        // for that row instead of failing the first open with "cannot
        // determine the session's device".
        for _ in 0..<30 {
            if Task.isCancelled { break }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
            if let fresh = await resolveContext(sessionID) {
                bridges[sessionID, default: BridgeState()].context = fresh
                return fresh
            }
        }
        throw V2ClientFailure(kind: .unavailable, message: String(localized: "无法确定会话所在设备。"))
    }

    private func sessionTransport(for context: AapMappingContext) async throws -> AapSessionTransport {
        try await runtime.pool.aapSessionTransport(for: context.deviceID)
    }

    private func sessionActions(for context: AapMappingContext) async throws -> AapSessionActions {
        try await runtime.pool.aapSessionActions(for: context.deviceID)
    }

    // MARK: - Read

    @discardableResult
    func loadSnapshot(
        sessionID: String,
        maxTurns: Int? = nil,
        trackQueued: Bool = true
    ) async throws -> V2SessionSnapshot {
        let context = try await resolvedContext(for: sessionID)
        let transport = try await sessionTransport(for: context)
        let loaded = try await transport.snapshotWithRaw(
            sessionID: sessionID,
            maxTurns: maxTurns ?? Self.snapshotMaxTurns,
            includeCommands: true,
            slotKinds: nil
        )
        let snapshot = loaded.snapshot
        let existingDocs = bridges[sessionID]?.slotDocuments ?? [:]
        let docs = await updatedSlotDocuments(
            existing: existingDocs,
            interactions: snapshot.interactions,
            slots: snapshot.slots,
            forceAllDocumentSlots: true,
            transport: transport,
            sessionID: sessionID
        )
        let existingAux = bridges[sessionID]?.slotAux ?? AapSlotAux()
        let aux = await updatedSlotAux(
            existing: existingAux,
            slots: snapshot.slots,
            forceAll: true,
            transport: transport,
            sessionID: sessionID
        )
        var bridge = bridges[sessionID] ?? BridgeState()
        let mapped = bridge.adapter.loadSnapshot(
            snapshot, context: context, slotDocuments: docs, slotAux: aux, now: Date(),
            trackQueued: trackQueued
        )
        bridge.context = context
        bridge.slotDocuments = docs
        bridge.slotAux = aux
        bridges[sessionID] = bridge
        // The raw snapshot is the canonical offline content payload (G1).
        await persistSnapshot(
            loaded.raw,
            sessionID: snapshot.session.id,
            context: context,
            slotDocuments: docs
        )
        return mapped
    }

    func loadOlder(
        sessionID: String,
        beforeOrderSeq: Int,
        maxTurns: Int
    ) async throws -> V2SessionTimelinePage {
        if bridges[sessionID]?.adapter.state == nil {
            _ = try await loadSnapshot(sessionID: sessionID, trackQueued: false)
        }
        let context = try await resolvedContext(for: sessionID)
        let transport = try await sessionTransport(for: context)
        guard var bridge = bridges[sessionID], let epoch = bridge.adapter.epoch else {
            throw V2ClientFailure(kind: .unavailable, message: String(localized: "会话尚未加载。"))
        }
        let beforeTurnSeq = Self.beforeTurnSeq(forOrderSeq: beforeOrderSeq)
        let slice = try await transport.timeline(
            sessionID: sessionID,
            slotID: nil,
            epoch: epoch,
            beforeTurnSeq: max(1, beforeTurnSeq),
            maxTurns: Self.clampedPageTurns(maxTurns)
        )
        let page = try bridge.adapter.mergeHistory(
            slice,
            sessionUpdatedAt: bridge.adapter.session?.updatedAt ?? "",
            slotAux: bridge.slotAux
        )
        bridges[sessionID] = bridge
        // The bridge now holds the merged older history; persist it so an
        // offline cold open can scroll what the reader already loaded.
        scheduleSnapshotSave(sessionID: sessionID)
        return V2SessionTimelinePage(
            sessionId: sessionID,
            items: page.items,
            nextSeq: page.nextSeq,
            hasMore: page.hasMore,
            serverTime: nil,
            // AAP main timelines never carry subagent child rows (each slot
            // has its own timeline; the SubAgent panel reads it on demand).
            excludesAgentChildren: true,
            deferredActivity: false,
            pageBy: "turn",
            turnPartial: false,
            firstTurnStartSeq: page.items.first?.orderSeq
        )
    }

    /// The newest page for the frozen v2 refresh paths. Upstream v3 has no
    /// separate latest page — the newest state arrives as a session snapshot —
    /// so this reads a snapshot bounded by the requested page size (the v2 row
    /// limit converted to turns, 10 rows per turn like history pages) instead
    /// of ignoring `limit`.
    func latestPage(sessionID: String, limit: Int) async throws -> V2SessionTimelinePage {
        let turns = Self.clampedPageTurns(max(1, limit / 10))
        let snapshot = try await loadSnapshot(sessionID: sessionID, maxTurns: turns, trackQueued: false)
        return V2SessionTimelinePage(
            sessionId: snapshot.session.id,
            items: snapshot.timeline.items,
            nextSeq: snapshot.timeline.nextSeq,
            hasMore: snapshot.timeline.hasMore,
            serverTime: snapshot.serverTime,
            excludesAgentChildren: true,
            deferredActivity: false
        )
    }

    func timelineItem(sessionID: String, itemID: V2TimelineItemID) async throws -> V2TimelineItem {
        if let item = findItem(sessionID: sessionID, itemID: itemID) { return item }
        _ = try await loadSnapshot(sessionID: sessionID, trackQueued: false)
        if let item = findItem(sessionID: sessionID, itemID: itemID) { return item }
        throw V2ClientFailure(kind: .unavailable, message: String(localized: "无法找到该时间线条目。"))
    }

    private func findItem(sessionID: String, itemID: V2TimelineItemID) -> V2TimelineItem? {
        guard let state = bridges[sessionID]?.adapter.state else { return nil }
        for turn in state.turns {
            for item in turn.items where item.id == itemID || item.stableID == itemID {
                if let mapped = mapper.mapTimelineItem(
                    item, turn: turn, sessionID: state.session.id,
                    slots: state.slots,
                    sessionUpdatedAt: state.session.updatedAt
                ) { return mapped }
            }
        }
        return nil
    }

    /// One subagent card's child rows.
    ///
    /// `parentItemID` is the card row's id. A card that replaced its dispatch
    /// tool call carries the call's item id (upstream v3 keeps the tool item
    /// as the message and names the slot inside the subagent part); `get_slot`
    /// takes the slot id, so the card id is resolved through the slot's
    /// dispatch link first. A fallback card carries the slot id already.
    ///
    /// A subagent slot's rows live in its own timeline (the main snapshot
    /// never carries child rows), so every row is stamped with
    /// `content.parentItemId = parentItemID` — the lineage key the SubAgent
    /// panel filters by. The first page reads the slot's newest turns
    /// (`get_slot`); older pages page the slot timeline back with
    /// `get_timeline(slot_id, before_turn_seq)`, so a long subagent run keeps
    /// loading instead of stopping at one snapshot.
    func childrenPage(
        sessionID: String,
        parentItemID: String,
        beforeOrderSeq: Int?,
        limit: Int
    ) async throws -> V2SessionTimelinePage {
        let context = try await resolvedContext(for: sessionID)
        let transport = try await sessionTransport(for: context)
        // Best effort: a cold bridge has no slots to resolve the card id
        // against; failing the snapshot read must not block the direct slot
        // read below, which still works when the id is already a slot id.
        _ = try? await ensureSnapshot(sessionID: sessionID)
        let slotID: String = {
            guard let state = bridges[sessionID]?.adapter.state else { return parentItemID }
            return AapSnapshotMapper.slotID(
                forCardRowID: parentItemID, slots: state.slots, turns: state.turns)
        }()
        let pageTurns = Self.clampedPageTurns(max(1, limit / 10))
        if let beforeOrderSeq {
            let beforeTurnSeq = max(1, Self.beforeTurnSeq(forOrderSeq: beforeOrderSeq))
            let slice = try await transport.timeline(
                sessionID: sessionID,
                slotID: slotID,
                epoch: nil,
                beforeTurnSeq: beforeTurnSeq,
                maxTurns: pageTurns
            )
            let items = mapper.mapTimelineItems(
                sessionID: sessionID,
                turns: slice.turns,
                sessionUpdatedAt: bridges[sessionID]?.adapter.session?.updatedAt ?? "",
                parentItemID: parentItemID
            ).filter { $0.orderSeq < beforeOrderSeq }
            return V2SessionTimelinePage(
                sessionId: sessionID,
                items: items,
                nextSeq: (items.map(\.orderSeq).max() ?? 0) + 1,
                hasMore: slice.hasMore,
                serverTime: nil,
                excludesAgentChildren: false,
                deferredActivity: false
            )
        }
        let slot = try await transport.slotSnapshot(
            sessionID: sessionID,
            slotID: slotID,
            maxTurns: pageTurns
        )
        let turns = slot.kind == "timeline" ? (slot.turns ?? []) : []
        let items = mapper.mapTimelineItems(
            sessionID: sessionID,
            turns: turns,
            sessionUpdatedAt: slot.slot.updatedAt,
            parentItemID: parentItemID
        )
        return V2SessionTimelinePage(
            sessionId: sessionID,
            items: items,
            nextSeq: (items.map(\.orderSeq).max() ?? 0) + 1,
            hasMore: slot.hasMore ?? false,
            serverTime: nil,
            excludesAgentChildren: false,
            deferredActivity: false
        )
    }

    func catalogs(sessionID: String, scopes: Set<String>?) async throws -> V2SessionCatalogs {
        try await ensureSnapshot(sessionID: sessionID)
        guard let state = bridges[sessionID]?.adapter.state else {
            throw V2ClientFailure(kind: .unavailable, message: String(localized: "会话尚未加载。"))
        }
        let mapped = mapper.mapSelectionCatalogs(session: state.session, scopes: scopes)
        let model = V2ModelCatalog(
            runtime: mapped.runtime,
            revision: 1,
            models: mapped.models.map { item in
                V2ModelCatalogItem(
                    enabled: true,
                    disabledReason: nil,
                    displayName: item.displayName,
                    id: item.id,
                    selectionId: item.selectionID,
                    description: item.detail,
                    default: item.isDefault,
                    reasoningItems: item.reasoningItems.map { reasoning in
                        V2ReasoningCatalogItem(
                            enabled: true,
                            disabledReason: nil,
                            displayName: reasoning.displayName,
                            id: reasoning.id,
                            fullModelId: nil,
                            selectionId: reasoning.selectionID,
                            description: reasoning.detail,
                            default: reasoning.isDefault,
                            metadata: reasoning.metadata
                        )
                    },
                    metadata: item.metadata
                )
            }
        )
        let permission = V2PermissionCatalog(
            runtime: mapped.runtime,
            revision: 1,
            permissions: mapped.permissions.map { item in
                V2PermissionCatalogItem(
                    enabled: true,
                    disabledReason: nil,
                    displayName: item.displayName,
                    id: item.id,
                    selectionId: item.selectionID,
                    description: item.detail,
                    default: item.isDefault,
                    metadata: item.metadata
                )
            }
        )
        return V2SessionCatalogs(model: model, permission: permission)
    }

    func contextUsage(
        sessionID: String,
        detail: V2ContextUsageDetail
    ) async throws -> V2ContextUsage {
        try await ensureSnapshot(sessionID: sessionID)
        guard let state = bridges[sessionID]?.adapter.state else {
            throw V2ClientFailure(kind: .unavailable, message: String(localized: "会话尚未加载。"))
        }
        do {
            let context = try await resolvedContext(for: sessionID)
            let transport = try await sessionTransport(for: context)
            let usage = try await transport.contextUsage(
                sessionID: sessionID,
                detail: detail.rawValue
            )
            return mapper.mapContextUsage(usage, session: state.session)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Older connectors do not implement get_context_usage; keep the
            // stored summary so the ring/sheet still show what they did before.
            if let fallback = mapper.mapUsage(state.session) { return fallback }
            return V2ContextUsage(
                runtime: state.session.agent.id,
                totalTokens: 0,
                detail: detail.rawValue,
                source: "runtime",
                measuredAt: state.session.updatedAt
            )
        }
    }

    func commands(sessionID: String) async throws -> [V2RuntimeCommand] {
        try await ensureSnapshot(sessionID: sessionID)
        guard let state = bridges[sessionID]?.adapter.state else { return [] }
        return state.session.commands.map { command in
            var metadata: [String: JSONValue] = [
                "ui": .object(["kind": .string("execute")]),
            ]
            if let source = command.source { metadata["source"] = .string(source) }
            var ui = metadata["ui"]?.objectValue ?? [:]
            if let args = command.args {
                if let placeholder = args.placeholder { ui["argumentHint"] = .string(placeholder) }
                if args.mode != "none" { ui["acceptsMultiline"] = .bool(true) }
                metadata["ui"] = .object(ui)
            }
            return V2RuntimeCommand(
                id: command.id,
                title: command.title ?? command.name,
                description: command.description,
                aliases: command.name == command.id ? [] : [command.name],
                category: command.source,
                scope: "session",
                enabled: !(command.disabled ?? false),
                disabledReason: command.disabledReason,
                acceptsArgs: command.args != nil,
                argsSchema: command.args.map { _ in .object(["type": .string("string")]) },
                metadata: .object(metadata)
            )
        }
    }

    func runtimeState(sessionID: String) async throws -> V2RuntimeState {
        try await ensureSnapshot(sessionID: sessionID)
        let context = try await resolvedContext(for: sessionID)
        guard let state = bridges[sessionID]?.adapter.currentState(context: context) else {
            throw V2ClientFailure(kind: .unavailable, message: String(localized: "会话状态不可用。"))
        }
        return state
    }

    func liveState(sessionID: String) async throws -> V2SessionLiveState {
        try await ensureSnapshot(sessionID: sessionID)
        let context = try await resolvedContext(for: sessionID)
        guard let bridge = bridges[sessionID],
              let state = bridge.adapter.currentState(context: context),
              let capabilities = bridge.adapter.currentCapabilities() else {
            throw V2ClientFailure(kind: .unavailable, message: String(localized: "会话状态不可用。"))
        }
        let notices = bridge.adapter.currentNotices(slotDocuments: bridge.slotDocuments) ?? []
        return V2SessionLiveState(state: state, capabilities: capabilities, notices: notices)
    }

    func recover(sessionID: String, after cursor: String) async throws -> V2EventRecoveryResponse {
        _ = sessionID
        return V2EventRecoveryResponse(
            events: [],
            nextCursor: cursor,
            snapshotRequired: false,
            serverTime: Date().ISO8601Format()
        )
    }

    /// Explicit timeline export. Walks AAP history slices from the opening
    /// snapshot back to the session start, with a bounded page count.
    func exportTimeline(sessionID: String) async throws -> AapSessionExportResult {
        let snapshot = try await loadSnapshot(sessionID: sessionID, trackQueued: false)
        var byID: [V2TimelineItemID: V2TimelineItem] = Dictionary(
            snapshot.timeline.items.map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        var hasMore = snapshot.timeline.hasMore
        var pages = 0
        while hasMore, pages < Self.maximumExportPages {
            try Task.checkCancellation()
            guard let state = bridges[sessionID]?.adapter.state,
                  let oldest = byID.values.map(\.orderSeq).min() else { break }
            let beforeTurnSeq = Self.beforeTurnSeq(forOrderSeq: oldest)
            let context = try await resolvedContext(for: sessionID)
            let transport = try await sessionTransport(for: context)
            let slice = try await transport.timeline(
                sessionID: sessionID,
                slotID: nil,
                epoch: state.epoch,
                beforeTurnSeq: max(1, beforeTurnSeq),
                maxTurns: Self.exportPageTurns
            )
            let items = mapper.mapTimelineItems(
                sessionID: sessionID,
                turns: slice.turns,
                slots: state.slots,
                sessionUpdatedAt: state.session.updatedAt,
                slotAux: bridges[sessionID]?.slotAux ?? AapSlotAux()
            )
            guard !items.isEmpty else { hasMore = slice.hasMore; break }
            for item in items {
                if let old = byID[item.id], old.updatedSeq > item.updatedSeq { continue }
                byID[item.id] = item
            }
            hasMore = slice.hasMore
            pages += 1
            if byID.count > 100_000 { break }
        }
        let items = byID.values.sorted { ($0.orderSeq, $0.id) < ($1.orderSeq, $1.id) }
        return AapSessionExportResult(
            snapshot: snapshot,
            items: items,
            nextSeq: (items.map(\.updatedSeq).max() ?? 0),
            hasMore: hasMore
        )
    }

    // MARK: - Write

    func uploadAttachment(
        sessionID: String,
        attachment: V2LocalAttachment
    ) async throws -> V2AttachmentReference {
        let context = try await resolvedContext(for: sessionID)
        try await ensureSnapshot(sessionID: sessionID)
        let cwd = bridges[sessionID]?.adapter.session?.cwd
        let uploaded = try await transfer.upload(
            AttachmentUploadInput(
                filename: attachment.name,
                mimeType: attachment.mediaType,
                data: attachment.data
            ),
            to: context.deviceID,
            sessionID: sessionID,
            cwd: cwd
        )
        uploadedRefs[sessionID, default: [:]][uploaded.path] = uploaded
        return V2AttachmentReference(
            fileId: uploaded.path,
            sessionId: sessionID,
            name: uploaded.name,
            mediaType: uploaded.mimeType ?? attachment.mediaType,
            size: uploaded.sizeBytes,
            width: attachment.pixelWidth,
            height: attachment.pixelHeight,
            sha256: attachment.sha256 ?? "",
            createdAt: Date().ISO8601Format(),
            downloadUrl: "",
            openUrl: "",
            path: uploaded.path
        )
    }

    func sendMessage(
        sessionID: String,
        content: String,
        attachmentIDs: [V2AttachmentID],
        clientMessageID: String,
        delivery: AapSendDelivery
    ) async throws -> V2RuntimeActionResponse {
        let context = try await resolvedContext(for: sessionID)
        let actions = try await sessionActions(for: context)
        let parts = contentParts(sessionID: sessionID, content: content, attachmentIDs: attachmentIDs)
        let result = try await actions.send(
            sessionID: sessionID,
            clientMessageID: clientMessageID,
            parts: parts,
            delivery: delivery
        )
        return actionResponse(for: result)
    }

    func interrupt(sessionID: String) async throws -> V2RuntimeActionResponse {
        let context = try await resolvedContext(for: sessionID)
        let actions = try await sessionActions(for: context)
        try await actions.interrupt(sessionID: sessionID)
        return V2RuntimeActionResponse(ok: true, result: nil, error: nil)
    }

    func stopSubagent(sessionID: String, taskID: String) async throws -> V2RuntimeActionResponse {
        let context = try await resolvedContext(for: sessionID)
        let actions = try await sessionActions(for: context)
        try await actions.interrupt(sessionID: sessionID, slotID: taskID)
        return V2RuntimeActionResponse(ok: true, result: nil, error: nil)
    }

    /// Answer a notice interaction.
    ///
    /// Upstream v3 sends `interact(interaction_id, action_id, input)` without a
    /// local precondition: whether the interaction is still open is the
    /// server's atomic gate (the first valid answer wins, later ones get
    /// `interaction_closed`; `web-v3/lib/aap/web-client.ts:455-462`,
    /// `docs/v3/next-architecture-proposal.md:97`). The bridge's copy is still
    /// read for the v2→AAP payload conversion when it is there, but a notice
    /// the local snapshot has moved past is sent anyway and its answer comes
    /// back as the adapter's `interaction_closed`.
    func respond(
        sessionID: String,
        noticeID: String,
        actionID: String,
        input: JSONValue?
    ) async throws -> V2RuntimeActionResponse {
        let context = try await resolvedContext(for: sessionID)
        let actions = try await sessionActions(for: context)
        let interaction = bridges[sessionID]?.adapter.state?.interactions.first(where: { $0.id == noticeID })
        let encoded = AapInteractionInputCodec.encodeForInteract(
            interaction: interaction,
            actionID: actionID,
            v2Input: input
        )
        do {
            let resolved = try await actions.interact(
                sessionID: sessionID,
                interactionID: noticeID,
                actionID: actionID,
                input: encoded
            )
            guard resolved else {
                throw V2RuntimeError(code: "interaction_not_resolved", message: String(localized: "该交互未能提交，请重试。"))
            }
        } catch let error as V2RuntimeError {
            throw error
        } catch let error as MeshCallError where Self.aapErrorCode(of: error) == "interaction_closed" {
            throw V2RuntimeError(code: "interaction_closed", message: String(localized: "该交互已结束。"))
        }
        return V2RuntimeActionResponse(ok: true, result: nil, error: nil)
    }

    /// The AAP error code behind a MeshCall failure (`@afield/aap` maps
    /// `AapError` onto `MeshCallError` with `details.aap_code`).
    private static func aapErrorCode(of error: MeshCallError) -> String? {
        error.details["aap_code"]?.stringValue ?? error.reason
    }

    func executeCommand(
        sessionID: String,
        command: String,
        arguments: [String]
    ) async throws -> V2RuntimeCommandExecuteResponse {
        let context = try await resolvedContext(for: sessionID)
        let actions = try await sessionActions(for: context)
        let args: String? = arguments.isEmpty ? nil : arguments.joined(separator: " ")
        let notice = try await actions.runCommand(sessionID: sessionID, commandID: command, args: args)
        return V2RuntimeCommandExecuteResponse(
            command: command,
            ok: true,
            code: nil,
            message: notice,
            result: nil,
            session: nil,
            serverTime: Date().ISO8601Format()
        )
    }

    func runAction(sessionID: String, actionID: String, input: String?) async throws -> JSONValue {
        let context = try await resolvedContext(for: sessionID)
        let actions = try await sessionActions(for: context)
        return try await actions.runAction(sessionID: sessionID, actionID: actionID, input: input)
    }

    func setSelection(
        sessionID: String,
        scope: V2RuntimeSelectionScope,
        selectionID: V2SelectionID?
    ) async throws -> V2RuntimeState? {
        try await ensureSnapshot(sessionID: sessionID)
        let context = try await resolvedContext(for: sessionID)
        let actions = try await sessionActions(for: context)
        guard let session = bridges[sessionID]?.adapter.session else {
            throw V2ClientFailure(kind: .unavailable, message: String(localized: "会话尚未加载。"))
        }
        var values: [String: JSONValue] = [:]
        switch scope.rawValue {
        case "model":
            let modelSelectionID = Self.selectionID(in: session, forScope: "model") ?? "model"
            if let selectionID, let decoded = AapSelectionIDCodec.decode(selectionID) {
                values[modelSelectionID] = .string(decoded.model)
                if let effort = decoded.effort {
                    let effortSelectionID = Self.selectionID(in: session, forScope: "effort") ?? "effort"
                    values[effortSelectionID] = .string(effort)
                }
            } else if let selectionID {
                values[modelSelectionID] = .string(selectionID)
            }
        case "permission":
            let permissionSelectionID = Self.selectionID(in: session, forScope: "permission") ?? "mode"
            if let selectionID { values[permissionSelectionID] = .string(selectionID) }
        case "effort":
            let effortSelectionID = Self.selectionID(in: session, forScope: "effort") ?? "effort"
            if let selectionID { values[effortSelectionID] = .string(selectionID) }
        default:
            let selectionKey = Self.selectionID(in: session, forScope: scope.rawValue) ?? scope.rawValue
            if let selectionID { values[selectionKey] = .string(selectionID) }
        }
        guard !values.isEmpty else {
            return bridges[sessionID]?.adapter.currentState(context: context)
        }
        let response = try await actions.setSelections(sessionID: sessionID, values: values)
        if var bridge = bridges[sessionID] {
            bridge.adapter.updateSelections(response)
            bridges[sessionID] = bridge
            scheduleSnapshotSave(sessionID: sessionID)
        }
        return bridges[sessionID]?.adapter.currentState(context: context)
    }

    func cancelQueued(sessionID: String, queueID: String) async throws {
        let context = try await resolvedContext(for: sessionID)
        let actions = try await sessionActions(for: context)
        try await actions.cancelQueued(sessionID: sessionID, queueID: queueID)
    }

    func promoteQueued(sessionID: String, queueID: String, mode: AapPromoteMode) async throws -> AAPSendResult {
        let context = try await resolvedContext(for: sessionID)
        let actions = try await sessionActions(for: context)
        return try await actions.promoteQueued(sessionID: sessionID, queueID: queueID, mode: mode)
    }

    func renameSession(sessionID: String, title: String) async throws -> V2SessionMeta {
        let context = try await resolvedContext(for: sessionID)
        let actions = try await sessionActions(for: context)
        let updated = try Self.fullSession(from: try await actions.rename(sessionID: sessionID, title: title))
        var bridge = bridges[sessionID] ?? BridgeState()
        bridge.context = context
        if bridge.adapter.session != nil { bridge.adapter.updateSession(updated) }
        bridges[sessionID] = bridge
        scheduleSnapshotSave(sessionID: sessionID)
        let state = bridge.adapter.state
        return mapper.mapSessionMeta(
            session: updated,
            turns: state?.turns ?? [],
            interactions: state?.interactions ?? [],
            slots: state?.slots ?? [],
            context: context
        )
    }

    /// Delete a session through AAP `sessions.delete` — the upstream v3
    /// client surface (`web-v3/lib/aap/web-client.ts:341-342`,
    /// `ios-v3/.../AppModel.swift:861-870`). The bundled connector advertises
    /// `delete` as `not_supported` and rejects the call with
    /// `unsupported_capability` ("hide it instead"), which the caller sees as
    /// a rejected failure; a runtime that can delete makes the same call
    /// succeed, and the local bridge/snapshot are dropped for it.
    func deleteSession(sessionID: String) async throws {
        let context = try await resolvedContext(for: sessionID)
        let actions = try await sessionActions(for: context)
        try await actions.delete(sessionID: sessionID)
        bridges.removeValue(forKey: sessionID)
        pendingSnapshotSaves.removeValue(forKey: sessionID)?.cancel()
        if let snapshotCache, !context.deviceID.isEmpty {
            await snapshotCache.delete(deviceID: context.deviceID, sessionID: sessionID)
        }
    }

    func forkSession(sessionID: String, uptoTurnID: String?, title: String?) async throws -> V2SessionMeta {
        let context = try await resolvedContext(for: sessionID)
        let actions = try await sessionActions(for: context)
        let created = try Self.fullSession(from: try await actions.fork(sessionID: sessionID, uptoTurnID: uptoTurnID, title: title))
        bridges[created.id] = BridgeState(context: context)
        return mapper.mapSessionMeta(session: created, context: context)
    }

    func rewindSession(sessionID: String, afterTurnID: String?, mode: AapRewindMode?) async throws -> String {
        let context = try await resolvedContext(for: sessionID)
        let actions = try await sessionActions(for: context)
        let epoch = try await actions.rewind(sessionID: sessionID, afterTurnID: afterTurnID, mode: mode)
        _ = try? await loadSnapshot(sessionID: sessionID, trackQueued: false)
        return epoch
    }

    func createAndStart(
        connectorId: String,
        projectId: String,
        agent: String,
        title: String?,
        cwd: String?,
        content: String,
        selections: [V2RuntimeSelectionScope: V2SelectionID],
        attachments: [V2LocalAttachment],
        clientMessageId: String
    ) async throws -> V2SessionCreateResponse {
        let context = AapMappingContext(
            deviceID: connectorId,
            projectID: projectId,
            connectorStatus: .online,
            serverTime: ""
        )
        let actions = try await sessionActions(for: context)
        var uploaded: [UploadedAttachmentRef] = []
        for attachment in attachments {
            let reference = try await transfer.upload(
                AttachmentUploadInput(
                    filename: attachment.name,
                    mimeType: attachment.mediaType,
                    data: attachment.data
                ),
                to: connectorId,
                sessionID: nil,
                cwd: cwd
            )
            uploaded.append(reference)
        }
        var parts: [AAPContentPart] = []
        if !content.isEmpty { parts.append(.text(content)) }
        for reference in uploaded {
            parts.append(.attachment(
                path: reference.path,
                mediaType: reference.mimeType,
                name: reference.name,
                sizeBytes: reference.sizeBytes
            ))
        }
        let selectionValues = Self.createSelectionValues(selections)
        let response = try await actions.create(
            clientRequestID: clientMessageId,
            agent: agent,
            cwd: cwd,
            title: title,
            selections: selectionValues.isEmpty ? nil : selectionValues,
            initialSendParts: parts.isEmpty ? nil : parts,
            initialClientMsgID: clientMessageId
        )
        let fullSession = try Self.fullSession(from: response.session)
        bridges[fullSession.id] = BridgeState(context: context)
        let meta = mapper.mapSessionMeta(session: fullSession, context: context)
        let createdAttachments: [V2CreatedAttachment]? = uploaded.isEmpty ? nil : zip(attachments, uploaded).map { pair in
            let (attachment, reference) = pair
            return V2CreatedAttachment(
                fileId: reference.path,
                name: reference.name,
                mediaType: reference.mimeType ?? attachment.mediaType,
                size: reference.sizeBytes,
                sha256: attachment.sha256 ?? "",
                path: reference.path
            )
        }
        return V2SessionCreateResponse(
            session: meta,
            attachments: createdAttachments,
            connectorResult: nil,
            serverTime: Date().ISO8601Format()
        )
    }

    /// The actions backend returns the lightweight core `AAPSession`; the
    /// mapper/state layer reads the full wire model. Both share the v0.1 wire
    /// shape, so round-tripping through JSON widens it without losing fields.
    private static func fullSession(from session: AAPSession) throws -> AapSession {
        if let full = try? JSONValue(encoding: session).decode(as: AapSession.self) {
            return full
        }
        throw V2ClientFailure(kind: .invalidResponse, message: String(localized: "会话数据无法解析。"))
    }

    private func contentParts(
        sessionID: String,
        content: String,
        attachmentIDs: [V2AttachmentID]
    ) -> [AAPContentPart] {
        var parts: [AAPContentPart] = []
        if !content.isEmpty { parts.append(.text(content)) }
        for id in attachmentIDs {
            if let reference = uploadedRefs[sessionID]?[id] {
                parts.append(.attachment(
                    path: reference.path,
                    mediaType: reference.mimeType,
                    name: reference.name,
                    sizeBytes: reference.sizeBytes
                ))
            } else {
                let name = (id as NSString).lastPathComponent
                parts.append(.attachment(
                    path: id,
                    mediaType: nil,
                    name: name.isEmpty ? nil : name,
                    sizeBytes: nil
                ))
            }
        }
        return parts
    }

    private func actionResponse(for result: AAPSendResult) -> V2RuntimeActionResponse {
        var fields: [String: JSONValue] = ["outcome": .string(result.outcome)]
        if let turnID = result.turnID { fields["turnId"] = .string(turnID) }
        if let itemID = result.itemID { fields["itemId"] = .string(itemID) }
        if let queueID = result.queueID { fields["queueId"] = .string(queueID) }
        return V2RuntimeActionResponse(ok: true, result: .object(fields), error: nil)
    }

    private static func selectionID(in session: AapSession, forScope scope: String) -> String? {
        session.selections.first { selection in
            let role = selection.role.lowercased()
            let id = selection.id.lowercased()
            switch scope {
            case "model":
                return role == "model" || id == "model"
            case "effort":
                return role == "effort" || id == "effort"
            case "permission":
                return role == "mode" || role == "permission" || id == "mode" || id == "permission"
            default:
                return role == scope.lowercased() || id == scope.lowercased()
            }
        }?.id
    }

    private static func createSelectionValues(
        _ selections: [V2RuntimeSelectionScope: V2SelectionID]
    ) -> [String: JSONValue] {
        var values: [String: JSONValue] = [:]
        for (scope, value) in selections {
            switch scope.rawValue {
            case "model":
                if let decoded = AapSelectionIDCodec.decode(value) {
                    values["model"] = .string(decoded.model)
                    if let effort = decoded.effort { values["effort"] = .string(effort) }
                } else {
                    values["model"] = .string(value)
                }
            case "permission":
                values["mode"] = .string(value)
            case "effort":
                values["effort"] = .string(value)
            default:
                values[scope.rawValue] = .string(value)
            }
        }
        return values
    }

    // MARK: - Watch

    func updates(sessionID: String, clientId: String) async throws -> AsyncThrowingStream<V2SessionEvent, Error> {
        _ = clientId
        let context = try await resolvedContext(for: sessionID)
        let transport = try await sessionTransport(for: context)
        if bridges[sessionID]?.adapter.state == nil {
            _ = try await loadSnapshot(sessionID: sessionID, trackQueued: false)
        }
        let raw = try await transport.watch(
            sessionID: sessionID,
            maxTurns: Self.snapshotMaxTurns,
            includeCommands: true,
            slotKinds: nil
        )
        return AsyncThrowingStream<V2SessionEvent, Error> { continuation in
            let task = Task {
                // A running subagent slot's rows live on the slot's own
                // watch stream (the main snapshot never carries child rows).
                // Each active timeline slot gets one watcher for the life of
                // this session stream; its rows enter the window as ordinary
                // stamped child rows (`content.parentItemId`), which the
                // SubAgent panel merges into the shown card.
                var slotWatchers: [String: Task<Void, Never>] = [:]
                func stopSlotWatchers() {
                    for (_, watcher) in slotWatchers { watcher.cancel() }
                    slotWatchers.removeAll()
                }
                func reconcileSlotWatchers() async {
                    let slots = await self.timelineSlots(sessionID: sessionID)
                    for slot in slots where Self.slotWatchableStatuses.contains(slot.status) {
                        if slotWatchers[slot.id] != nil { continue }
                        let card = await self.cardRowID(sessionID: sessionID, slot: slot)
                        slotWatchers[slot.id] = Task {
                            await self.runSlotWatch(
                                sessionID: sessionID,
                                slotID: slot.id,
                                cardRowID: card,
                                transport: transport,
                                continuation: continuation
                            )
                        }
                    }
                    let present = Set(slots.map(\.id))
                    for (slotID, watcher) in slotWatchers where !present.contains(slotID) {
                        watcher.cancel()
                        slotWatchers[slotID] = nil
                    }
                }
                do {
                    // Upstream v3 marks the view loaded when the watch
                    // stream's first frame (the snapshot) arrives
                    // (`aap-chat-controller.ts` `applySnapshot`), whether or
                    // not the snapshot changes anything. Our bridge drops an
                    // identical same-epoch snapshot without emitting an item
                    // event, so the "subscribed" signal has to come from the
                    // raw frame itself — otherwise a cached open whose
                    // snapshot equals the cache stays on "syncing" forever.
                    // `session.subscribed` is that internal signal (the legacy
                    // realtime socket sends the same event name).
                    var isFirst = true
                    for try await event in raw {
                        try Task.checkCancellation()
                        if isFirst {
                            isFirst = false
                            continuation.yield(await self.makeSessionEvent(
                                sessionID: sessionID,
                                type: "session.subscribed",
                                payload: .object([:])
                            ))
                        }
                        let mapped = await self.processWatchEvent(event, sessionID: sessionID, transport: transport)
                        for synthetic in mapped {
                            continuation.yield(await self.makeSessionEvent(
                                sessionID: sessionID,
                                type: synthetic.type,
                                payload: synthetic.payload
                            ))
                        }
                        if event.type == "snapshot" || event.type == "slot_summary_upsert" || event.type == "session_deleted" {
                            await reconcileSlotWatchers()
                        }
                    }
                    stopSlotWatchers()
                    continuation.finish()
                } catch is CancellationError {
                    stopSlotWatchers()
                    continuation.finish()
                } catch {
                    stopSlotWatchers()
                    if Task.isCancelled { continuation.finish() }
                    else { continuation.finish(throwing: error) }
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    /// Slot statuses whose slot timeline can still change (watch_slot is held
    /// only for these; a terminal slot's watcher ends on its own summary).
    private static let slotWatchableStatuses: Set<String> = ["running", "waiting_interaction"]
    private static let slotTerminalStatuses: Set<String> = ["completed", "failed", "cancelled", "ready"]

    private func timelineSlots(sessionID: String) -> [AapSlotSummary] {
        (bridges[sessionID]?.adapter.state?.slots ?? []).filter { $0.kind == "timeline" }
    }

    private func cardRowID(sessionID: String, slot: AapSlotSummary) -> String {
        let turns = bridges[sessionID]?.adapter.state?.turns ?? []
        return AapSnapshotMapper.cardRowID(for: slot, turns: turns)
    }

    /// One active subagent slot's live timeline: maps its snapshot, turn and
    /// item upserts to stamped child rows (`content.parentItemId` = the card
    /// row) and yields them as item updates into the session stream. Ends when
    /// the slot turns terminal or its stream closes; the outer session stream
    /// cancels it when the watch ends.
    private func runSlotWatch(
        sessionID: String,
        slotID: String,
        cardRowID: String,
        transport: AapSessionTransport,
        continuation: AsyncThrowingStream<V2SessionEvent, Error>.Continuation
    ) async {
        var turnSeqByID: [String: Int] = [:]
        var sentByID: [String: V2TimelineItem] = [:]
        do {
            let stream = try await transport.watchSlot(
                sessionID: sessionID,
                slotID: slotID,
                maxTurns: Self.slotWatchMaxTurns
            )
            for try await event in stream {
                if Task.isCancelled { break }
                var mapped: [V2TimelineItem] = []
                switch event.type {
                case "slot_snapshot":
                    if let snapshot = event.snapshot, snapshot.kind == "timeline" {
                        let turns = snapshot.turns ?? []
                        for turn in turns { turnSeqByID[turn.id] = turn.seq }
                        mapped = mapper.mapTimelineItems(
                            sessionID: sessionID,
                            turns: turns,
                            sessionUpdatedAt: snapshot.slot.updatedAt,
                            parentItemID: cardRowID
                        )
                    }
                case "turn_upsert":
                    if let turn = event.turn {
                        turnSeqByID[turn.id] = turn.seq
                        mapped = mapper.mapTimelineItems(
                            sessionID: sessionID,
                            turns: [turn],
                            sessionUpdatedAt: turn.startedAt,
                            parentItemID: cardRowID
                        )
                    }
                case "item_upsert":
                    if let item = event.item, let turnID = event.turnID,
                       let mappedItem = mapper.mapSlotItem(
                           item,
                           turnID: turnID,
                           turnSeq: turnSeqByID[turnID] ?? 0,
                           sessionID: sessionID,
                           parentItemID: cardRowID
                       ) {
                        mapped = [mappedItem]
                    }
                default:
                    break
                }
                for item in mapped {
                    guard sentByID[item.id] != item else { continue }
                    sentByID[item.id] = item
                    continuation.yield(await self.makeSessionEvent(
                        sessionID: sessionID,
                        type: "timeline.item_updated",
                        payload: .object(["item": item.raw])
                    ))
                }
                if event.type == "slot_summary_upsert",
                   let slot = event.slot,
                   Self.slotTerminalStatuses.contains(slot.status) {
                    break
                }
            }
        } catch {
            // A slot stream failing ends this watcher; the next main watch
            // event reconciles and starts it again while the slot is active.
        }
    }

    private func processWatchEvent(
        _ event: AapWatchEvent,
        sessionID: String,
        transport: AapSessionTransport
    ) async -> [AapSyntheticSessionEvent] {
        guard var bridge = bridges[sessionID] else { return [] }
        var docs = bridge.slotDocuments
        var aux = bridge.slotAux
        switch event.type {
        case "snapshot":
            if let snapshot = event.snapshot {
                docs = await updatedSlotDocuments(
                    existing: docs,
                    interactions: snapshot.interactions,
                    slots: snapshot.slots,
                    forceAllDocumentSlots: true,
                    transport: transport,
                    sessionID: sessionID
                )
                aux = await updatedSlotAux(
                    existing: aux,
                    slots: snapshot.slots,
                    forceAll: true,
                    transport: transport,
                    sessionID: sessionID
                )
            }
        case "interactions_upsert":
            let interactions = event.interactions ?? bridge.adapter.state?.interactions ?? []
            let slots = bridge.adapter.state?.slots ?? []
            docs = await updatedSlotDocuments(
                existing: docs,
                interactions: interactions,
                slots: slots,
                forceAllDocumentSlots: false,
                transport: transport,
                sessionID: sessionID
            )
        case "slot_summary_upsert":
            if let slot = event.slot, slot.kind == "document" {
                docs = await updatedSlotDocuments(
                    existing: docs,
                    interactions: bridge.adapter.state?.interactions ?? [],
                    slots: bridge.adapter.state?.slots ?? [],
                    forceSlotIDs: [slot.id],
                    transport: transport,
                    sessionID: sessionID
                )
            }
            if let slot = event.slot, slot.kind == "checklist" || slot.kind == "log" {
                var slots = bridge.adapter.state?.slots ?? []
                if let index = slots.firstIndex(where: { $0.id == slot.id }) {
                    slots[index] = slot
                } else {
                    slots.append(slot)
                }
                aux = await updatedSlotAux(
                    existing: aux,
                    slots: slots,
                    forceSlotIDs: [slot.id],
                    transport: transport,
                    sessionID: sessionID
                )
            }
        case "slot_deleted":
            if let slotID = event.slotID {
                docs.removeValue(forKey: slotID)
                aux.checklists.removeValue(forKey: slotID)
                aux.logs.removeValue(forKey: slotID)
            }
        default:
            break
        }
        bridge.slotDocuments = docs
        bridge.slotAux = aux
        let context: AapMappingContext
        if let cached = bridge.context {
            context = cached
        } else if let resolved = try? await resolvedContext(for: sessionID) {
            context = resolved
        } else {
            context = AapMappingContext(deviceID: "")
        }
        let mapped = bridge.adapter.ingest(
            event,
            context: context,
            slotDocuments: docs,
            slotAux: aux,
            now: Date()
        )
        bridges[sessionID] = bridge
        if event.type == "snapshot" {
            if let snapshot = event.snapshot {
                let raw = event.rawSnapshotJSON ?? (try? JSONValue(encoding: snapshot))
                if let raw {
                    await persistSnapshot(
                        raw,
                        sessionID: snapshot.session.id,
                        context: context,
                        slotDocuments: docs
                    )
                }
            }
        } else if event.type == "session_deleted" {
            sessionWriteEpochs[sessionID, default: 0] += 1
            pendingSnapshotSaves.removeValue(forKey: sessionID)?.cancel()
            if let snapshotCache, !context.deviceID.isEmpty {
                await snapshotCache.delete(deviceID: context.deviceID, sessionID: sessionID)
            }
        } else if Self.snapshotSavingEventTypes.contains(event.type) {
            scheduleSnapshotSave(sessionID: sessionID)
        }
        return mapped
    }

    // MARK: - Offline snapshot cache

    /// Owning device id for a session (live mapping context first, then the
    /// bridge's cached context); used for device-path attachment/file reads.
    func connectorID(for sessionID: String) async -> String? {
        if let context = await resolveContext(sessionID), !context.deviceID.isEmpty {
            return context.deviceID
        }
        if let cached = bridges[sessionID]?.context?.deviceID, !cached.isEmpty {
            return cached
        }
        return nil
    }

    /// Mapped seed from the scope-local raw snapshot cache for offline or
    /// cold-open restore. Never writes the cache; the repository marks the
    /// restored projection stale.
    func offlineSnapshot(sessionID: String) async -> AapOfflineSnapshot? {
        guard let snapshotCache else { return nil }
        let context = await resolveContext(sessionID)
        return await snapshotCache.offlineSnapshot(
            sessionID: sessionID,
            context: context,
            slotDocuments: [:],
            now: Date()
        )
    }

    private func protectedSnapshotKeys() async -> Set<String> {
        guard let protection else { return [] }
        return await protection.keys(pinnedOnly: false)
    }

    /// Writes a raw AAP snapshot payload to the offline cache (off the main
    /// actor, in this actor) and cancels any trailing debounced write.
    private func persistSnapshot(
        _ raw: JSONValue,
        sessionID: String,
        context: AapMappingContext,
        slotDocuments: [String: String] = [:]
    ) async {
        guard let snapshotCache, !context.deviceID.isEmpty else { return }
        pendingSnapshotSaves.removeValue(forKey: sessionID)?.cancel()
        // A newer raw snapshot supersedes any older debounced bridge write.
        sessionWriteEpochs[sessionID, default: 0] += 1
        let sessionEpoch = sessionWriteEpochs[sessionID, default: 0]
        let cacheEpoch = self.cacheEpoch
        let deviceEpoch = deviceEpochs[context.deviceID, default: 0]
        let protecting = await protectedSnapshotKeys()
        guard cacheEpoch == self.cacheEpoch,
              deviceEpoch == deviceEpochs[context.deviceID, default: 0],
              sessionEpoch == sessionWriteEpochs[sessionID, default: 0] else { return }
        await snapshotCache.savePreservingHistory(
            deviceID: context.deviceID,
            sessionID: sessionID,
            snapshot: raw,
            savedAt: Date(),
            protecting: protecting,
            slotDocuments: slotDocuments
        )
    }

    /// Persists the bridge's current merged view state (watch upserts and
    /// history merges included), so an offline relaunch sees the newest
    /// content the reader saw.
    private func persistBridgeSnapshot(sessionID: String) async {
        guard let snapshotCache, let bridge = bridges[sessionID],
              let state = bridge.adapter.state, !state.deleted,
              let raw = try? JSONValue(encoding: state.snapshot) else { return }
        let context: AapMappingContext
        if let cached = bridge.context {
            context = cached
        } else if let resolved = try? await resolvedContext(for: sessionID) {
            context = resolved
        } else {
            return
        }
        guard !context.deviceID.isEmpty else { return }
        let cacheEpoch = self.cacheEpoch
        let deviceEpoch = deviceEpochs[context.deviceID, default: 0]
        let sessionEpoch = sessionWriteEpochs[sessionID, default: 0]
        let protecting = await protectedSnapshotKeys()
        guard cacheEpoch == self.cacheEpoch,
              deviceEpoch == deviceEpochs[context.deviceID, default: 0],
              sessionEpoch == sessionWriteEpochs[sessionID, default: 0] else { return }
        await snapshotCache.savePreservingHistory(
            deviceID: context.deviceID,
            sessionID: state.session.id,
            snapshot: raw,
            savedAt: Date(),
            protecting: protecting,
            slotDocuments: bridge.slotDocuments
        )
    }

    /// Coalesces incremental watch writes: one trailing write per session
    /// after the debounce, matching the repository's persistence window.
    private func scheduleSnapshotSave(sessionID: String) {
        guard snapshotCache != nil, pendingSnapshotSaves[sessionID] == nil else { return }
        let task = Task { [weak self] in
            try? await Task.sleep(for: Self.snapshotSaveDebounce)
            guard !Task.isCancelled else { return }
            await self?.runScheduledSnapshotSave(sessionID: sessionID)
        }
        pendingSnapshotSaves[sessionID] = task
    }

    private func runScheduledSnapshotSave(sessionID: String) async {
        pendingSnapshotSaves.removeValue(forKey: sessionID)
        await persistBridgeSnapshot(sessionID: sessionID)
    }

    /// Persists trailing debounced snapshot writes immediately (entering the
    /// background or flushing the cache).
    func flushPendingSnapshots() async {
        let ids = Array(pendingSnapshotSaves.keys)
        for id in ids { pendingSnapshotSaves.removeValue(forKey: id)?.cancel() }
        for id in ids { await persistBridgeSnapshot(sessionID: id) }
    }

    private func makeSessionEvent(
        sessionID: String,
        type: String,
        payload: JSONValue
    ) -> V2SessionEvent {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let sequence: Int64
        if let previous = sequences[sessionID] {
            sequence = max(previous + 1, nowMs)
        } else {
            sequence = nowMs
        }
        sequences[sessionID] = sequence
        return V2SessionEvent(
            protocolVersion: "aap.v1",
            eventId: "aap-\(sessionID)-\(sequence)",
            sequence: Int(sequence),
            cursor: "seq:\(sequence)",
            type: type,
            sessionId: sessionID,
            emittedAt: Date().ISO8601Format(),
            payload: payload
        )
    }

    // MARK: - Helpers

    private func ensureSnapshot(sessionID: String) async throws {
        if bridges[sessionID]?.adapter.state == nil {
            _ = try await loadSnapshot(sessionID: sessionID, trackQueued: false)
        }
    }

    private func updatedSlotDocuments(
        existing: [String: String],
        interactions: [AapInteraction],
        slots: [AapSlotSummary],
        forceAllDocumentSlots: Bool = false,
        forceSlotIDs: Set<String> = [],
        transport: AapSessionTransport,
        sessionID: String
    ) async -> [String: String] {
        var docs = existing
        let documentSlots = Set(slots.filter { $0.kind == "document" }.map(\.id))
        var needed = Set(interactions.compactMap(\.slotID)).intersection(documentSlots)
        if forceAllDocumentSlots { needed.formUnion(documentSlots) }
        needed.formUnion(forceSlotIDs)
        for slotID in needed {
            if docs[slotID] != nil, !forceAllDocumentSlots, !forceSlotIDs.contains(slotID) { continue }
            if let snapshot = try? await transport.slotSnapshot(
                sessionID: sessionID,
                slotID: slotID,
                maxTurns: Self.slotWatchMaxTurns
            ), let text = snapshot.content ?? snapshot.text, !text.isEmpty {
                docs[slotID] = text
            }
        }
        return docs
    }

    /// Reads the checklist entries and background log output of the session's
    /// non-document slots (`get_slot`). Checklist snapshots are small and only
    /// exist when a runtime declared a plan/todo list; log slots only exist for
    /// background tasks. A `slot_summary_upsert` re-reads just that slot so a
    /// finished checklist or log reaches the mapped row in the same frame.
    private func updatedSlotAux(
        existing: AapSlotAux,
        slots: [AapSlotSummary],
        forceAll: Bool = false,
        forceSlotIDs: Set<String> = [],
        transport: AapSessionTransport,
        sessionID: String
    ) async -> AapSlotAux {
        var aux = existing
        if forceAll {
            let liveIDs = Set(slots.map(\.id))
            aux.checklists = aux.checklists.filter { liveIDs.contains($0.key) }
            aux.logs = aux.logs.filter { liveIDs.contains($0.key) }
        }
        for slot in slots where slot.kind == "checklist" || slot.kind == "log" {
            // A bulk snapshot read only pulls finished logs: a running task's
            // log text is not final yet and staging every live log could load
            // large unrelated slot payloads (its terminal summary upsert
            // re-reads it). Checklist snapshots are small and always read.
            if slot.kind == "log", forceAll, !Self.slotTerminalStatuses.contains(slot.status) { continue }
            let missing = slot.kind == "checklist"
                ? aux.checklists[slot.id] == nil
                : aux.logs[slot.id] == nil
            guard forceAll || forceSlotIDs.contains(slot.id) || missing else { continue }
            guard let snapshot = try? await transport.slotSnapshot(
                sessionID: sessionID,
                slotID: slot.id,
                maxTurns: Self.slotWatchMaxTurns
            ) else { continue }
            if slot.kind == "checklist" {
                if let entries = snapshot.entries { aux.checklists[slot.id] = entries }
            } else {
                aux.logs[slot.id] = AapLogSlotContent(
                    text: snapshot.text ?? "",
                    exitCode: snapshot.exitCode,
                    truncated: snapshot.truncated,
                    status: snapshot.slot.status
                )
            }
        }
        return aux
    }

    private static func beforeTurnSeq(forOrderSeq orderSeq: Int) -> Int {
        let turnSeq = orderSeq / AapSnapshotMapper.orderStride
        return orderSeq % AapSnapshotMapper.orderStride == 0 ? turnSeq : turnSeq + 1
    }

    func reset() {
        cacheEpoch += 1
        for task in pendingSnapshotSaves.values { task.cancel() }
        pendingSnapshotSaves.removeAll()
        bridges.removeAll()
        sequences.removeAll()
        uploadedRefs.removeAll()
    }

    /// Cancels pending debounced snapshot writes and invalidates in-flight
    /// ones (Settings "Clear cache"). Bridges stay alive; later watch events
    /// may cache the session again.
    func invalidateSnapshotWrites() {
        cacheEpoch += 1
        for task in pendingSnapshotSaves.values { task.cancel() }
        pendingSnapshotSaves.removeAll()
    }

    /// Drops in-memory bridge state and cancels pending snapshot writes for
    /// every session owned by `deviceID` (called before the device's cached
    /// snapshots are deleted on device removal / encryption-mode switch).
    /// The delete runs through the same snapshot cache actor, so it is
    /// ordered after any write that already passed the epoch guard.
    func forgetDevice(_ deviceID: String) async {
        deviceEpochs[deviceID, default: 0] += 1
        var ids: [String] = []
        for (id, bridge) in bridges where bridge.context?.deviceID == deviceID {
            ids.append(id)
        }
        for id in ids {
            pendingSnapshotSaves.removeValue(forKey: id)?.cancel()
            bridges.removeValue(forKey: id)
        }
        await snapshotCache?.delete(deviceID: deviceID)
    }
}
