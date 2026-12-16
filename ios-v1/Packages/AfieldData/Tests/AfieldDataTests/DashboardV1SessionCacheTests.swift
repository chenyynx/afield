import AfieldClientCore
import Foundation
import MeshCall
import Testing
@testable import AfieldData

@Suite struct DashboardV1SessionCacheTests {
    private let mapper = AapDashboardMapper()

    private func projectRecord(
        id: String,
        cwd: String,
        name: String,
        manual: Bool = true,
        pinned: Bool = false,
        archived: Bool = false,
        updatedAt: String = "2026-12-15T10:00:00.000Z"
    ) -> ProjectsListResponseProjectRecord {
        ProjectsListResponseProjectRecord(
            id: id,
            cwd: cwd,
            name: name,
            pinned: pinned,
            sortKey: "",
            archived: archived,
            manual: manual,
            createdAt: "2026-12-14T10:00:00.000Z",
            updatedAt: updatedAt
        )
    }

    private func aapSession(
        id: String = "claude:s1",
        title: String = "Fix sidebar",
        cwd: String? = "/repo",
        status: String = "idle",
        updatedAt: String = "2026-12-15T10:00:00.000Z",
        ext: [String: MeshCall.JSONValue]? = nil
    ) -> AAPSession {
        AAPSession(
            id: id,
            agent: AAPAgentRef(id: "claude", title: "Claude Code"),
            nativeSessionID: "native-1",
            title: title,
            summary: nil,
            cwd: cwd,
            branch: "main",
            status: status,
            turnCount: nil,
            pendingInteractionCount: nil,
            createdAt: "2026-12-14T10:00:00.000Z",
            updatedAt: updatedAt,
            capabilities: [:],
            selections: [],
            commands: [],
            actions: [],
            usage: nil,
            ext: ext
        )
    }

    private func summary(
        id: String,
        device: String = "dev1",
        title: String = "Summary",
        state: String = "idle",
        unread: Bool = false,
        pinned: Bool = false,
        updatedAt: String = "2026-12-15T10:00:00.000Z"
    ) -> SessionSummary {
        SessionSummary(
            id: id,
            title: title,
            agent: "claude",
            deviceID: device,
            cwd: "/repo",
            state: state,
            unread: unread,
            pinned: pinned,
            archived: false,
            hidden: false,
            updatedAt: updatedAt
        )
    }

    private func v2Meta(
        id: String,
        device: String = "dev1",
        title: String = "Cached",
        status: V2RuntimeStatus = .idle,
        pinned: Bool = false,
        updatedAt: String = "2026-12-15T09:00:00.000Z"
    ) -> V2SessionMeta {
        V2SessionMeta(
            id: id,
            connectorId: device,
            runtime: "claude",
            externalSessionId: nil,
            title: title,
            cwd: "/repo",
            status: status,
            takeover: true,
            connectorStatus: .offline,
            pinned: pinned,
            pinnedAt: nil,
            archived: false,
            archivedAt: nil,
            userArchived: false,
            sourceAvailability: "available",
            sourceAvailabilityReason: nil,
            sourceAvailabilityUpdatedAt: nil,
            sourceObservationOrigin: nil,
            archiveSource: nil,
            unread: false,
            lastReadSeq: 0,
            latestTurnEndSeq: 0,
            lastSyncedAt: updatedAt,
            sourceObservedAt: nil,
            lastActivityAt: updatedAt,
            lastItemAt: nil,
            lastItemOrderSeq: nil,
            sortAt: updatedAt,
            updatedSeq: 0
        )
    }

