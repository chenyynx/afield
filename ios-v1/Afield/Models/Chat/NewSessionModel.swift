import AfieldClientCore
import Foundation
import Observation

struct NewSessionPreference: Codable {
    var draftText: String? = nil
    var connectorID = ""
    var runtimeID = ""
    var workspaces: [String: String] = [:]
    var projectIDs: [String: String]? = nil
    var homePaths: [String: String]? = nil
    var selections: [String: [String: String]] = [:]
}

/// Account-scoped draft and target selection. A target is committed only after
/// both the device and its configured Agent instance have been chosen.
@MainActor @Observable
final class NewSessionModel {
    let draft = ComposerDraft()
    let settings = ConversationSettings()
    private(set) var connectors: [V2Connector] = []
    private(set) var projects: [V2Project] = []
    private(set) var projectID: String?
    private(set) var workspace = ""
    private(set) var homePaths: [String: String] = [:]
    private(set) var homeErrors: [String: String] = [:]
    private(set) var loadingHomes: Set<String> = []
    private(set) var hasLoadedProjects = false
    private(set) var inventories: [String: [V2DeviceRuntime]] = [:]
    private(set) var inventoryErrors: [String: String] = [:]
    private(set) var loadingDevices: Set<String> = []
    private(set) var connectorID: String
    private(set) var runtimeID: String
    private(set) var prepared: V2PreparedSession?
    private(set) var isPreparing = false
    private(set) var isCreating = false
    private(set) var isValid = true
    private(set) var creationUncertain = false
    private(set) var network = V2NetworkStatus()
    var error: String?
    @ObservationIgnored var onStaged: ((NewSessionSubmission) async -> Void)?
    @ObservationIgnored var onFailed: ((NewSessionSubmission) -> Void)?
    @ObservationIgnored var onBound: ((NewSessionSubmission, V2SessionCreateResponse) -> Void)?
    @ObservationIgnored var onProjectResolved: ((V2Project) -> Void)?
    @ObservationIgnored private let devices: V2DeviceManagementService
    @ObservationIgnored private let preparation: V2SessionPreparationService
    @ObservationIgnored private let creation: V2SessionCreationService
    @ObservationIgnored private let projectAPI: V2ProjectAPI
    @ObservationIgnored private let files: V2WorkspaceFilesService
    @ObservationIgnored private let projectV1: DashboardV1Service?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let preferenceKey: String
    /// The account-scoped attachment record for this draft (see
    /// `V2NewSessionDraftArchive`). Nil when persistence is not wired
    /// (previews, unit tests that do not exercise the store).
    @ObservationIgnored private let draftStore: V2LocalStore?
    /// The last explicit model+effort choice for this target, written by any
    /// session's options sheet as well as this page. See
    /// `RuntimeSelectionMemoryStore`.
    @ObservationIgnored private let selectionMemory: RuntimeSelectionMemoryStore
    @ObservationIgnored private var preference: NewSessionPreference
    @ObservationIgnored private var preparationVersion = 0
    @ObservationIgnored private var inventoryTasks: [String: Task<[V2DeviceRuntime], Error>] = [:]
    @ObservationIgnored private var homeTasks: [String: Task<String, Error>] = [:]
    @ObservationIgnored private var resolvedHomes: Set<String> = []

