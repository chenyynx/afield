import AfieldClientCore
import AfieldData
import Foundation

@MainActor
final class V2ClientServices {
    private let api: V2APIClient
    let connectivity = V2ConnectivityMonitor()
    var onCreationBound: ((String, String) -> Void)?
    var onSelectPage: ((ChatShellSelection) -> Void)?
    var onConnectivityChange: ((V2NetworkStatus) -> Void)?
    let localStore: V2LocalStore
    let localCache: LocalCacheService
    let snapshotCache: AapOfflineSnapshotCache
    let snapshotProtection: AapSnapshotProtection
    let scope: V2ClientScope
    /// Shared v1 Control-plane device list (`list_devices` + `watch_devices`).
    let deviceDirectory: ControlDeviceDirectory
    let sessionRepository: V2SessionRepository
    let sessionPreparation: V2SessionPreparationService
    let account: V2AccountService
    let dashboard: V2DashboardService
    let dashboardRepository: V2DashboardRepository
    let dashboardV1: DashboardV1Service
    let aapSession: AapSessionService
    let sessionReads: V2SessionReadCoordinator
    let sessionDetail: V2SessionDetailService
    let sessionCreation: V2SessionCreationService
    let attachments: V2AttachmentService
    /// Disk cache for full-resolution attachment images. App-scoped like the
    /// services that own it, so every session view shares one cache (a re-open
    /// is served from disk); cleared on services teardown, since the only
    /// teardowns — sign-out and account/scope switches — are account
    /// boundaries a member's images must not outlive.
    let attachmentImageCache: AttachmentImageCache
    /// Shared loader for the instant image viewer: one disk cache and one
    /// in-flight table for the whole signed-in session.
    let attachmentImageLoader: AttachmentImageLoader
    let interactions: V2RuntimeInteractionService
    /// Direct read of the server's notification projection (background poll),
    /// backed by the v1 control plane's `GET /push/notifications`.
    let notificationAPI: V2NotificationAPI
    private var agentModels: [String: DeviceAgentModel] = [:]
    let deviceManagement: V2DeviceManagementService
    let workspaceFiles: V2WorkspaceFilesService
    /// Owner-tunnel `fs_watch` transport for the open Wiki vault.
    let wikiWatch: any WikiWatchTransport
    /// Control-plane `/wiki/vaults` sync so MCP clients can be granted vaults.
    let wikiVaultRegistry: any WikiVaultRegistrySync
    let newSession: NewSessionModel
    let phoneBridge: PhoneBridgeClient

