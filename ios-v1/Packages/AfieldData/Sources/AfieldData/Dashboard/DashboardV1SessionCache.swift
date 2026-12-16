import AfieldClientCore
import Foundation

/// One device's mapped dashboard rows.
public struct DashboardV1DeviceMapping: Sendable, Equatable {
    public let projects: [V2Project]
    public let sessions: [V2SessionMeta]

    public init(projects: [V2Project], sessions: [V2SessionMeta]) {
        self.projects = projects
        self.sessions = sessions
    }
}

/// Pure cross-device session/project state for the v1 dashboard: wraps the
/// shared `SessionMerger` per-device merge state (the five rules in
/// `contracts/afield-v1/session-merge-vectors.json`: `ok` replaces that
/// device's slice, non-ok keeps it as stale, encrypted never wipes, E2EE is
/// local-only) and keeps the raw AAP session + project records needed to map
/// back to `V2SessionMeta`/`V2Project`.
public struct DashboardV1SessionCache: Sendable {
    private var merger: SessionMerger
    private var rawSessions: [String: [String: AAPSession]] = [:]
    private var projectRecords: [String: [ProjectsListResponseProjectRecord]] = [:]
    private let mapper = AapDashboardMapper()

    public init(
        initialCache: [String: DeviceSessionSlice] = [:],
        localE2EEDevices: Set<String> = []
    ) {
        merger = SessionMerger(initialCache: initialCache, localE2EEDevices: localE2EEDevices)
    }

    public mutating func retainDevices(_ validIDs: Set<String>) {
        merger.retainDevices(validIDs)
        for id in rawSessions.keys where !validIDs.contains(id) {
            rawSessions.removeValue(forKey: id)
        }
        for id in projectRecords.keys where !validIDs.contains(id) {
            projectRecords.removeValue(forKey: id)
        }
    }

    /// Seeds one device's slice from the client's offline cache (v3
    /// `createSessionMergeState`): rows start as offline + stale until a live
    /// read replaces the slice or keeps it as stale.
    public mutating func seed(deviceID: String, sessions: [MergedSessionItem]) {
        merger.seed(deviceID: deviceID, sessions: sessions)
    }

    /// Drops every trace of the given removed devices.
    public mutating func forgetDevices(_ ids: Set<String>) {
        merger.removeDevices(ids)
        for id in ids {
            rawSessions.removeValue(forKey: id)
            projectRecords.removeValue(forKey: id)
        }
    }

    /// Applies a full direct-tunnel read (`get_sessions` + `list_projects`).
    /// Returns whether the stored slice or records changed.
    @discardableResult
    public mutating func applyDirect(
        deviceID: String,
        sessions: [AAPSession],
        projects: [ProjectsListResponseProjectRecord]
    ) -> Bool {
        let previousSlice = merger.slices[deviceID]
        let previousRaw = rawSessions[deviceID]
        let previousProjects = projectRecords[deviceID]

        let nextRaw = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        rawSessions[deviceID] = nextRaw
        projectRecords[deviceID] = projects
        let event = AAPSessionsWatchEvent(type: "sessions_snapshot", sessions: sessions)
        _ = merger.applyWatchEvent(deviceID: deviceID, event: event)
        return previousSlice != merger.slices[deviceID]
            || previousRaw != nextRaw
            || previousProjects != projects
    }

    /// Applies one `aap.v1.Sessions/watch_sessions` frame.
    @discardableResult
    public mutating func applyWatchEvent(deviceID: String, event: AAPSessionsWatchEvent) -> Bool {
        let previousRaw = rawSessions[deviceID] ?? [:]
        var nextRaw = previousRaw
        switch event.type {
        case "sessions_snapshot":
            let sessions = event.sessions ?? []
            nextRaw = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        case "session_upsert":
            guard let session = event.session else { return false }
            nextRaw[session.id] = session
        case "session_deleted":
            guard let sessionID = event.sessionID else { return false }
            nextRaw.removeValue(forKey: sessionID)
        default:
            return false
        }
        let sliceChanged = merger.applyWatchEvent(deviceID: deviceID, event: event)
        rawSessions[deviceID] = nextRaw
        return sliceChanged || previousRaw != nextRaw
    }

    /// Applies one `afield.v1.Device/watch` project list.
    @discardableResult
    public mutating func applyProjects(
        deviceID: String,
        projects: [ProjectsListResponseProjectRecord]
    ) -> Bool {
        let previous = projectRecords[deviceID]
        guard previous != projects else { return false }
        projectRecords[deviceID] = projects
        return true
    }

    /// Applies one `afield.v1.Control/list_sessions_once` result as the
    /// fallback for offline / encrypted / tunnel-failed devices.
    @discardableResult
    public mutating func applyControl(
        deviceID: String,
        status: String,
        value: SessionListPayload?
    ) -> Bool {
        let previousSlice = merger.slices[deviceID]
        let previousState = merger.deviceStates[deviceID]
        let previousRaw = rawSessions[deviceID]

        func controlSlice(_ value: SessionListPayload?) -> DeviceSessionSlice {
            let sessions = (value?.sessions ?? []).map { MergedSessionItem(summary: $0) }
            return DeviceSessionSlice(projects: value?.projects ?? [], sessions: sessions)
        }

        switch status {
        case "ok":
            rawSessions[deviceID] = nil
            merger.apply(SessionMergeEvent(
                source: .controlPlane,
                deviceID: deviceID,
                status: "ok",
                value: controlSlice(value)
            ))
        case "offline", "timeout":
            if let value, merger.slices[deviceID] == nil {
                rawSessions[deviceID] = nil
                merger.apply(SessionMergeEvent(
                    source: .controlPlane,
                    deviceID: deviceID,
                    status: "ok",
                    value: controlSlice(value)
                ))
            }
            merger.apply(SessionMergeEvent(
                source: .controlPlane,
                deviceID: deviceID,
                status: status
            ))
        case "encrypted":
            merger.apply(SessionMergeEvent(
                source: .controlPlane,
                deviceID: deviceID,
                status: "encrypted"
            ))
        default:
            merger.apply(SessionMergeEvent(
                source: .controlPlane,
                deviceID: deviceID,
                status: "error",
                errorCode: status
            ))
        }
        return previousSlice != merger.slices[deviceID]
            || previousState != merger.deviceStates[deviceID]
            || previousRaw != rawSessions[deviceID]
    }