    init(scope: V2ClientScope, devices: V2DeviceManagementService,
         preparation: V2SessionPreparationService, creation: V2SessionCreationService, projectAPI: V2ProjectAPI,
         defaults: UserDefaults = .standard, draftStore: V2LocalStore? = nil,
         projectV1: DashboardV1Service? = nil, files: V2WorkspaceFilesService? = nil) {
        self.projectAPI = projectAPI
        self.projectV1 = projectV1
        self.files = files ?? V2WorkspaceFilesService(connectorAPI: devices.connectorAPI, serverURL: scope.serverURL)
        self.devices = devices; self.preparation = preparation; self.creation = creation; self.defaults = defaults
        self.draftStore = draftStore
        preferenceKey = "afield.native.new-session.v1." + Data((scope.serverURL.absoluteString + "\n" + scope.accountID).utf8).base64EncodedString()
        selectionMemory = RuntimeSelectionMemoryStore(scope: scope, defaults: defaults)
        preference = defaults.data(forKey: preferenceKey).flatMap { try? JSONDecoder().decode(NewSessionPreference.self, from: $0) } ?? .init()
        connectorID = preference.connectorID; runtimeID = preference.runtimeID
        projectID = preference.projectIDs?[preference.connectorID]
        workspace = preference.workspaces[preference.connectorID] ?? ""
        homePaths = preference.homePaths ?? [:]
        // A draft saved before the editor budget (or by a build that let a
        // huge paste through) must not be measured by TextKit on every launch;
        // 2026-11-22 b1485 was exactly that loop. Repair it at the boundary.
        let storedDraftText = preference.draftText ?? ""
        let restoredDraft = LongMessageAttachmentPolicy.sanitizeRestoredDraft(
            storedDraftText, existingAttachmentCount: 0)
        draft.text = restoredDraft.text
        if let attachment = restoredDraft.attachment { draft.attachments = [attachment] }
        // The attachment half is read from its own record (see
        // `V2NewSessionDraftArchive`). The read is async because the store is
        // an actor; until it lands, a save must not treat the composer's
        // attachment list as authoritative.
        restoredDraftText = restoredDraft.text
        restoredDraftAttachmentIDs = draft.attachments.map(\.id)
        draftAttachmentsRestored = draftStore == nil
        if let draftStore {
            draftRestoreTask = Task { [weak self] in await self?.loadPersistedDraftAttachments() }
        }
        if restoredDraft.didSanitize {
            preference.draftText = restoredDraft.text
            if let data = try? JSONEncoder().encode(preference) {
                defaults.set(data, forKey: preferenceKey)
            }
            ClientDiagnosticsLog.shared.record(kind: "composer.draft.restore", detail: [
                "characters": String(storedDraftText.count),
                "keptText": String(restoredDraft.text.count),
                "attachment": restoredDraft.attachment == nil ? "no" : "yes",
                "source": "new-session",
            ], dedupe: false)
        }
    }

    var connector: V2Connector? { connectors.first { $0.id == connectorID } }
    var runtime: V2DeviceRuntime? { inventories[connectorID]?.first { $0.id == runtimeID } }
    var project: V2Project? { projects.first { $0.id == projectID && $0.connectorId == connectorID } }
    var homePath: String? { homePaths[connectorID] }
    var isHome: Bool {
        guard let homePath else { return false }
        return ProjectWorkspacePath.key(workspace, deviceOS: connector?.deviceOs) == ProjectWorkspacePath.key(homePath, deviceOS: connector?.deviceOs)
    }
    var availableProjects: [V2Project] { projects.filter { $0.connectorId == connectorID }.sorted { $0.name < $1.name } }
    var refreshKey: NewSessionRefreshKey {
        .init(connectorID: connectorID, isOnline: connector?.status == .online, network: network)
    }

    /// Restore the display target with the dashboard cache, before the page is
    /// mounted. Remote inventory and catalog validation happen independently.
    func updateConnectors(_ values: [V2Connector]) {
        guard isValid else { return }
        if connectors != values { connectors = values }
        if !values.isEmpty, !values.contains(where: { $0.id == connectorID }) {
            connectorID = values.first { $0.id == preference.connectorID }?.id
                ?? values.first { $0.status == .online }?.id ?? values.first?.id ?? ""
            runtimeID = ""
            restoreProjectForDevice()
        }
    }

    func updateProjects(_ values: [V2Project]) {
        guard isValid else { return }
        if projects != values { projects = values }
        if !hasLoadedProjects { hasLoadedProjects = true }
        // The path is the draft's identity. Late lists, renames and display-mode
        // changes may discover a project without changing the chosen directory.
        if workspace.isEmpty, let saved = project { workspace = saved.workspacePath }
        identifyProject()
    }

    @discardableResult func selectProject(_ id: String) -> Bool {
        guard !isCreating, isValid, let value = projects.first(where: { $0.id == id }) else { return false }
        if connectorID != value.connectorId { focusDevice(value.connectorId, workspace: nil) }
        workspace = value.workspacePath
        identifyProject()
        return true
    }