    init(api: V2APIClient, accountID: String, runtime: V1SessionRuntime) {
        self.api = api
        notificationAPI = V2NotificationAPI(auth: runtime.auth)
        let clientScope = V2ClientScope(serverURL: api.serverURL, accountID: accountID)
        scope = clientScope
        // G1: the raw AAP snapshot cache is the single offline content owner.
        // Its budget follows the Settings limit (Automatic resolves against
        // free space) and is refreshed at launch, in the background and when
        // the user changes the limit.
        let snapshotRetention = LocalCachePolicy.snapshotRetention(
            freeBytes: LocalCachePolicy.deviceFreeBytes()
        )
        let snapshotCache = AapOfflineSnapshotCache(
            scope: LocalCacheScope(serverURL: clientScope.serverURL, accountID: accountID),
            retention: snapshotRetention
        )
        self.snapshotCache = snapshotCache
        let snapshotProtection = AapSnapshotProtection()
        self.snapshotProtection = snapshotProtection
        deviceDirectory = ControlDeviceDirectory(
            source: ControlPlaneDeviceSource(client: runtime.control)
        )
        phoneBridge = PhoneBridgeClient(
            transport: DevicePhoneBridgeTransport(runtime: runtime, directory: deviceDirectory),
            storageScope: V2RestorationStore.scopeKey(clientScope)
        )
        wikiWatch = DeviceWikiWatchTransport(runtime: runtime)
        wikiVaultRegistry = ControlWikiVaultRegistry(auth: runtime.auth)
        // One policy instance feeds both the in-memory LRU and the disk
        // archive, so the two windows cannot drift apart (D5).
        let policy = V2SessionCachePolicy()
        let cacheDirectory = URL.applicationSupportDirectory.appendingPathComponent("Afield/Offline/v1")
            .appendingPathComponent(V2RestorationStore.scopeKey(scope))
        // The row store is always on (the Beta opt-out is retired); a
        // device that had turned it off imports its JSON archives lazily on
        // each session's first open.
        LocalTimelineStore.retireOptOut()
        localStore = V2LocalStore(directory: cacheDirectory,
                                  maximumSessions: policy.maximumSessions,
                                  timelineDatabaseEnabled: true)
        // The image cache is its own fixed 512 MB LRU; the cache page shows
        // its usage beside the session cache and clears both.
        attachmentImageCache = AttachmentImageCache()
        let agentsV1 = AgentsV1Service(runtime: runtime, accountID: accountID)
        sessionPreparation = V2SessionPreparationService(connectorAPI: api.connectors, agents: agentsV1)
        account = V2AccountService(auth: runtime.auth)
        let baseDashboard = V2DashboardService(
            deviceDirectory: deviceDirectory,
            accountID: accountID,
            projectAPI: api.projects,
            sessionAPI: api.sessions,
            realtimeAPI: api.realtime
        )
        let dashboardRepo = V2DashboardRepository(service: baseDashboard, localStore: localStore, scope: scope)
        let dashboardV1 = DashboardV1Service(runtime: runtime, accountID: accountID)
        self.dashboardV1 = dashboardV1
        dashboardRepository = dashboardRepo
        snapshotProtection.dashboard = dashboardRepo
        let aapSessionService = AapSessionService(
            runtime: runtime,
            snapshots: snapshotCache,
            protection: snapshotProtection
        ) { [dashboardRepo] sessionID in
            dashboardRepo.aapMappingContext(sessionID: sessionID)
        }
        aapSession = aapSessionService
        // `baseDashboard` is the instance the repository already holds: wire it
        // in place so `V2DashboardRepository.refresh()` reaches the v1 store.
        baseDashboard.aap = aapSessionService
        baseDashboard.v1 = dashboardV1
        baseDashboard.sessionLookup = { [dashboardRepo] id in dashboardRepo.sessionMeta(id: id) }
        dashboard = baseDashboard
        sessionReads = V2SessionReadCoordinator { [dashboardRepo, dashboardV1] id in
            guard let meta = dashboardRepo.sessionMeta(id: id) else {
                throw V2ClientFailure(kind: .unavailable, message: String(localized: "无法确定会话所在设备。"))
            }
            _ = try await dashboardV1.markSessionRead(
                sessionID: id,
                connectorID: meta.connectorId,
                unread: false
            )
        }
        let changesV1 = ChangesV1Service(runtime: runtime)
        sessionDetail = V2SessionDetailService(
            sessionAPI: api.sessions,
            runtimeAPI: api.runtime,
            realtimeAPI: api.realtime,
            aap: aapSessionService,
            changesV1: changesV1
        )
        sessionCreation = V2SessionCreationService(sessionAPI: api.sessions, aap: aapSessionService)
        let deviceFiles = DeviceFilesV1Service(runtime: runtime)
        attachments = V2AttachmentService(
            attachmentAPI: api.attachments,
            transport: api.transport,
            aap: aapSessionService,
            deviceFiles: deviceFiles
        )
        attachmentImageLoader = AttachmentImageLoader(cache: attachmentImageCache, service: attachments)
        interactions = V2RuntimeInteractionService(runtimeAPI: api.runtime, aap: aapSessionService)
        sessionRepository = V2SessionRepository(scope: scope, detail: sessionDetail, interactions: interactions, policy: policy, localStore: localStore)
        snapshotProtection.sessions = sessionRepository
        localCache = LocalCacheService(store: localStore, images: attachmentImageCache,
                                       sessions: sessionRepository,
                                       snapshots: snapshotCache,
                                       protection: snapshotProtection,
                                       aapSession: aapSessionService)
        var deviceManagementService = V2DeviceManagementService(
            connectorAPI: api.connectors,
            devices: V1DeviceController(runtime: runtime, accountID: accountID)
        )
        deviceManagementService.dashboard = dashboardRepo
        deviceManagementService.agents = agentsV1
        deviceManagement = deviceManagementService
        let workspaceFilesService = V2WorkspaceFilesService(
            connectorAPI: api.connectors,
            serverURL: api.serverURL,
            deviceFiles: deviceFiles
        )
        workspaceFiles = workspaceFilesService
        newSession = NewSessionModel(scope: scope, devices: deviceManagement,
            preparation: sessionPreparation, creation: sessionCreation, projectAPI: api.projects,
            draftStore: localStore, projectV1: dashboardV1, files: workspaceFilesService)
        newSession.onProjectResolved = { [weak self] in self?.dashboardRepository.upsertProject($0) }
        newSession.onStaged = { [weak self] submission in
            guard let self else { return }
            sessionRepository.stageCreation(submission)
            dashboardRepository.upsert([submission.session])
            onSelectPage?(.session(submission.session.id))
            await flushCache()
        }
        newSession.onFailed = { [weak self] submission in
            var meta = submission.session; meta.status = .error
            self?.dashboardRepository.upsert([meta])
            self?.sessionRepository.localWorkDidChange(sessionID: meta.id)
        }
        newSession.onBound = { [weak self] submission, response in
            guard let self else { return }
            sessionRepository.bindCreation(submission, response: response)
            dashboardRepository.removeLocalSession(submission.session.id)
            dashboardRepository.upsert([response.session])
            onCreationBound?(submission.session.id, response.session.id)
        }
        sessionReads.updateConnectivity(.init(availability: .offline))
        connectivity.onChange = { [weak self] status in
            self?.sessionRepository.updateConnectivity(status)
            self?.newSession.updateNetwork(status)
            self?.dashboardRepository.updateNetwork(status)
            self?.updateAgentConnections()
            self?.sessionReads.updateConnectivity(self?.dashboardRepository.isFresh == true ? status : .init(availability: .offline))
            self?.onConnectivityChange?(status)
        }
        connectivity.start()
        // The cache limit is enforced after the launch restore
        // (`restoreCache`) and on entering the background, never on saves.
    }

