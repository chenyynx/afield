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

    @Test func epochChangeSnapshotRequestsAuthoritativeRefetch() throws {
        let snapshot = try AapFixtures.snapshot("snapshot_idle.json")
        var adapter = AapSessionLiveAdapter()
        adapter.loadSnapshot(snapshot, context: AapFixtures.context)
        var next = snapshot
        next.epoch = "ep_rewound"
        let events = adapter.ingest(try snapshotEvent(next), context: AapFixtures.context)
        #expect(events.map(\.type) == ["session.refetch_required"])
        #expect(adapter.epoch == "ep_rewound")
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