    private func restoreProjectForDevice() {
        workspace = preference.workspaces[connectorID] ?? ""
        projectID = preference.projectIDs?[connectorID]
        if workspace.isEmpty { workspace = project?.workspacePath ?? homePaths[connectorID] ?? "" }
        identifyProject()
    }

    @discardableResult func selectWorkspace(_ path: String) -> Bool {
        guard isValid, !isCreating, !connectorID.isEmpty,
              ProjectWorkspacePath.key(path, deviceOS: connector?.deviceOs) != nil else { return false }
        workspace = path.trimmingCharacters(in: .whitespacesAndNewlines)
        identifyProject()
        return true
    }

    private func identifyProject() {
        let resolved = ProjectWorkspacePath.project(in: projects, connectorID: connectorID, path: workspace, deviceOS: connector?.deviceOs)?.id
        if projectID != resolved { projectID = resolved }
        guard !connectorID.isEmpty else { return }
        // Dashboard ticks call this for every push; only write defaults when the target changed.
        var next = preference
        next.connectorID = connectorID
        next.workspaces[connectorID] = workspace
        var saved = next.projectIDs ?? [:]; saved[connectorID] = projectID; next.projectIDs = saved
        guard next.connectorID != preference.connectorID || next.workspaces != preference.workspaces
            || next.projectIDs != preference.projectIDs else { return }
        preference = next
        persist()
    }

    /// The connector expands '~'. URL/FileManager on the phone must never
    /// participate in resolving a remote home or comparing remote paths.
    func resolveHome() async {
        let device = connectorID
        guard isValid, connector?.status == .online, network.availability != .offline,
              !resolvedHomes.contains(device) else { return }
        let task: Task<String, Error>
        let ownsTask = homeTasks[device] == nil
        if let existing = homeTasks[device] { task = existing }
        else {
            let os = connector?.deviceOs
            task = Task {
                let directory = try await files.directory(connectorId: device, root: "~", path: ".")
                guard directory.targetType == nil || directory.targetType == "directory",
                      ProjectWorkspacePath.key(directory.path, deviceOS: os) != nil else { throw HTTPError.invalidResponse }
                return directory.path
            }
            homeTasks[device] = task; loadingHomes.insert(device); homeErrors[device] = nil
        }
        defer { if ownsTask { homeTasks[device] = nil; loadingHomes.remove(device) } }
        do {
            let path = try await task.value
            guard isValid, !Task.isCancelled else { return }
            homePaths[device] = path
            resolvedHomes.insert(device)
            preference.homePaths = homePaths; persist()
            if connectorID == device, ProjectWorkspacePath.key(workspace, deviceOS: connector?.deviceOs) == nil {
                workspace = path; identifyProject()
            }
        } catch { if isValid, !Task.isCancelled { homeErrors[device] = error.localizedDescription } }
    }
    var canAttach: Bool { prepared?.capabilities.allows("runtime.attachment") == true }
    /// See `V2SessionRuntimeModel.attachmentDelivery`. While the page is still
    /// preparing, delivery is unknown rather than unavailable: a long paste
    /// becomes a local file card and the send gate speaks once facts arrive.
    var attachmentDelivery: AttachmentDelivery {
        guard let prepared else { return .unknown }
        guard let capability = prepared.capabilities.capability(id: "runtime.attachment") else {
            return .unavailable
        }
        return capability.supported && capability.allowed ? .deliverable : .unavailable
    }

    /// A long paste made while the page was still preparing becomes a local
    /// card (`.unknown` delivery). If the prepared runtime then reports that it
    /// cannot carry files, fold a sole policy card back into text while it
    /// still fits the editor budget: the user keeps the text they could send
    /// before the card existed, instead of a draft that can never be created.
    private func foldOptimisticLongMessageIfNeeded() {
        guard attachmentDelivery == .unavailable,
              draft.text.isEmpty,
              draft.attachments.count == 1,
              let attachment = draft.attachments.first,
              let text = LongMessageAttachmentPolicy.textFromLongMessageAttachment(attachment)
        else { return }
        draft.attachments.removeAll()
        draft.text = text
        saveDraft()
        ClientDiagnosticsLog.shared.record(kind: "composer.paste.fold", detail: [
            "characters": String(text.count),
            "source": "new-session",
        ], dedupe: false)
    }
    var canCreate: Bool {
        isValid && !isCreating && !isPreparing && !creationUncertain && network.availability != .offline
            && connector?.capabilities.createsSessions == true
            && ProjectWorkspacePath.key(workspace, deviceOS: connector?.deviceOs) != nil
            && connector?.status == .online && runtime?.isReadyForSession == true && prepared != nil
            && settings.hasValidSelections && draft.canAttemptSend && (draft.attachments.isEmpty || canAttach)
    }