    @Test func mapsSessionsAndProjectsWithCanonicalCwdResolution() {
        let projects = [
            projectRecord(id: "p1", cwd: "/repo", name: "Repo"),
            projectRecord(id: "p2", cwd: "/old", name: "Old", archived: true),
        ]
        let session = aapSession(
            cwd: "/repo/.claude/worktrees/feature-x",
            ext: [
                "afield/pinned": .bool(true),
                "afield/sort_key": .string("a0"),
                "afield/unread": .bool(true),
                "afield/archived": .bool(false),
                "afield/hidden": .bool(false),
            ]
        )
        var cache = DashboardV1SessionCache()
        let changed = cache.applyDirect(deviceID: "dev1", sessions: [session], projects: projects)
        #expect(changed)

        let mapped = cache.mapped(
            deviceID: "dev1",
            connectorStatus: .online,
            accountID: "acct",
            deviceOS: "darwin"
        )
        #expect(mapped.sessions.count == 1)
        let meta = mapped.sessions[0]
        #expect(meta.id == "claude:s1")
        #expect(meta.connectorId == "dev1")
        #expect(meta.projectId == "p1")
        #expect(meta.runtime == "claude")
        #expect(meta.runtimeType == "claude")
        #expect(meta.runtimeName == "Claude Code")
        #expect(meta.externalSessionId == "native-1")
        #expect(meta.pinned)
        #expect(meta.unread)
        #expect(meta.takeover)
        #expect(meta.takeoverSupported == false)
        #expect(meta.changesSupported == false)
        #expect(meta.sortKey == "a0")
        #expect(meta.status == .idle)

        #expect(mapped.projects.map(\.id) == ["p1"])
        let project = mapped.projects[0]
        #expect(project.connectorId == "dev1")
        #expect(project.workspacePath == "/repo")
        #expect(project.manuallyCreated)
        #expect(project.activeSessionCount == 1)
        #expect(project.sidebarSessionCounts == V2ProjectSessionCounts(active: 1, archived: 0))
        #expect(project.lastActivityAt == "2026-12-15T10:00:00.000Z")
    }

    @Test func hiddenSessionsAreDroppedAndArchivedProjectsAreExcluded() {
        var cache = DashboardV1SessionCache()
        let hidden = aapSession(
            id: "claude:hidden",
            ext: ["afield/hidden": .bool(true)]
        )
        let visible = aapSession(id: "claude:visible")
        let projects = [
            projectRecord(id: "p1", cwd: "/repo", name: "Repo"),
            projectRecord(id: "p2", cwd: "/old", name: "Old", archived: true),
        ]
        cache.applyDirect(deviceID: "dev1", sessions: [hidden, visible], projects: projects)
        let mapped = cache.mapped(
            deviceID: "dev1",
            connectorStatus: .online,
            accountID: "acct",
            deviceOS: "darwin"
        )
        #expect(mapped.sessions.map(\.id) == ["claude:visible"])
        #expect(mapped.projects.map(\.id) == ["p1"])
        #expect(mapped.projects[0].activeSessionCount == 1)
    }

    @Test func watchEventsUpdateSessionFieldsAndDelete() throws {
        let projects = [projectRecord(id: "p1", cwd: "/repo", name: "Repo")]
        let original = aapSession(id: "claude:s1", title: "Initial", ext: nil)
        var cache = DashboardV1SessionCache()
        cache.applyDirect(deviceID: "dev1", sessions: [original], projects: projects)

        let updated = aapSession(
            id: "claude:s1",
            title: "Renamed",
            status: "running",
            updatedAt: "2026-12-15T10:05:00.000Z",
            ext: [
                "afield/pinned": .bool(true),
                "afield/unread": .bool(true),
                "afield/archived": .bool(false),
            ]
        )
        let upsert = AAPSessionsWatchEvent(type: "session_upsert", session: updated)
        let changed = cache.applyWatchEvent(deviceID: "dev1", event: upsert)
        #expect(changed)
        var mapped = cache.mapped(deviceID: "dev1", connectorStatus: .online, accountID: "acct", deviceOS: "darwin")
        #expect(mapped.sessions.first?.title == "Renamed")
        #expect(mapped.sessions.first?.status == .running)
        #expect(mapped.sessions.first?.pinned == true)
        #expect(mapped.sessions.first?.projectId == "p1")

        let deleted = AAPSessionsWatchEvent(type: "session_deleted", sessionID: "claude:s1")
        let deletedChanged = cache.applyWatchEvent(deviceID: "dev1", event: deleted)
        #expect(deletedChanged)
        mapped = cache.mapped(deviceID: "dev1", connectorStatus: .online, accountID: "acct", deviceOS: "darwin")
        #expect(mapped.sessions.isEmpty)
        #expect(mapped.projects.first?.activeSessionCount == 0)

        let snapshot = AAPSessionsWatchEvent(type: "sessions_snapshot", sessions: [original])
        let snapshotChanged = cache.applyWatchEvent(deviceID: "dev1", event: snapshot)
        #expect(snapshotChanged)
        mapped = cache.mapped(deviceID: "dev1", connectorStatus: .online, accountID: "acct", deviceOS: "darwin")
        #expect(mapped.sessions.map(\.id) == ["claude:s1"])
        #expect(mapped.sessions.first?.title == "Initial")
    }