    /// Maps one device's current slice + project records to the dashboard
    /// shapes. Hidden sessions are suppressed (the connector keeps them in
    /// every list and each client drops them), and archived projects are left
    /// out of the project list.
    public func mapped(
        deviceID: String,
        connectorStatus: V2ConnectorPresence,
        accountID: String,
        deviceOS: String?
    ) -> DashboardV1DeviceMapping {
        let records = projectRecords[deviceID] ?? []
        let activeRecords = records.filter { !$0.archived }
        let items = merger.slices[deviceID]?.sessions ?? []

        var sessions: [V2SessionMeta] = []
        sessions.reserveCapacity(items.count)
        for item in items {
            if let mapped = mapItem(
                item,
                deviceID: deviceID,
                connectorStatus: connectorStatus,
                deviceOS: deviceOS
            ) {
                sessions.append(mapped)
            }
        }
        let projects = activeRecords.map {
            mapper.mapProject(
                $0,
                connectorID: deviceID,
                accountID: accountID,
                sessions: sessions
            )
        }
        return DashboardV1DeviceMapping(projects: projects, sessions: sessions)
    }

    /// All visible sessions across devices in the v3 global order
    /// (`SessionMerger.mergedSessions`: pinned first, then `updated_at` DESC,
    /// `device_id` ASC, `id` ASC). Devices not in `deviceIDs` are ignored.
    public func mergedMappedSessions(
        deviceIDs: [String],
        connectorStatusByDevice: [String: V2ConnectorPresence],
        deviceOSByDevice: [String: String]
    ) -> [V2SessionMeta] {
        let allowed = Set(deviceIDs)
        var sessions: [V2SessionMeta] = []
        let merged = merger.mergedSessions(sortMode: .recent)
        sessions.reserveCapacity(merged.count)
        for item in merged where allowed.contains(item.deviceID) {
            if let mapped = mapItem(
                item,
                deviceID: item.deviceID,
                connectorStatus: connectorStatusByDevice[item.deviceID] ?? .unknown,
                deviceOS: deviceOSByDevice[item.deviceID]
            ) {
                sessions.append(mapped)
            }
        }
        return sessions
    }

    private func mapItem(
        _ item: MergedSessionItem,
        deviceID: String,
        connectorStatus: V2ConnectorPresence,
        deviceOS: String?
    ) -> V2SessionMeta? {
        let records = projectRecords[deviceID] ?? []
        let raw = rawSessions[deviceID] ?? [:]
        if let session = raw[item.id] {
            guard !session.isHidden else { return nil }
            let projectID = AapDashboardMapper.projectID(
                forCwd: session.cwd, projects: records, deviceOS: deviceOS
            )
            return mapper.mapSession(
                session,
                connectorID: deviceID,
                connectorStatus: connectorStatus,
                projectID: projectID
            )
        }
        guard !item.hidden else { return nil }
        let projectID = AapDashboardMapper.projectID(
            forCwd: item.cwd, projects: records, deviceOS: deviceOS
        )
        return mapper.mapMerged(
            item,
            connectorStatus: connectorStatus,
            projectID: projectID
        )
    }

    public func deviceStatus(deviceID: String) -> String? {
        merger.deviceStates[deviceID]?.status
    }

    /// Whether this device's persistent project records have been read (a
    /// `Device/watch` snapshot or an explicit `list_projects`); until then the
    /// restored cached project rows stand in for them.
    public func hasProjectRecords(deviceID: String) -> Bool {
        projectRecords[deviceID] != nil
    }

    public func hasSlice(deviceID: String) -> Bool {
        merger.slices[deviceID] != nil
    }

    public func slice(for deviceID: String) -> DeviceSessionSlice? {
        merger.slices[deviceID]
    }
}

extension MergedSessionItem {
    /// Rebuilds a merged row from a restored dashboard row so the cache can
    /// seed its slice; the first live read replaces the slice or keeps it as
    /// stale (v3 `createSessionMergeState`).
    public init(meta: V2SessionMeta) {
        self.init(
            id: meta.id,
            title: meta.title ?? meta.id,
            agent: meta.runtime,
            deviceID: meta.connectorId,
            cwd: meta.cwd ?? "",
            state: Self.state(from: meta.status),
            unread: meta.unread,
            pinned: meta.pinned,
            archived: meta.archived,
            hidden: meta.hidden ?? false,
            sortKey: meta.sortKey,
            updatedAt: meta.lastActivityAt ?? meta.lastSyncedAt ?? ""
        )
    }

    private static func state(from status: V2RuntimeStatus) -> String {
        switch status {
        case .running, .stopping: return "running"
        case .waiting, .waitingApproval: return "waiting"
        case .error, .blocked: return "error"
        case .disconnected: return "disconnected"
        case .idle, .pending, .unknown: return "idle"
        }
    }
}