    func updateNetwork(_ status: V2NetworkStatus) {
        network = status
        if status.availability == .offline { prepared = nil; preparationVersion += 1; isPreparing = false }
    }

    func focusDevice(_ id: String, workspace: String?) {
        guard !isCreating else { return }
        saveSelections()
        connectorID = id
        runtimeID = preference.connectorID == id ? preference.runtimeID : ""
        prepared = nil; preparationVersion += 1
        restoreProjectForDevice()
        if let workspace { _ = selectWorkspace(workspace) }
    }

    func refresh(connectors: [V2Connector]) async {
        guard isValid, !Task.isCancelled else { return }
        updateConnectors(connectors)
        guard connector?.status == .online, network.availability != .offline else {
            prepared = nil; preparationVersion += 1; isPreparing = false; return
        }
        let device = connectorID
        async let home: Void = resolveHome()
        await loadInventory(device)
        guard isValid, !Task.isCancelled, connectorID == device else { return }
        let available = inventories[device] ?? []
        if !available.contains(where: { $0.id == runtimeID }) {
            let saved = preference.connectorID == device ? preference.runtimeID : ""
            runtimeID = available.first { $0.id == saved && $0.isReadyForSession }?.id
                ?? available.first { $0.isReadyForSession }?.id ?? ""
        }
        await prepareTarget()
        await home
    }

    func loadInventory(_ deviceID: String) async {
        guard isValid, network.availability != .offline,
              let deviceConnector = connectors.first(where: { $0.id == deviceID && $0.status == .online }),
              deviceConnector.capabilities.managesAgentRuntimes else { return }
        if let existing = inventoryTasks[deviceID] {
            if let result = try? await existing.value, isValid { setInventory(result, for: deviceID) }
            return
        }
        loadingDevices.insert(deviceID); inventoryErrors[deviceID] = nil
        let task = Task { try await devices.runtimes(connectorId: deviceID) }
        inventoryTasks[deviceID] = task
        defer { loadingDevices.remove(deviceID); inventoryTasks[deviceID] = nil }
        do {
            let runtimes = try await task.value
            guard isValid else { return }
            setInventory(runtimes, for: deviceID)
        } catch { if isValid { inventoryErrors[deviceID] = error.localizedDescription } }
    }

    private func setInventory(_ runtimes: [V2DeviceRuntime], for deviceID: String) {
        let configured = runtimes.filter(\.configured)
        inventories[deviceID] = configured
        ProjectSidebarPreferences.recordConfiguredRuntimeTypes(configured.map(\.runtimeType),
                                                               device: deviceID, defaults: defaults)
    }

    @discardableResult func selectTarget(connectorID: String, runtimeID: String) async -> Bool {
        guard !isCreating, isValid, network.availability != .offline,
              connectors.contains(where: { $0.id == connectorID && $0.status == .online }),
              inventories[connectorID]?.contains(where: { $0.id == runtimeID && $0.isReadyForSession }) == true else { return false }
        saveSelections()
        let changedDevice = self.connectorID != connectorID
        self.connectorID = connectorID; self.runtimeID = runtimeID
        if changedDevice { restoreProjectForDevice() }
        preference.connectorID = connectorID; preference.runtimeID = runtimeID
        persist()
        async let home: Void = resolveHome()
        await prepareTarget()
        await home
        return true
    }