    @Test func projectsWatchRecomputesCountsAndUnbindsArchivedProject() {
        var cache = DashboardV1SessionCache()
        let session = aapSession()
        cache.applyDirect(
            deviceID: "dev1",
            sessions: [session],
            projects: [projectRecord(id: "p1", cwd: "/repo", name: "Repo")]
        )
        let projectsChanged = cache.applyProjects(
            deviceID: "dev1",
            projects: [projectRecord(id: "p1", cwd: "/repo", name: "Renamed", pinned: true)]
        )
        #expect(projectsChanged)
        var mapped = cache.mapped(deviceID: "dev1", connectorStatus: .online, accountID: "acct", deviceOS: "darwin")
        #expect(mapped.projects.first?.name == "Renamed")
        #expect(mapped.projects.first?.pinned == true)
        #expect(mapped.sessions.first?.projectId == "p1")

        let archivedChanged = cache.applyProjects(
            deviceID: "dev1",
            projects: [projectRecord(id: "p1", cwd: "/repo", name: "Renamed", archived: true)]
        )
        #expect(archivedChanged)
        mapped = cache.mapped(deviceID: "dev1", connectorStatus: .online, accountID: "acct", deviceOS: "darwin")
        #expect(mapped.projects.isEmpty)
        #expect(mapped.sessions.first?.projectId == nil)
    }

    @Test func controlFallbackKeepsLiveSliceAndSeedsOfflineDigest() {
        var cache = DashboardV1SessionCache()
        cache.applyDirect(
            deviceID: "dev1",
            sessions: [aapSession()],
            projects: []
        )
        // A late plaintext "encrypted" marker must not downgrade a live
        // client-tunnel slice; the slice and its ok status stay (Rule 2).
        let encryptedChanged = cache.applyControl(deviceID: "dev1", status: "encrypted", value: nil)
        #expect(!encryptedChanged)
        #expect(cache.deviceStatus(deviceID: "dev1") == "ok")
        let live = cache.mapped(deviceID: "dev1", connectorStatus: .online, accountID: "acct", deviceOS: "darwin")
        #expect(live.sessions.map(\.id) == ["claude:s1"])

        // Without a live tunnel slice the same marker records the encrypted placeholder.
        var encrypted = DashboardV1SessionCache()
        let placeholderChanged = encrypted.applyControl(deviceID: "dev2", status: "encrypted", value: nil)
        #expect(placeholderChanged)
        #expect(encrypted.deviceStatus(deviceID: "dev2") == "encrypted")
        let empty = encrypted.mapped(deviceID: "dev2", connectorStatus: .online, accountID: "acct", deviceOS: "darwin")
        #expect(empty.sessions.isEmpty)
        #expect(empty.projects.isEmpty)

        var offline = DashboardV1SessionCache()
        let summary = SessionSummary(
            id: "claude:s2",
            title: "Digest",
            agent: "claude",
            deviceID: "dev1",
            cwd: "/repo",
            state: "waiting",
            unread: true,
            pinned: false,
            archived: false,
            hidden: false,
            updatedAt: "2026-12-15T09:00:00.000Z"
        )
        let payload = SessionListPayload(sessions: [summary], projects: ["/repo"])
        let offlineChanged = offline.applyControl(deviceID: "dev1", status: "offline", value: payload)
        #expect(offlineChanged)
        #expect(offline.deviceStatus(deviceID: "dev1") == "offline")
        let mapped = offline.mapped(deviceID: "dev1", connectorStatus: .offline, accountID: "acct", deviceOS: "darwin")
        #expect(mapped.sessions.map(\.id) == ["claude:s2"])
        #expect(mapped.sessions.first?.unread == true)
        #expect(mapped.sessions.first?.status == .waiting)
        #expect(mapped.sessions.first?.connectorStatus == .offline)
    }

