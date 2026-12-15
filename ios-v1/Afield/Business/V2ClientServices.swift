import AfieldClientCore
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
    let devicePairing: V2DevicePairingService
    let agentSetup: AgentSetupCoordinator
    /// Direct read of the server's notification records (background poll).
    var notificationAPI: V2NotificationAPI { V2NotificationAPI(transport: api.transport) }
    private var agentModels: [String: DeviceAgentModel] = [:]
    let deviceManagement: V2DeviceManagementService
    let workspaceFiles: V2WorkspaceFilesService
    /// The same socket stack the chat uses; Wiki opens its own vault-scoped
    /// connection through it.
    let wikiRealtime: V2RealtimeAPI
    let newSession: NewSessionModel
    let phoneBridge: PhoneBridgeClient

    init(api: V2APIClient, accountID: String, runtime: V1SessionRuntime) {
        self.api = api
        let clientScope = V2ClientScope(serverURL: api.serverURL, accountID: accountID)
        scope = clientScope
        deviceDirectory = ControlDeviceDirectory(
            source: ControlPlaneDeviceSource(client: runtime.control)
        )
        phoneBridge = PhoneBridgeClient(
            realtime: api.realtime,
            storageScope: V2RestorationStore.scopeKey(clientScope)
        )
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
        sessionPreparation = V2SessionPreparationService(connectorAPI: api.connectors)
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
        let aapSessionService = AapSessionService(runtime: runtime) { [dashboardRepo] sessionID in
            dashboardRepo.aapMappingContext(sessionID: sessionID)
        }
        aapSession = aapSessionService
        var dashboardService = baseDashboard
        dashboardService.aap = aapSessionService
        dashboardService.v1 = dashboardV1
        dashboardService.sessionLookup = { [dashboardRepo] id in dashboardRepo.sessionMeta(id: id) }
        dashboard = dashboardService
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
        sessionDetail = V2SessionDetailService(
            sessionAPI: api.sessions,
            runtimeAPI: api.runtime,
            realtimeAPI: api.realtime,
            aap: aapSessionService
        )
        sessionCreation = V2SessionCreationService(sessionAPI: api.sessions, aap: aapSessionService)
        attachments = V2AttachmentService(
            attachmentAPI: api.attachments,
            transport: api.transport,
            aap: aapSessionService
        )
        attachmentImageLoader = AttachmentImageLoader(cache: attachmentImageCache, service: attachments)
        interactions = V2RuntimeInteractionService(runtimeAPI: api.runtime, aap: aapSessionService)
        sessionRepository = V2SessionRepository(scope: scope, detail: sessionDetail, interactions: interactions, policy: policy, localStore: localStore)
        localCache = LocalCacheService(store: localStore, images: attachmentImageCache,
                                       sessions: sessionRepository)
        devicePairing = V2DevicePairingService(connectorAPI: api.connectors)
        agentSetup = AgentSetupCoordinator(service: devicePairing)
        var deviceManagementService = V2DeviceManagementService(
            connectorAPI: api.connectors,
            devices: V1DeviceController(runtime: runtime, accountID: accountID)
        )
        deviceManagementService.dashboard = dashboardRepo
        deviceManagement = deviceManagementService
        workspaceFiles = V2WorkspaceFilesService(
            connectorAPI: api.connectors,
            serverURL: api.serverURL
        )
        wikiRealtime = api.realtime
        newSession = NewSessionModel(scope: scope, devices: deviceManagement,
            preparation: sessionPreparation, creation: sessionCreation, projectAPI: api.projects,
            draftStore: localStore)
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
            self?.agentSetup.updateNetwork(status)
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
        if dashboardRepository.isFresh { agentSetup.updateConnectors(dashboardRepository.connectors) }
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
        let protected = Self.protectedSessions(selection)
        Task { [sessionRepository] in
            await sessionRepository.enforceCacheLimit(protecting: protected)
        }
    }

    /// Entering the background: every dirty session is written, then the
    /// cache limit is enforced (the selection and every open, running or
    /// dirty session are kept).
    func backgroundCacheMaintenance(selection: ChatShellSelection) async {
        await flushCache()
        await sessionRepository.enforceCacheLimit(protecting: Self.protectedSessions(selection))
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
    }

    func shutdown(removingCache: Bool = false) {
        let directory = deviceDirectory
        Task { await directory.stop() }
        let aapService = aapSession
        Task { await aapService.reset() }
        let v1Dashboard = dashboardV1
        Task { await v1Dashboard.stop() }
        onSelectPage = nil; onCreationBound = nil
        newSession.onStaged = nil; newSession.onBound = nil; newSession.onFailed = nil; newSession.onProjectResolved = nil
        // Both teardown paths are account boundaries — sign-out
        // (`removingCache: true`) and an account/scope switch (`false`) — so
        // the member's cached image originals never survive them. The online
        // cache is re-derivable; correctness (no cross-account imagery) wins.
        attachmentImageCache.clear()
        Task { await localStore.close(removing: removingCache) }
        agentSetup.invalidate()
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