    func prepareTarget() async {
        preparationVersion += 1
        let version = preparationVersion
        prepared = nil
        if !creationUncertain { error = nil }
        guard isValid, connector?.status == .online, connector?.capabilities.createsSessions == true,
              runtime?.isReadyForSession == true,
              network.availability != .offline else { isPreparing = false; return }
        isPreparing = true
        defer { if version == preparationVersion { isPreparing = false } }
        do {
            let value = try await preparation.prepare(connectorId: connectorID, runtimeId: runtimeID)
            guard isValid, version == preparationVersion, !Task.isCancelled else { return }
            guard value.runtime.isReadyForSession else {
                error = value.runtime.sessionUnavailableReason ?? String(localized: "Agent 尚未就绪")
                return
            }
            prepared = value
            foldOptimisticLongMessageIfNeeded()
            settings.replace(ChatSettingsCatalog(value.catalogs), selections: savedSelections)
            // The last explicit choice from any session outranks this page's
            // older sheet preference — that is what makes "I changed the
            // model in a session" the default for the next one. A model the
            // catalog no longer offers leaves the sheet/default choice in
            // place instead of clearing the selection.
            if let remembered = selectionMemory.load(connectorID: connectorID, runtimeID: runtimeID) {
                _ = settings.selectModel(remembered.modelID, preferredEffort: remembered.effortID)
            }
        } catch { if isValid, version == preparationVersion { self.error = error.localizedDescription } }
    }

    func saveSelections() {
        guard prepared != nil, !connectorID.isEmpty, !runtimeID.isEmpty else { return }
        preference.selections[targetKey] = Dictionary(uniqueKeysWithValues: settings.selections.map { ($0.key.rawValue, $0.value) })
        persist()
        // Keep the cross-session memory in the same place the session sheet
        // writes, so both entry points agree on the next session's default.
        selectionMemory.save(.init(modelID: settings.modelID, effortID: settings.rememberedReasoningID),
                             connectorID: connectorID, runtimeID: runtimeID)
    }

    func create(text: String) async -> V2SessionMeta? {
        guard canCreate, let runtime else { return nil }
        draft.text = text
        guard draft.canAttemptSend else { return nil }
        let files = draft.attachments
        isCreating = true; error = nil
        saveSelections()
        defer { isCreating = false; saveDraft() }
        let selectedDevice = connectorID, selectedPath = workspace
        let project: V2Project
        do {
            project = try await V2WorkspaceProjectResolver(api: projectAPI, v1: projectV1).resolve(
                projects: projects, connectorID: selectedDevice, path: selectedPath, deviceOS: connector?.deviceOs,
                validate: { [self] in
                    guard isValid, !Task.isCancelled else { throw CancellationError() }
                    guard connectorID == selectedDevice, workspace == selectedPath,
                          network.availability != .offline, connector?.status == .online else { throw URLError(.notConnectedToInternet) }
                })
            guard isValid, !Task.isCancelled else { return nil }
            let os = connector?.deviceOs
            let exactMatch = ProjectWorkspacePath.key(project.workspacePath, deviceOS: os)
                == ProjectWorkspacePath.key(selectedPath, deviceOS: os)
            let canonicalMatch = ProjectWorkspacePath.key(SidebarTree.projectCwdOf(project.workspacePath), deviceOS: os)
                == ProjectWorkspacePath.key(SidebarTree.projectCwdOf(selectedPath), deviceOS: os)
            guard project.connectorId == selectedDevice, exactMatch || canonicalMatch else {
                throw HTTPError.invalidResponse
            }
            projects.removeAll { $0.id == project.id }; projects.append(project)
            workspace = project.workspacePath; identifyProject()
            onProjectResolved?(project)
        } catch {
            if isValid { self.error = error.localizedDescription }
            return nil
        }
        let submission = NewSessionSubmission(project: project, runtime: runtime, text: text, attachments: files)
        draft.clear(); saveDraft()
        var completed = false
        defer {
            if !completed, isValid {
                let failure = V2ClientFailure(kind: .unavailable, message: error ?? String(localized: "未能完成创建，请检查设备连接和运行选项。"))
                submission.pending.update(creationUncertain ? .uncertain(failure) : .rejected(failure))
                onFailed?(submission)
                if draft.text.isEmpty, draft.attachments.isEmpty { draft.text = text; draft.attachments = files }
            }
        }
        await onStaged?(submission)
        guard isValid, !Task.isCancelled else { return nil }
        let target = (project.connectorId, runtime.id, project.id)
        let chosenSelections = settings.selections
        await prepareTarget()
        guard isValid, !Task.isCancelled, prepared != nil, connectorID == target.0, runtimeID == target.1,
              connector?.status == .online, network.availability != .offline else { return nil }
        guard settings.hasValidSelections, chosenSelections == settings.selections else {
            error = String(localized: "可用选项已变化，请检查模型和权限后再次发送。")
            return nil
        }
        var didSubmit = false
        do {
            guard isValid, !Task.isCancelled, projectID == target.2,
                  let current = self.project, current.connectorId == target.0,
                  current.workspacePath == project.workspacePath,
                  network.availability != .offline, connector?.status == .online else {
                error = String(localized: "项目或设备状态已变化，请检查运行目标后再次发送。草稿已保留。")
                return nil
            }
            didSubmit = true
            let response = try await creation.createAndStart(connectorId: connectorID, projectId: project.id, runtime: runtime.runtimeType,
                runtimeId: runtime.id, title: nil, cwd: project.workspacePath,
                content: text, selections: settings.selections, attachments: files.map(\.local),
                clientMessageId: submission.pending.id)
            guard isValid else { return nil }
            completed = true
            onBound?(submission, response)
            return response.session
        } catch {
            guard isValid else { return nil }
            creationUncertain = didSubmit && !V2ClientFailure.isDefiniteWriteRejection(error)
            self.error = creationUncertain
                ? String(localized: "创建结果尚未确认。请先检查会话列表，避免重复创建。草稿已保留。\n\(error.localizedDescription)")
                : error.localizedDescription
            return nil
        }
    }