    @Test func mapperSummaryAndControlProjectResolution() {
        let projects = [projectRecord(id: "p1", cwd: "/repo", name: "Repo")]
        let summary = SessionSummary(
            id: "claude:s1",
            title: "Summary",
            agent: "claude",
            deviceID: "dev1",
            cwd: "/repo",
            state: "error",
            unread: false,
            pinned: true,
            archived: false,
            hidden: false,
            updatedAt: "2026-12-15T10:00:00.000Z"
        )
        #expect(AapDashboardMapper.projectID(forCwd: "/repo", projects: projects, deviceOS: "darwin") == "p1")
        var cache = DashboardV1SessionCache()
        cache.applyControl(deviceID: "dev1", status: "ok", value: SessionListPayload(sessions: [summary], projects: ["/repo"]))
        let mapped = cache.mapped(deviceID: "dev1", connectorStatus: .online, accountID: "acct", deviceOS: "darwin")
        #expect(mapped.sessions.first?.projectId == nil)
        #expect(mapped.sessions.first?.status == .error)
        #expect(mapped.sessions.first?.pinned == true)
        #expect(mapper.mapSummary(summary, deviceID: "dev1", connectorStatus: .online, projectID: "p1").projectId == "p1")
    }

    @Test func controlOkReplacesTheDeviceSliceAndNonOkKeepsItStale() {
        var cache = DashboardV1SessionCache()
        let first = SessionListPayload(sessions: [summary(id: "claude:s1")], projects: ["/repo"])
        #expect(cache.applyControl(deviceID: "dev1", status: "ok", value: first))
        #expect(cache.deviceStatus(deviceID: "dev1") == "ok")
        var mapped = cache.mapped(deviceID: "dev1", connectorStatus: .online, accountID: "acct", deviceOS: "darwin")
        #expect(mapped.sessions.map(\.id) == ["claude:s1"])

        // Rule 1: the next ok replaces that device's whole slice.
        let second = SessionListPayload(sessions: [summary(id: "claude:s2", state: "running")], projects: [])
        #expect(cache.applyControl(deviceID: "dev1", status: "ok", value: second))
        mapped = cache.mapped(deviceID: "dev1", connectorStatus: .online, accountID: "acct", deviceOS: "darwin")
        #expect(mapped.sessions.map(\.id) == ["claude:s2"])
        #expect(mapped.sessions.first?.status == .running)

        // Rule 3: offline / timeout / error keep the cached slice as stale.
        for status in ["offline", "timeout", "error"] {
            #expect(cache.applyControl(deviceID: "dev1", status: status, value: nil))
            #expect(cache.deviceStatus(deviceID: "dev1") == status)
            mapped = cache.mapped(deviceID: "dev1", connectorStatus: .offline, accountID: "acct", deviceOS: "darwin")
            #expect(mapped.sessions.map(\.id) == ["claude:s2"])
        }

        // Another device's result never touches dev1's slice.
        #expect(cache.applyControl(deviceID: "dev2", status: "ok", value: SessionListPayload(sessions: [], projects: [])))
        mapped = cache.mapped(deviceID: "dev1", connectorStatus: .offline, accountID: "acct", deviceOS: "darwin")
        #expect(mapped.sessions.map(\.id) == ["claude:s2"])
    }

