import AfieldClientCore
import AfieldData
import Foundation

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
    static let snapshotMaxTurns = 20
    private static let exportPageTurns = 50
    private static let maximumExportPages = 500

    private struct BridgeState {
        var context: AapMappingContext?
        var adapter = AapSessionLiveAdapter()
        var slotDocuments: [String: String] = [:]
    }

    private let runtime: V1SessionRuntime
    private let resolveContext: AapSessionContextResolver
    private let mapper = AapSnapshotMapper()
    private var bridges: [String: BridgeState] = [:]
    private var sequences: [String: Int64] = [:]

    init(runtime: V1SessionRuntime, resolveContext: @escaping AapSessionContextResolver) {
        self.runtime = runtime
        self.resolveContext = resolveContext
    }

    // MARK: - Context

    private func resolvedContext(for sessionID: String) async throws -> AapMappingContext {
        if let fresh = await resolveContext(sessionID) {
            bridges[sessionID, default: BridgeState()].context = fresh
            return fresh
        }
        if let cached = bridges[sessionID]?.context { return cached }
        throw V2ClientFailure(kind: .unavailable, message: String(localized: "无法确定会话所在设备。"))
    }

    private func sessionTransport(for context: AapMappingContext) async throws -> AapSessionTransport {
        try await runtime.pool.aapSessionTransport(for: context.deviceID)
    }

    // MARK: - Read

    @discardableResult
    func loadSnapshot(sessionID: String, maxTurns: Int? = nil) async throws -> V2SessionSnapshot {
        let context = try await resolvedContext(for: sessionID)
        let transport = try await sessionTransport(for: context)
        let snapshot = try await transport.snapshot(
            sessionID: sessionID,
            maxTurns: maxTurns ?? Self.snapshotMaxTurns,
            includeCommands: true,
            slotKinds: nil
        )
        let existingDocs = bridges[sessionID]?.slotDocuments ?? [:]
        let docs = await updatedSlotDocuments(
            existing: existingDocs,
            interactions: snapshot.interactions,
            slots: snapshot.slots,
            forceAllDocumentSlots: true,
            transport: transport,
            sessionID: sessionID
        )
        var bridge = bridges[sessionID] ?? BridgeState()
        let mapped = bridge.adapter.loadSnapshot(
            snapshot, context: context, slotDocuments: docs, now: Date()
        )
        bridge.context = context
        bridge.slotDocuments = docs
        bridges[sessionID] = bridge
        return mapped
    }

    func loadOlder(
        sessionID: String,
        beforeOrderSeq: Int,
        maxTurns: Int
    ) async throws -> V2SessionTimelinePage {
        if bridges[sessionID]?.adapter.state == nil {
            _ = try await loadSnapshot(sessionID: sessionID)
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
            maxTurns: max(1, maxTurns)
        )
        let page = try bridge.adapter.mergeHistory(
            slice,
            sessionUpdatedAt: bridge.adapter.session?.updatedAt ?? ""
        )
        bridges[sessionID] = bridge
        return V2SessionTimelinePage(
            sessionId: sessionID,
            items: page.items,
            nextSeq: page.nextSeq,
            hasMore: page.hasMore,
            serverTime: nil,
            excludesAgentChildren: false,
            deferredActivity: false,
            pageBy: "turn",
            turnPartial: false,
            firstTurnStartSeq: page.items.first?.orderSeq
        )
    }

    func latestPage(sessionID: String, limit: Int) async throws -> V2SessionTimelinePage {
        _ = limit
        let snapshot = try await loadSnapshot(sessionID: sessionID)
        return V2SessionTimelinePage(
            sessionId: snapshot.session.id,
            items: snapshot.timeline.items,
            nextSeq: snapshot.timeline.nextSeq,
            hasMore: snapshot.timeline.hasMore,
            serverTime: snapshot.serverTime,
            excludesAgentChildren: false,
            deferredActivity: false
        )
    }

    func timelineItem(sessionID: String, itemID: V2TimelineItemID) async throws -> V2TimelineItem {
        if let item = findItem(sessionID: sessionID, itemID: itemID) { return item }
        _ = try await loadSnapshot(sessionID: sessionID)
        if let item = findItem(sessionID: sessionID, itemID: itemID) { return item }
        throw V2ClientFailure(kind: .unavailable, message: String(localized: "无法找到该时间线条目。"))
    }

    private func findItem(sessionID: String, itemID: V2TimelineItemID) -> V2TimelineItem? {
        guard let state = bridges[sessionID]?.adapter.state else { return nil }
        for turn in state.turns {
            for item in turn.items where item.id == itemID || item.stableID == itemID {
                if let mapped = mapper.mapTimelineItem(
                    item, turn: turn, sessionID: state.session.id,
                    sessionUpdatedAt: state.session.updatedAt
                ) { return mapped }
            }
        }
        return nil
    }

    func childrenPage(
        sessionID: String,
        parentItemID: String,
        beforeOrderSeq: Int?,
        limit: Int
    ) async throws -> V2SessionTimelinePage {
        let context = try await resolvedContext(for: sessionID)
        let transport = try await sessionTransport(for: context)
        let maxTurns = max(20, min(max(limit, 1), 200))
        let slot = try await transport.slotSnapshot(
            sessionID: sessionID,
            slotID: parentItemID,
            maxTurns: maxTurns
        )
        let turns = slot.kind == "timeline" ? (slot.turns ?? []) : []
        let items = mapper.mapTimelineItems(
            sessionID: sessionID,
            turns: turns,
            sessionUpdatedAt: slot.slot.updatedAt
        )
        let filtered = beforeOrderSeq.map { boundary in
            items.filter { $0.orderSeq < boundary }
        } ?? items
        return V2SessionTimelinePage(
            sessionId: sessionID,
            items: filtered,
            nextSeq: (filtered.map(\.orderSeq).max() ?? 0) + 1,
            hasMore: false,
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
        let mapped = mapper.mapCatalogs(session: state.session, scopes: scopes)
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
        if let usage = mapper.mapUsage(state.session) { return usage }
        return V2ContextUsage(
            runtime: state.session.agent.id,
            totalTokens: 0,
            detail: detail.rawValue,
            source: "runtime",
            measuredAt: state.session.updatedAt
        )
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
        let snapshot = try await loadSnapshot(sessionID: sessionID)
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
                sessionUpdatedAt: state.session.updatedAt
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

    // MARK: - Watch

    func updates(sessionID: String, clientId: String) async throws -> AsyncThrowingStream<V2SessionEvent, Error> {
        _ = clientId
        let context = try await resolvedContext(for: sessionID)
        let transport = try await sessionTransport(for: context)
        if bridges[sessionID]?.adapter.state == nil {
            _ = try await loadSnapshot(sessionID: sessionID)
        }
        let raw = try await transport.watch(
            sessionID: sessionID,
            maxTurns: Self.snapshotMaxTurns,
            includeCommands: true,
            slotKinds: nil
        )
        return AsyncThrowingStream<V2SessionEvent, Error> { continuation in
            let task = Task {
                do {
                    var isFirst = true
                    for try await event in raw {
                        try Task.checkCancellation()
                        let mapped = await self.processWatchEvent(event, sessionID: sessionID, transport: transport)
                        if isFirst {
                            isFirst = false
                            continuation.yield(await self.makeSessionEvent(
                                sessionID: sessionID,
                                type: "session.subscribed",
                                payload: .object([:])
                            ))
                        }
                        for synthetic in mapped {
                            continuation.yield(await self.makeSessionEvent(
                                sessionID: sessionID,
                                type: synthetic.type,
                                payload: synthetic.payload
                            ))
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    if Task.isCancelled { continuation.finish() }
                    else { continuation.finish(throwing: error) }
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    private func processWatchEvent(
        _ event: AapWatchEvent,
        sessionID: String,
        transport: AapSessionTransport
    ) async -> [AapSyntheticSessionEvent] {
        guard var bridge = bridges[sessionID] else { return [] }
        var docs = bridge.slotDocuments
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
        case "slot_deleted":
            if let slotID = event.slotID { docs.removeValue(forKey: slotID) }
        default:
            break
        }
        bridge.slotDocuments = docs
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
            now: Date()
        )
        bridges[sessionID] = bridge
        return mapped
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
            _ = try await loadSnapshot(sessionID: sessionID)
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
                maxTurns: nil
            ), let text = snapshot.content ?? snapshot.text, !text.isEmpty {
                docs[slotID] = text
            }
        }
        return docs
    }

    private static func beforeTurnSeq(forOrderSeq orderSeq: Int) -> Int {
        let turnSeq = orderSeq / AapSnapshotMapper.orderStride
        return orderSeq % AapSnapshotMapper.orderStride == 0 ? turnSeq : turnSeq + 1
    }

    func reset() {
        bridges.removeAll()
        sequences.removeAll()
    }
}