    /// Returns whether the pending message's payload was actually restored.
    /// The caller retires the old local creation only on success: a refusal
    /// (page gone, creation in flight, another draft in the way) leaves the
    /// row where the user can still discard it.
    @discardableResult
    func restoreCreationDraft(meta: V2SessionMeta, pending: V2PendingMessage) -> Bool {
        guard isValid, !isCreating else { return false }
        if (!draft.text.isEmpty || !draft.attachments.isEmpty),
           draft.text != pending.content || draft.attachments.map(\.id) != pending.attachments.map(\.id) {
            error = String(localized: "新会话中已有其他草稿，已为你保留。请先处理该草稿，再返回这条发送记录。")
            return false
        }
        focusDevice(meta.connectorId, workspace: meta.cwd)
        if let project = meta.projectId { _ = selectProject(project) }
        runtimeID = meta.effectiveRuntimeId
        draft.text = pending.content; draft.attachments = pending.attachments
        if case .uncertain = pending.delivery { creationUncertain = true }
        error = creationUncertain ? String(localized: "请先检查会话列表，确认上次创建结果后再发送。") : nil
        saveDraft()
        return true
    }

    /// Explicitly reviewed by the user. Network recovery alone never retries creation.
    func acknowledgeUncertainCreation() { creationUncertain = false; error = nil }

    func invalidate() {
        isValid = false; preparationVersion += 1; prepared = nil
        draftSaveTask?.cancel(); draftSaveTask = nil
        draftRestoreTask?.cancel(); draftRestoreTask = nil
        scheduleDraftRemoval()
        inventoryTasks.values.forEach { $0.cancel() }; inventoryTasks = [:]
        homeTasks.values.forEach { $0.cancel() }; homeTasks = [:]
        draft.invalidate(); inventories = [:]; settings.replace(.init()); error = nil
    }

    /// Account boundary: the draft copy must not outlive this scope. Sign-out
    /// also deletes the whole store directory; this covers a model invalidated
    /// while the store stays open, ordered after any pending attachment write
    /// so a late save cannot resurrect the file.
    private func scheduleDraftRemoval() {
        guard let draftStore else { return }
        let previous = draftPersistTask
        draftPersistTask = Task {
            await previous?.value
            await draftStore.removeNewSessionDraft()
        }
    }

