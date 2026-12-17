import AfieldClientCore
import Foundation
import MeshCall
import Testing
@testable import AfieldData

@Suite struct AapSessionLiveAdapterTests {
    private let mapper = AapSnapshotMapper()

    private func snapshotEvent(_ snapshot: AapSnapshot) throws -> AapWatchEvent {
        let json = String(data: try JSONEncoder().encode(snapshot), encoding: .utf8)!
        return try AapFixtures.decodeJSON(AapWatchEvent.self, from: "{\"type\":\"snapshot\",\"snapshot\":\(json)}")
    }

    @Test func loadSnapshotMapsTakeoverStateAndCatalogs() throws {
        let snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        var adapter = AapSessionLiveAdapter()
        let mapped = adapter.loadSnapshot(snapshot, context: AapFixtures.context)

        #expect(mapped.session.id == snapshot.session.id)
        #expect(mapped.session.takeover)
        #expect(mapped.session.takeoverSupported == false)
        #expect(adapter.epoch == snapshot.epoch)
        #expect(adapter.session?.id == snapshot.session.id)
        #expect(adapter.snapshot == snapshot)

        let catalogs = mapper.mapSelectionCatalogs(session: snapshot.session)
        #expect(catalogs.runtime == "claude")
        let model = try #require(catalogs.models.first { $0.id == "wb/deepseek-v4.1-flash" })
        #expect(model.isDefault)
        #expect(model.reasoningItems.count == 5)
        let high = try #require(model.reasoningItems.first { $0.id == "high" })
        #expect(high.isDefault)
        #expect(high.selectionID == "wb/deepseek-v4.1-flash\u{1F}high")
        #expect(AapSelectionIDCodec.decode(high.selectionID) == AapModelEffortSelection(model: "wb/deepseek-v4.1-flash", effort: "high"))
        #expect(AapSelectionIDCodec.decode("opus") == AapModelEffortSelection(model: "opus", effort: nil))
        #expect(AapSelectionIDCodec.decode("") == nil)
        #expect(catalogs.permissions.contains { $0.id == "bypassPermissions" && $0.isDefault })

        let modelsOnly = mapper.mapSelectionCatalogs(session: snapshot.session, scopes: ["model"])
        #expect(!modelsOnly.models.isEmpty)
        #expect(modelsOnly.permissions.isEmpty)
        let permissionsOnly = mapper.mapSelectionCatalogs(session: snapshot.session, scopes: ["permission"])
        #expect(permissionsOnly.models.isEmpty)
        #expect(!permissionsOnly.permissions.isEmpty)
    }

    @Test func selectionAndSessionUpdatesRefreshCurrentState() throws {
        let snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        var adapter = AapSessionLiveAdapter()
        adapter.loadSnapshot(snapshot, context: AapFixtures.context)

        var selections = snapshot.session.selections
        if let model = selections.firstIndex(where: { $0.role == "model" }) {
            selections[model].value = .string("opus")
        }
        if let effort = selections.firstIndex(where: { $0.role == "effort" }) {
            selections[effort].value = .string("low")
        }
        adapter.updateSelections(selections)
        let mapped = mapper.mapSelections(selections)
        #expect(mapped[.model] ?? nil == "opus")
        #expect(mapped[.effort] ?? nil == "low")
        let state = try #require(adapter.currentState(context: AapFixtures.context))
        #expect(state.selections[.model] ?? nil == "opus")
        #expect(state.selections[.effort] ?? nil == "low")

        var renamed = snapshot.session
        renamed.title = "Renamed session"
        adapter.updateSession(renamed)
        let meta = try #require(adapter.currentMeta(context: AapFixtures.context))
        #expect(meta.title == "Renamed session")
    }

    @Test func identicalSnapshotAfterSeedEmitsNoEvents() throws {
        let snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        var adapter = AapSessionLiveAdapter()
        adapter.loadSnapshot(snapshot, context: AapFixtures.context)
        let events = adapter.ingest(try snapshotEvent(snapshot), context: AapFixtures.context)
        #expect(events.isEmpty)
    }