    @Test func seededRowsStartOfflineAndStaleUntilAReadReplacesOrKeepsThem() {
        var cache = DashboardV1SessionCache()
        cache.seed(
            deviceID: "dev1",
            sessions: [
                MergedSessionItem(meta: v2Meta(id: "claude:cached", title: "Cached", pinned: true)),
                MergedSessionItem(meta: v2Meta(id: "claude:cached2", status: .running, updatedAt: "2026-12-15T08:00:00.000Z")),
            ]
        )
        #expect(cache.deviceStatus(deviceID: "dev1") == "offline")
        var mapped = cache.mapped(deviceID: "dev1", connectorStatus: .offline, accountID: "acct", deviceOS: "darwin")
        #expect(mapped.sessions.map(\.id) == ["claude:cached", "claude:cached2"])
        #expect(mapped.sessions.first?.pinned == true)
        #expect(mapped.sessions.last?.status == .running)

        // A failed refresh keeps the seeded rows (Rule 3).
        cache.applyControl(deviceID: "dev1", status: "offline", value: nil)
        #expect(cache.deviceStatus(deviceID: "dev1") == "offline")
        mapped = cache.mapped(deviceID: "dev1", connectorStatus: .offline, accountID: "acct", deviceOS: "darwin")
        #expect(mapped.sessions.map(\.id) == ["claude:cached", "claude:cached2"])

        // An ok read replaces them (Rule 1).
        #expect(cache.applyControl(
            deviceID: "dev1",
            status: "ok",
            value: SessionListPayload(sessions: [summary(id: "claude:live")], projects: ["/repo"])
        ))
        mapped = cache.mapped(deviceID: "dev1", connectorStatus: .online, accountID: "acct", deviceOS: "darwin")
        #expect(mapped.sessions.map(\.id) == ["claude:live"])

        // Seeding again never overrides the live slice.
        cache.seed(deviceID: "dev1", sessions: [MergedSessionItem(meta: v2Meta(id: "claude:cached"))])
        mapped = cache.mapped(deviceID: "dev1", connectorStatus: .online, accountID: "acct", deviceOS: "darwin")
        #expect(mapped.sessions.map(\.id) == ["claude:live"])
    }

    @Test func mergedSessionsFollowTheV3GlobalOrderAcrossDevices() {
        var cache = DashboardV1SessionCache()
        let pinned = aapSession(id: "claude:pinned", updatedAt: "2026-12-15T08:00:00.000Z", ext: ["afield/pinned": .bool(true)])
        let lateA = aapSession(id: "claude:late-a", updatedAt: "2026-12-15T10:00:00.000Z")
        let lateB = aapSession(id: "claude:late-b", updatedAt: "2026-12-15T10:00:00.000Z")
        let early = aapSession(id: "claude:early", updatedAt: "2026-12-15T09:00:00.000Z")
        cache.applyDirect(deviceID: "dev2", sessions: [lateB], projects: [])
        cache.applyDirect(deviceID: "dev1", sessions: [early, lateA, pinned], projects: [])
        let merged = cache.mergedMappedSessions(
            deviceIDs: ["dev1", "dev2"],
            connectorStatusByDevice: ["dev1": .online, "dev2": .offline],
            deviceOSByDevice: ["dev1": "darwin"]
        )
        // Rule 5: pinned first; then updated_at DESC; device_id ASC; id ASC.
        #expect(merged.map(\.id) == ["claude:pinned", "claude:late-a", "claude:late-b", "claude:early"])
        #expect(merged.map(\.connectorStatus) == [.online, .online, .offline, .online])

        // Same device and timestamp breaks ties by id; devices outside
        // `deviceIDs` are left out; hidden rows never show.
        let hidden = aapSession(id: "claude:hidden", updatedAt: "2026-12-15T10:00:00.000Z", ext: ["afield/hidden": .bool(true)])
        let tieB = aapSession(id: "claude:b", updatedAt: "2026-12-15T10:00:00.000Z")
        let tieA = aapSession(id: "claude:a", updatedAt: "2026-12-15T10:00:00.000Z")
        cache.applyDirect(deviceID: "dev3", sessions: [tieB, hidden, tieA], projects: [])
        var single = cache.mergedMappedSessions(
            deviceIDs: ["dev3"],
            connectorStatusByDevice: ["dev3": .online],
            deviceOSByDevice: [:]
        )
        #expect(single.map(\.id) == ["claude:a", "claude:b"])
        single = cache.mergedMappedSessions(
            deviceIDs: ["dev1"],
            connectorStatusByDevice: [:],
            deviceOSByDevice: [:]
        )
        #expect(single.map(\.id) == ["claude:pinned", "claude:late-a", "claude:early"])
        #expect(single.map(\.connectorStatus) == [.unknown, .unknown, .unknown])
    }

    @Test func forgettingADeviceDropsItsSliceAndProjectsOnly() {
        var cache = DashboardV1SessionCache()
        cache.applyDirect(
            deviceID: "dev1",
            sessions: [aapSession(id: "claude:s1")],
            projects: [projectRecord(id: "p1", cwd: "/repo", name: "Repo")]
        )
        cache.applyDirect(deviceID: "dev2", sessions: [aapSession(id: "claude:s2")], projects: [])
        cache.forgetDevices(["dev1"])
        #expect(!cache.hasSlice(deviceID: "dev1"))
        #expect(!cache.hasProjectRecords(deviceID: "dev1"))
        #expect(cache.deviceStatus(deviceID: "dev1") == nil)
        #expect(cache.hasSlice(deviceID: "dev2"))
        let mapped = cache.mapped(deviceID: "dev1", connectorStatus: .online, accountID: "acct", deviceOS: "darwin")
        #expect(mapped.sessions.isEmpty)
        #expect(mapped.projects.isEmpty)
    }
}