    private var targetKey: String { connectorID + "\u{1f}" + runtimeID }
    private var savedSelections: [V2RuntimeSelectionScope: V2SelectionID] {
        Dictionary(uniqueKeysWithValues: (preference.selections[targetKey] ?? [:]).map { (V2RuntimeSelectionScope(rawValue: $0.key), $0.value) })
    }
    func saveDraft() {
        draftSaveTask?.cancel(); draftSaveTask = nil
        // Never write a draft the editor budget would refuse to read back.
        if LongMessageAttachmentPolicy.exceedsEditorLimit(draft.text) {
            let oversizedCount = draft.text.count
            let repaired = LongMessageAttachmentPolicy.sanitizeRestoredDraft(
                draft.text, existingAttachmentCount: draft.attachments.count)
            draft.text = repaired.text
            if let attachment = repaired.attachment { draft.attachments.append(attachment) }
            ClientDiagnosticsLog.shared.record(kind: "composer.draft.repair", detail: [
                "characters": String(oversizedCount),
                "keptText": String(repaired.text.count),
                "attachment": repaired.attachment == nil ? "no" : "yes",
            ], dedupe: false)
        }
        if preference.draftText != draft.text { preference.draftText = draft.text; persist() }
        // The draft has two halves. Comparing only the text meant a draft
        // whose attachment list changed (added, removed, pasted into a card)
        // never reached the store at all, and a pure-attachment draft saved
        // nothing (SEND-4).
        guard draftAttachmentsRestored else {
            // A save raced the restore read. Re-run once it lands so a clear
            // or send that happened in that window is not left on disk.
            scheduleDraftSaveAfterRestore()
            return
        }
        let signature = attachmentSignature(draft.attachments)
        guard signature != savedAttachmentSignature else { return }
        savedAttachmentSignature = signature
        persistDraftAttachments()
    }

    /// Persist now and wait for the attachment record to land. The 1 s text
    /// debounce cannot cover the binary half: `flushCache` calls this before
    /// the app leaves the foreground.
    func flushDraft() async {
        draftSaveTask?.cancel(); draftSaveTask = nil
        // The restore decides what "unchanged" means; let it land first so a
        // background flush cannot overwrite the stored list with an empty one.
        await draftRestoreTask?.value
        saveDraft()
        await draftPersistTask?.value
    }

    private func scheduleDraftSaveAfterRestore() {
        pendingDraftSaveAfterRestore = true
        guard let restore = draftRestoreTask else { return }
        Task { [weak self] in
            await restore.value
            guard let self, self.isValid, self.pendingDraftSaveAfterRestore else { return }
            self.pendingDraftSaveAfterRestore = false
            self.saveDraft()
        }
    }

    /// The attachment half of the restored draft. The text half is already in
    /// the composer from the synchronous defaults read; this merges the
    /// attachment record once its read lands. Anything the user typed or
    /// attached while the read ran wins — the stored list only applies over
    /// the untouched restored draft.
    func loadPersistedDraftAttachments() async {
        guard !draftAttachmentsRestored, let draftStore else { return }
        draftAttachmentsRestored = true
        let archive = await draftStore.newSessionDraft()
        guard isValid, draft.text == restoredDraftText,
              draft.attachments.map(\.id) == restoredDraftAttachmentIDs else { return }
        var needsWrite = false
        if let archive, !archive.attachments.isEmpty {
            // Keep the editor-budget card the text restore may have produced
            // (an oversized legacy draft), and never fill more slots than the
            // composer allows.
            let slots = max(0, LongMessageAttachmentPolicy.maximumAttachments - draft.attachments.count)
            let merged = Array(archive.attachments.prefix(slots)) + draft.attachments
            draft.attachments = merged
            // A card from the text restore is not in the record yet, and a
            // truncation is not either: write the merged list so the next
            // launch finds the same draft instead of the card-less copy.
            needsWrite = merged.map(\.id) != archive.attachments.map(\.id)
        } else {
            // A folded oversized draft has no other copy: its text is now an
            // attachment and the preference holds an empty string, so unless
            // it is written now the next launch loses it.
            needsWrite = !draft.attachments.isEmpty
        }
        savedAttachmentSignature = attachmentSignature(draft.attachments)
        if needsWrite { persistDraftAttachments() }
    }