    @Test func itemUpsertMapsOnlyThatItemAndChecksEpoch() throws {
        let snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        var adapter = AapSessionLiveAdapter()
        adapter.loadSnapshot(snapshot, context: AapFixtures.context)
        let turn = try #require(snapshot.turns.first)
        let itemID = "m_msg_a341e9c9-d46f-40fb-8766-3b228a57baa5_1"

        let event = try AapFixtures.decodeJSON(
            AapWatchEvent.self,
            from: """
            {"type":"item_upsert","epoch":"\(snapshot.epoch)","turn_id":"\(turn.id)","item":{"id":"\(itemID)","seq":2,"type":"message","parts":[{"type":"text","text":"收到！"}]}}
            """
        )
        let events = adapter.ingest(event, context: AapFixtures.context)
        #expect(events.map(\.type) == ["timeline.item_updated"])
        let raw = try #require(events.first?.payload["item"])
        let mapped = try raw.decode(as: V2TimelineItem.self)
        #expect(mapped.id == itemID)
        #expect(mapped.displayText == "收到！")

        let stale = try AapFixtures.decodeJSON(
            AapWatchEvent.self,
            from: """
            {"type":"item_upsert","epoch":"other-epoch","turn_id":"\(turn.id)","item":{"id":"\(itemID)","seq":2,"type":"message","parts":[{"type":"text","text":"ignored"}]}}
            """
        )
        #expect(adapter.ingest(stale, context: AapFixtures.context).isEmpty)
    }

    @Test func interactionsUpsertEmitsDecodableNoticeAndStateEvents() throws {
        let snapshot = try AapFixtures.snapshot("snapshot_plan_approval.json")
        var adapter = AapSessionLiveAdapter()
        let mapped = adapter.loadSnapshot(
            snapshot,
            context: AapFixtures.context,
            slotDocuments: ["plan": "# Plan\n\nDo the thing."]
        )
        #expect(mapped.notices.count == 1)
        #expect(mapped.notices.first?.message == "# Plan\n\nDo the thing.")

        let event = try AapFixtures.decodeJSON(
            AapWatchEvent.self,
            from: #"{"type":"interactions_upsert","interactions":[]}"#
        )
        let events = adapter.ingest(event, context: AapFixtures.context)
        let noticeEvent = try #require(events.first { $0.type == "runtime.notice.snapshot" })
        let noticesRaw = try #require(noticeEvent.payload["notices"])
        #expect(noticesRaw.arrayValue?.isEmpty == true)

        let metaEvent = try #require(events.first { $0.type == "session.meta.updated" })
        let metaRaw = try #require(metaEvent.payload["session"])
        let meta = try metaRaw.decode(as: V2SessionMeta.self)
        #expect(meta.id == snapshot.session.id)

        let stateEvent = try #require(events.first { $0.type == "runtime.state.updated" })
        let stateRaw = try #require(stateEvent.payload["state"])
        let state = try stateRaw.decode(as: V2RuntimeState.self)
        #expect(state.sessionId == snapshot.session.id)
    }

    @Test func slotSummaryUpsertReplacesActiveAgentCards() throws {
        var snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        let running = AapSlotSummary(
            id: "sub_1", kind: "timeline", role: "subagent", title: "Explore",
            status: "running", summary: nil, parentTurnID: snapshot.turns.first?.id,
            parentItemID: nil, capabilities: nil, updatedAt: snapshot.session.updatedAt,
            ext: nil
        )
        snapshot.slots = [running]
        var adapter = AapSessionLiveAdapter()
        let mapped = adapter.loadSnapshot(snapshot, context: AapFixtures.context)
        #expect(mapped.activeAgents.count == 1)

        let completedJSON = String(
            data: try JSONEncoder().encode(
                AapSlotSummary(
                    id: "sub_1", kind: "timeline", role: "subagent", title: "Explore",
                    status: "completed", summary: "done", parentTurnID: snapshot.turns.first?.id,
                    parentItemID: nil, capabilities: nil, updatedAt: snapshot.session.updatedAt,
                    ext: nil
                )
            ),
            encoding: .utf8
        )!
        let event = try AapFixtures.decodeJSON(
            AapWatchEvent.self,
            from: "{\"type\":\"slot_summary_upsert\",\"slot\":\(completedJSON)}"
        )
        let events = adapter.ingest(event, context: AapFixtures.context)
        let active = try #require(events.first { $0.type == "timeline.active_agents" })
        #expect(active.payload["items"]?.arrayValue?.isEmpty == true)
    }