    func agents(on connectorID: String) -> DeviceAgentModel {
        if let model = agentModels[connectorID] { return model }
        let model = DeviceAgentModel(connectorID: connectorID, service: deviceManagement)
        agentModels[connectorID] = model
        updateAgentConnections()
        return model
    }

    func updateAgentConnections() {
        let online = Set(dashboardRepository.connectors.filter {
            $0.status == .online && $0.capabilities.managesAgentRuntimes
        }.map(\.id))
        for (id, model) in agentModels { model.updateConnection(dashboardRepository.isFresh && online.contains(id) && connectivity.status.availability != .offline) }
    }

    func editCreation(_ session: V2SessionModel, pending: V2PendingMessage) {
        guard let meta = session.metadata else { return }
        // Refused (other draft in the way, page invalidated): keep the local
        // row so the user can still discard it explicitly.
        guard newSession.restoreCreationDraft(meta: meta, pending: pending) else { return }
        // A `.rejected` creation never reached the server, so once its payload
        // is back in the new-session draft the local session is a pure orphan.
        // `.uncertain` may have created a server session: keep every local
        // trace until the user resolves it from the session list.
        if case .rejected = pending.delivery, session.isLocalCreation {
            sessionRepository.remove(sessionIds: [session.id])
            dashboardRepository.removeLocalSession(session.id)
        }
        onSelectPage?(.newSession)
    }
    func discardCreation(_ id: String) {
        guard id.hasPrefix("local:") else { return }
        sessionRepository.remove(sessionIds: [id]); dashboardRepository.removeLocalSession(id)
        onSelectPage?(.newSession)
    }