    private func persistDraftAttachments() {
        guard let draftStore else { return }
        let attachments = draft.attachments
        let signature = attachmentSignature(attachments)
        let previous = draftPersistTask
        // Serialize the writes: a burst of edits must land in order, and a
        // late save must never overwrite a newer list (or resurrect a file the
        // user just cleared).
        draftPersistTask = Task { [weak self] in
            await previous?.value
            guard let self, self.isValid else { return }
            if attachments.isEmpty {
                await draftStore.removeNewSessionDraft()
            } else {
                let outcome = await draftStore.saveNewSessionDraft(
                    V2NewSessionDraftArchive(attachments: attachments))
                switch outcome {
                case .saved:
                    break
                case .tooLarge:
                    // Retrying the same oversized payload can never succeed;
                    // say so instead of silently losing it at the next launch.
                    // A changed attachment list has a new signature and tries
                    // again, so removing a photo clears the message's cause.
                    self.error = String(localized: "草稿附件过大，无法保存；重启 App 后这些附件会丢失。请先发送或移除部分附件。")
                    ClientDiagnosticsLog.shared.record(kind: "composer.draft.persist", detail: [
                        "result": "too_large",
                        "attachments": String(attachments.count),
                    ], dedupe: false)
                case .failed:
                    // The store refuses the write on a full/unavailable disk.
                    // Keep the list dirty so the next flush retries instead of
                    // silently dropping the attachments at the next relaunch.
                    if self.savedAttachmentSignature == signature { self.savedAttachmentSignature = [] }
                    ClientDiagnosticsLog.shared.record(kind: "composer.draft.persist", detail: [
                        "result": "failed",
                        "attachments": String(attachments.count),
                    ], dedupe: false)
                }
            }
        }
    }

    /// Cheap identity for "the attachment list changed". Ids are stable per
    /// picked file; byte count and upload state catch the rest without
    /// comparing megabytes of image data on every keystroke.
    private struct AttachmentSignature: Equatable {
        let id: String
        let bytes: Int
        let uploadedFileID: String?
    }

    private func attachmentSignature(_ attachments: [ChatAttachment]) -> [AttachmentSignature] {
        attachments.map { AttachmentSignature(id: $0.id, bytes: $0.data.count, uploadedFileID: $0.uploaded?.fileId) }
    }

    /// Keystrokes coalesce into one defaults write; flushCache still saves immediately.
    func scheduleDraftSave() {
        guard isValid, draftSaveTask == nil else { return }
        draftSaveTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            draftSaveTask = nil
            saveDraft()
        }
    }
    @ObservationIgnored private var draftSaveTask: Task<Void, Never>?
    /// The one-shot read of `V2NewSessionDraftArchive` started at init.
    @ObservationIgnored private var draftRestoreTask: Task<Void, Never>?
    /// The serialized attachment write/remove chain (see
    /// `persistDraftAttachments`).
    @ObservationIgnored private var draftPersistTask: Task<Void, Never>?
    /// The attachment list last read from or written to the store, so a
    /// text-only save never rewrites the binary record.
    @ObservationIgnored private var savedAttachmentSignature: [AttachmentSignature] = []
    /// False until the persisted attachment read has landed; a save before
    /// then must not treat the composer's empty list as authoritative.
    @ObservationIgnored private var draftAttachmentsRestored = true
    /// Set when a save raced the restore read; the restore's waiter re-runs
    /// it so a clear/send in that window is not left on disk.
    @ObservationIgnored private var pendingDraftSaveAfterRestore = false
    /// What the synchronous text restore produced, used to tell "the user
    /// edited the draft" from "this is still the restored draft".
    @ObservationIgnored private var restoredDraftText = ""
    @ObservationIgnored private var restoredDraftAttachmentIDs: [String] = []

    private func persist() {
        if let data = try? JSONEncoder().encode(preference) { defaults.set(data, forKey: preferenceKey) }
    }
}

/// Session activity, device names and last-seen timestamps do not invalidate
/// the target catalogs on every dashboard update.
struct NewSessionRefreshKey: Equatable {
    let connectorID: String
    let isOnline: Bool
    let network: V2NetworkStatus
}

extension V2DeviceRuntime {
    var isReadyForSession: Bool { configured && active && available && status == .running }
    var sessionUnavailableReason: String? {
        if !configured { return String(localized: "尚未配置") }
        if !active { return String(localized: "未启用，请在设备管理中启动") }
        if let reason, !reason.isEmpty { return reason }
        if status != .running { return String(localized: "尚未就绪 · \(status.displayName)") }
        return available ? nil : String(localized: "当前不可用")
    }
    var sessionDisplayName: String { name.isEmpty ? displayName : name }
}