    @Test func slotSummaryUpsertUpdatesTheDispatchCallCardInPlace() throws {
        var snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        let turnID = try #require(snapshot.turns.first?.id)
        // The turn's last row is an Agent dispatch call (`call-1`): the slot's
        // card replaces it, so the row id stays `call-1` through the run.
        let item = try AapFixtures.decodeJSON(
            AapTimelineItem.self,
            from: """
            {"id":"call-1","seq":3,"type":"tool","title":"Explore: Audit push notification chain","kind":"other","status":"in_progress","input":{"description":"Audit push notification chain","prompt":"check push","subagent_type":"Explore"},"ext":{"claude/tool":"Agent"}}
            """
        )
        snapshot.turns[0].items.append(item)
        let ext: [String: JSONValue] = [
            "claude/dispatch_item_id": .string("call-1"),
            "claude/subagent_type": .string("Explore"),
        ]
        let running = AapSlotSummary(
            id: "sub_call-1", kind: "timeline", role: "subagent",
            title: "Audit push notification chain", status: "running", summary: nil,
            parentTurnID: turnID, parentItemID: nil, capabilities: nil,
            updatedAt: snapshot.session.updatedAt, ext: ext
        )
        snapshot.slots = [running]
        var adapter = AapSessionLiveAdapter()
        let mapped = adapter.loadSnapshot(snapshot, context: AapFixtures.context)
        let row = try #require(mapped.timeline.items.first { $0.id == "call-1" })
        #expect(row.status == .running)
        #expect(row.raw["content"]?["kind"] == .string("agent_call"))
        #expect(row.raw["content"]?["slotId"]?.stringValue == "sub_call-1")
        #expect(row.raw["content"]?["prompt"]?.stringValue == "check push")
        #expect(mapped.activeAgents.map(\.id) == ["call-1"])

        let completed = AapSlotSummary(
            id: "sub_call-1", kind: "timeline", role: "subagent",
            title: "Audit push notification chain", status: "completed", summary: "found gaps",
            parentTurnID: turnID, parentItemID: nil, capabilities: nil,
            updatedAt: snapshot.session.updatedAt, ext: ext
        )
        let completedJSON = String(data: try JSONEncoder().encode(completed), encoding: .utf8)!
        let event = try AapFixtures.decodeJSON(
            AapWatchEvent.self,
            from: "{\"type\":\"slot_summary_upsert\",\"slot\":\(completedJSON)}"
        )
        let events = adapter.ingest(event, context: AapFixtures.context)
        let updated = try #require(events.first { $0.type == "timeline.item_updated" })
        let raw = try #require(updated.payload["item"])
        let card = try raw.decode(as: V2TimelineItem.self)
        #expect(card.id == "call-1")
        #expect(card.orderSeq == row.orderSeq)
        #expect(card.status == .done)
        #expect(card.raw["content"]?["summary"]?.stringValue == "found gaps")
        // No separate fallback row for a slot already rendered at its call.
        #expect(!events.contains { event in
            guard event.type == "timeline.item_created" || event.type == "timeline.item_updated",
                  let raw = event.payload["item"],
                  let item = try? raw.decode(as: V2TimelineItem.self) else { return false }
            return item.id == "sub_call-1"
        })
    }

    @Test func epochChangeSnapshotReplacesTheWholeView() throws {
        let snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        var adapter = AapSessionLiveAdapter()
        let seeded = adapter.loadSnapshot(snapshot, context: AapFixtures.context)
        var next = snapshot
        next.epoch = "ep_rewound"
        let events = adapter.ingest(try snapshotEvent(next), context: AapFixtures.context)
        // A new epoch is an authoritative reset: the snapshot itself replaces
        // the view (v3 replaces on every snapshot), nothing is carried over and
        // no refetch round is asked for.
        let replace = try #require(events.first)
        #expect(replace.type == "timeline.snapshot")
        #expect(!events.contains { $0.type == "session.refetch_required" })
        #expect(replace.payload["preserveOlder"]?.boolValue == false)
        let items = try #require(replace.payload["items"]).decode(as: [V2TimelineItem].self)
        #expect(items.count == seeded.timeline.items.count)
        #expect(adapter.epoch == "ep_rewound")
    }

    @Test func sameEpochSnapshotReplacesTheRangeAndAsksToKeepOlderRows() throws {
        let snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        var adapter = AapSessionLiveAdapter()
        let seeded = adapter.loadSnapshot(snapshot, context: AapFixtures.context)
        let fullCount = seeded.timeline.items.count

        // An identical snapshot stays quiet.
        #expect(adapter.ingest(try snapshotEvent(snapshot), context: AapFixtures.context).isEmpty)

        // A row the reconnect snapshot no longer carries is a deletion: the
        // watch snapshot replaces the range it covers instead of only
        // upserting the rows it still names (v3 `aap-chat-controller.ts`
        // `applySnapshot`), and the reader's older rows are carried across.
        var shrunk = snapshot
        let removedRawID = try #require(shrunk.turns.first?.items.last?.id)
        let removedID = try #require(seeded.timeline.items.last?.id)
        #expect(removedRawID == removedID)
        shrunk.turns[0].items.removeLast()
        let events = adapter.ingest(try snapshotEvent(shrunk), context: AapFixtures.context)
        let replace = try #require(events.first)
        #expect(replace.type == "timeline.snapshot")
        #expect(replace.payload["preserveOlder"]?.boolValue == true)
        let items = try #require(replace.payload["items"]).decode(as: [V2TimelineItem].self)
        #expect(items.count == fullCount - 1)
        #expect(!items.contains { $0.id == removedID })
        #expect(adapter.state?.turns.first?.items.count == 2)
    }

    @Test func mergeHistoryMapsSliceAndRejectsEpochMismatch() throws {
        let snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        var adapter = AapSessionLiveAdapter()
        adapter.loadSnapshot(snapshot, context: AapFixtures.context)

        let sliceJSON = """
        {"epoch":"\(snapshot.epoch)","has_more":true,"turns":[{"id":"older-turn","seq":0,"status":"completed","started_at":"2026-12-14T14:00:00.000Z","ended_at":"2026-12-14T14:01:00.000Z","items":[{"id":"old_msg","seq":0,"type":"message","parts":[{"type":"text","text":"old"}]}]}]}
        """
        let slice = try AapFixtures.decodeJSON(AapTimelineSlice.self, from: sliceJSON)
        let page = try adapter.mergeHistory(slice, sessionUpdatedAt: snapshot.session.updatedAt)
        #expect(page.sessionID == snapshot.session.id)
        #expect(page.items.map(\.id) == ["old_msg"])
        #expect(page.items.first?.displayText == "old")
        #expect(page.hasMore)
        #expect(adapter.state?.turns.contains { $0.id == "older-turn" } == true)

        let staleJSON = sliceJSON.replacingOccurrences(of: snapshot.epoch, with: "other-epoch")
        let stale = try AapFixtures.decodeJSON(AapTimelineSlice.self, from: staleJSON)
        do {
            _ = try adapter.mergeHistory(stale, sessionUpdatedAt: snapshot.session.updatedAt)
            Issue.record("expected epoch mismatch")
        } catch let error as AapSessionViewStateError {
            #expect(error == .epochMismatch(sliceEpoch: "other-epoch", viewEpoch: snapshot.epoch))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }
}