    func restoreCache(selection: ChatShellSelection) async {
        await dashboardRepository.restoreCache()
        if case .session(let id) = selection { await sessionRepository.restoreCachedSession(id: id) }
        // Off the launch path: eviction can delete many rows, and the
        // restored selection must be on screen first.
        Task { [weak self] in
            await self?.enforceCacheLimits(selection: selection)
        }
    }

    /// Entering the background: every dirty session is written, then the
    /// cache limit is enforced (the selection and every open, running or
    /// dirty session are kept).
    func backgroundCacheMaintenance(selection: ChatShellSelection) async {
        await flushCache()
        await enforceCacheLimits(selection: selection)
    }

    /// Applies the user's cache limit to both cache owners: the raw AAP
    /// snapshot cache (conversation content) and the local state store
    /// (previews/SubAgent activity; drafts and queue are never evicted).
    private func enforceCacheLimits(selection: ChatShellSelection) async {
        let freeBytes = await Task.detached(priority: .utility) {
            LocalCachePolicy.deviceFreeBytes()
        }.value
        let limit = LocalCachePolicy.effectiveLimit(freeBytes: freeBytes)
        await snapshotCache.updateRetention(
            LocalCachePolicy.snapshotRetention(freeBytes: freeBytes)
        )
        await snapshotCache.prune(protecting: snapshotProtection.keys(pinnedOnly: false))
        let snapshotUsage = await snapshotCache.usage()
        let snapshotBytes = snapshotUsage.bytes
        let protected = Self.protectedSessions(selection)
        await sessionRepository.enforceCacheLimit(
            protecting: protected,
            limitBytes: max(0, limit - snapshotBytes)
        )
    }

    private static func protectedSessions(_ selection: ChatShellSelection) -> Set<V2SessionID> {
        if case .session(let id) = selection { return [id] }
        return []
    }

    func flushCache() async {
        // The New Session draft's attachment record is written off the main
        // actor; wait for it here so entering the background (or staging a
        // creation) cannot leave the binary half unwritten.
        await newSession.flushDraft()
        await dashboardRepository.flushCache()
        await sessionRepository.flushCache()
        await aapSession.flushPendingSnapshots()
    }

    func shutdown(removingCache: Bool = false) {
        let directory = deviceDirectory
        Task { await directory.stop() }
        let aapService = aapSession
        let v1Dashboard = dashboardV1
        Task { await v1Dashboard.stop() }
        let scope = scope
        let removing = removingCache
        let snapshots = snapshotCache
        Task {
            // Reset first so cancelled snapshot writes cannot recreate files
            // after the sign-out clear. Clearing through the snapshot cache
            // actor is ordered behind any in-flight save; the scope clear then
            // removes the remaining slices and snapshot directory.
            await aapService.reset()
            if removing {
                await snapshots.clear()
                await AfieldClientCore.LocalCache.forScope(
                    serverURL: scope.serverURL,
                    accountID: scope.accountID
                ).clear()
            }
        }
        onSelectPage = nil; onCreationBound = nil
        newSession.onStaged = nil; newSession.onBound = nil; newSession.onFailed = nil; newSession.onProjectResolved = nil
        // Both teardown paths are account boundaries — sign-out
        // (`removingCache: true`) and an account/scope switch (`false`) — so
        // the member's cached image originals never survive them. The online
        // cache is re-derivable; correctness (no cross-account imagery) wins.
        attachmentImageCache.clear()
        Task { await localStore.close(removing: removingCache) }
        agentModels.values.forEach { $0.invalidate() }; agentModels = [:]
        dashboardRepository.invalidate()
        sessionReads.invalidate()
        newSession.invalidate()
        connectivity.stop()
        onConnectivityChange = nil
        phoneBridge.stop()
        sessionRepository.reset()
        api.cancelOutstandingRequests()
    }
}
