import Foundation
import MeshCall
import Testing
@testable import AfieldClientCore

private actor FakePushRegistrar: PushTokenRegistrar {
    var configResult: Result<PushConfigResponse, Error>
    var uploadedTokens: [(clientID: String, token: String, label: String?)] = []
    var deletedClientIDs: [String] = []

    init(config: Result<PushConfigResponse, Error>) {
        self.configResult = config
    }

    func setConfig(_ result: Result<PushConfigResponse, Error>) {
        self.configResult = result
    }

    func fetchPushConfig() async throws -> PushConfigResponse {
        try configResult.get()
    }

    func putPushToken(clientID: String, token: String, label: String?) async throws {
        uploadedTokens.append((clientID, token, label))
    }

    func deletePushToken(clientID: String) async throws {
        deletedClientIDs.append(clientID)
    }
}

@Test func pushCoordinatorRoutesBetweenAPNsAndJPushDynamically() async {
    let registrar = FakePushRegistrar(config: .success(PushConfigResponse(iosRoute: .apns)))
    let coordinator = PushCoordinator(registrar: registrar, fallbackRoute: .apns, deviceLabel: "iPhone 18")

    await coordinator.setAPNsDeviceToken(Data([0xDE, 0xAD, 0xBE, 0xEF]))
    await coordinator.setJPushRegistrationID("jpush_reg_ios_999")

    // Server chooses APNs -> uploads hex APNs token and enables Live Activity push.
    let state1 = await coordinator.syncRegistration(clientID: "cli_ios_1")
    #expect(state1.activeRoute == .apns)
    #expect(state1.liveActivityPushEnabled == true)
    #expect(state1.registeredToken == "deadbeef")
    #expect(await registrar.uploadedTokens.count == 1)

    // Duplicate sync with same token is a no-op.
    _ = await coordinator.syncRegistration(clientID: "cli_ios_1")
    #expect(await registrar.uploadedTokens.count == 1)

    // Server switches to JPush without APNs -> uploads JPush registration_id and reports Live Activity push unavailable.
    await registrar.setConfig(.success(PushConfigResponse(iosRoute: .jpush, apnsLiveActivityEnabled: false)))
    let state2 = await coordinator.syncRegistration(clientID: "cli_ios_1")
    #expect(state2.activeRoute == .jpush)
    #expect(state2.liveActivityPushEnabled == false)
    #expect(state2.registeredToken == "jpush_reg_ios_999")
    #expect(await registrar.uploadedTokens.count == 2)

    // Server with push disabled -> clears registered token (deleting the stale JPush token)
    // and marks both push and Live Activity push disabled.
    await registrar.setConfig(.success(PushConfigResponse(iosRoute: .disabled, apnsLiveActivityEnabled: false)))
    let stateDisabled = await coordinator.syncRegistration(clientID: "cli_ios_1")
    #expect(stateDisabled.activeRoute == .disabled)
    #expect(stateDisabled.liveActivityPushEnabled == false)
    #expect(stateDisabled.registeredToken == nil)
    #expect(await registrar.deletedClientIDs == ["cli_ios_1"])

    // Older server returning 404 falls back to injected fallbackRoute (.apns here).
    await registrar.setConfig(.failure(ControlHTTPError.notFound("")))
    let state3 = await coordinator.syncRegistration(clientID: "cli_ios_1")
    #expect(state3.activeRoute == .apns)
    #expect(state3.liveActivityPushEnabled == true)
    #expect(state3.registeredToken == "deadbeef")
    #expect(await registrar.uploadedTokens.count == 3)

    // Disabling push deletes token on server.
    let state4 = await coordinator.syncRegistration(clientID: "cli_ios_1", enabledByUser: false)
    #expect(state4.registeredToken == nil)
    #expect(await registrar.deletedClientIDs == ["cli_ios_1", "cli_ios_1"])
}

@Test func pushCoordinatorDeletesStaleTokenWhenRouteLeavesAPNs() async {
    let registrar = FakePushRegistrar(config: .success(PushConfigResponse(iosRoute: .apns)))
    let coordinator = PushCoordinator(registrar: registrar, fallbackRoute: .apns, deviceLabel: "iOS")
    await coordinator.setAPNsDeviceToken(Data([0xDE, 0xAD, 0xBE, 0xEF]))
    let registered = await coordinator.syncRegistration(clientID: "cli_switch")
    #expect(registered.registeredToken == "deadbeef")
    #expect(await registrar.deletedClientIDs.isEmpty)

    // APNs -> JPush unsupported deletes the previously uploaded APNs token.
    await registrar.setConfig(.success(PushConfigResponse(iosRoute: .jpush)))
    let unsupported = await coordinator.syncRegistration(clientID: "cli_switch")
    #expect(unsupported.activeRoute == .jpush)
    #expect(unsupported.routeUnsupported == true)
    #expect(unsupported.registeredToken == nil)
    #expect(await registrar.deletedClientIDs == ["cli_switch"])

    // Re-register APNs, then APNs -> disabled deletes the token too.
    await registrar.setConfig(.success(PushConfigResponse(iosRoute: .apns)))
    let reRegistered = await coordinator.syncRegistration(clientID: "cli_switch")
    #expect(reRegistered.registeredToken == "deadbeef")
    await registrar.setConfig(.success(PushConfigResponse(iosRoute: .disabled)))
    let disabled = await coordinator.syncRegistration(clientID: "cli_switch")
    #expect(disabled.activeRoute == .disabled)
    #expect(disabled.registeredToken == nil)
    #expect(await registrar.deletedClientIDs == ["cli_switch", "cli_switch"])
}

@Test func pushCoordinatorReportsUnsupportedJPushRouteWithoutFakingToken() async {
    let registrar = FakePushRegistrar(config: .success(PushConfigResponse(iosRoute: .jpush)))
    let coordinator = PushCoordinator(registrar: registrar, fallbackRoute: .apns, deviceLabel: "iOS")
    await coordinator.setAPNsDeviceToken(Data([0xDE, 0xAD, 0xBE, 0xEF]))

    let state = await coordinator.syncRegistration(clientID: "cli_ios_jpush")
    #expect(state.activeRoute == .jpush)
    #expect(state.routeUnsupported == true)
    #expect(state.registeredToken == nil)
    #expect(state.lastError == nil)
    #expect(await registrar.uploadedTokens.isEmpty)

    // Switching back to APNs clears the unsupported flag and uploads the APNs token.
    await registrar.setConfig(.success(PushConfigResponse(iosRoute: .apns)))
    let apnsState = await coordinator.syncRegistration(clientID: "cli_ios_jpush")
    #expect(apnsState.activeRoute == .apns)
    #expect(apnsState.routeUnsupported == false)
    #expect(apnsState.registeredToken == "deadbeef")
    #expect(await registrar.uploadedTokens.count == 1)
}

@Test func pushCoordinatorWaitsForJPushRegistrationWhenAdapterAvailable() async {
    let registrar = FakePushRegistrar(config: .success(PushConfigResponse(iosRoute: .jpush)))
    let coordinator = PushCoordinator(registrar: registrar, fallbackRoute: .apns, deviceLabel: "iOS")
    await coordinator.setJPushAdapterAvailable(true)

    // Adapter available but no registration id yet: wait, do not report the
    // route unsupported and do not upload a placeholder.
    let waiting = await coordinator.syncRegistration(clientID: "cli_jpush_wait")
    #expect(waiting.activeRoute == .jpush)
    #expect(waiting.routeUnsupported == false)
    #expect(waiting.registeredToken == nil)
    #expect(waiting.lastError == nil)
    #expect(await registrar.uploadedTokens.isEmpty)
    #expect(await registrar.deletedClientIDs.isEmpty)

    // Registration id arrives -> uploaded as the JPush token.
    await coordinator.setJPushRegistrationID("jpush_reg_ios_123")
    let uploaded = await coordinator.syncRegistration(clientID: "cli_jpush_wait")
    #expect(uploaded.activeRoute == .jpush)
    #expect(uploaded.routeUnsupported == false)
    #expect(uploaded.registeredToken == "jpush_reg_ios_123")
    #expect(await registrar.uploadedTokens.count == 1)
    let uploadedToken = await registrar.uploadedTokens.first?.token
    #expect(uploadedToken == "jpush_reg_ios_123")

    // resetSyncState forgets the upload decision but keeps the device's
    // JPush registration id so the next account re-uploads it.
    await coordinator.resetSyncState()
    let reUploaded = await coordinator.syncRegistration(clientID: "cli_jpush_wait")
    #expect(reUploaded.registeredToken == "jpush_reg_ios_123")
    #expect(await registrar.uploadedTokens.count == 2)
}

@Test func pushCoordinatorDeletesStaleAPNsTokenWhenSwitchingToPendingJPush() async {
    let registrar = FakePushRegistrar(config: .success(PushConfigResponse(iosRoute: .apns)))
    let coordinator = PushCoordinator(registrar: registrar, fallbackRoute: .apns, deviceLabel: "iOS")
    await coordinator.setAPNsDeviceToken(Data([0xDE, 0xAD, 0xBE, 0xEF]))
    let registered = await coordinator.syncRegistration(clientID: "cli_switch_jpush")
    #expect(registered.registeredToken == "deadbeef")

    // Route switches to JPush while the SDK has not produced an id yet: the
    // APNs hex token is deleted so the JPush sender never treats it as a
    // registration id.
    await coordinator.setJPushAdapterAvailable(true)
    await registrar.setConfig(.success(PushConfigResponse(iosRoute: .jpush)))
    let waiting = await coordinator.syncRegistration(clientID: "cli_switch_jpush")
    #expect(waiting.activeRoute == .jpush)
    #expect(waiting.routeUnsupported == false)
    #expect(waiting.registeredToken == nil)
    #expect(waiting.lastError == nil)
    #expect(await registrar.deletedClientIDs == ["cli_switch_jpush"])

    await coordinator.setJPushRegistrationID("jpush_reg_switch")
    let uploaded = await coordinator.syncRegistration(clientID: "cli_switch_jpush")
    #expect(uploaded.registeredToken == "jpush_reg_switch")
    let tokens = await registrar.uploadedTokens
    let tokenValues = tokens.map { $0.token }
    #expect(tokenValues == ["deadbeef", "jpush_reg_switch"])
}

@Test func pushNotificationDestinationStripsSessionOnEncryptedDevice() {
    let normal = PushNotificationDestination.parse(userInfo: [
        "device_id": "dev-1",
        "session_id": "claude:s1",
        "event_type": "approval",
        "encrypted_device": false,
    ])
    #expect(normal?.deviceID == "dev-1")
    #expect(normal?.sessionID == "claude:s1")
    #expect(normal?.encryptedDevice == false)
    #expect(normal?.route == .session(deviceID: "dev-1", sessionID: "claude:s1"))

    let deviceOnly = PushNotificationDestination.parse(userInfo: [
        "device_id": "dev-2",
        "event_type": "activity",
        "encrypted_device": false,
    ])
    #expect(deviceOnly?.route == .device(deviceID: "dev-2"))

    let encrypted = PushNotificationDestination.parse(userInfo: [
        "afield": [
            "device_id": "dev-enc",
            "session_id": "should-never-leak",
            "event_type": "approval",
            "encrypted_device": true,
        ]
    ])
    #expect(encrypted?.deviceID == "dev-enc")
    #expect(encrypted?.sessionID == nil)
    #expect(encrypted?.encryptedDevice == true)
    #expect(encrypted?.route == .device(deviceID: "dev-enc"))

    // The initializer also enforces the encrypted redline even on direct construction.
    let constructed = PushNotificationDestination(
        deviceID: "dev-enc",
        sessionID: "secret",
        eventType: "approval",
        encryptedDevice: true,
        agentID: "secret-agent"
    )
    #expect(constructed.sessionID == nil)
    #expect(constructed.agentID == nil)
    #expect(constructed.route == .device(deviceID: "dev-enc"))
}

@Test func pushNotificationsResponseDecodesSnakeCaseAndStripsEncryptedSession() throws {
    let json = Data("""
    {
      "notifications": [
        {
          "id": "push:activity:1",
          "type": "activity",
          "device_id": "dev-1",
          "encrypted": false,
          "session_id": "codex:s1",
          "agent_id": "codex",
          "title": "会话更新",
          "preview": "Codex · Mac",
          "summary": "回复已完成",
          "deep_link": "/sessions/dev-1/codex%3As1",
          "created_at": "2026-12-15T00:00:00Z"
        },
        {
          "id": "push:approval:2",
          "type": "approval",
          "device_id": "dev-enc",
          "encrypted": true,
          "session_id": "must-not-leak",
          "agent_id": "must-not-leak",
          "title": "Afield",
          "preview": "加密设备有新动态，请打开客户端查看。",
          "created_at": "2026-12-15T00:00:01Z"
        }
      ],
      "server_time": "2026-12-15T00:00:02Z"
    }
    """.utf8)
    let response = try JSONDecoder().decode(PushNotificationsResponse.self, from: json)
    #expect(response.serverTime == "2026-12-15T00:00:02Z")
    #expect(response.notifications.count == 2)
    #expect(response.notifications[0].deviceID == "dev-1")
    #expect(response.notifications[0].sessionID == "codex:s1")
    #expect(response.notifications[0].agentID == "codex")
    #expect(response.notifications[0].deepLink == "/sessions/dev-1/codex%3As1")
    #expect(response.notifications[0].createdAt == "2026-12-15T00:00:00Z")
    #expect(response.notifications[1].encrypted == true)
    #expect(response.notifications[1].sessionID == nil)
    #expect(response.notifications[1].agentID == nil)
}

@Test func nativeWebBridgeQueuesUntilReadyAndBatchesWithNativeOverlays() throws {
    let queue = BridgeOutboundQueue()
    queue.enqueue(.chromeTheme(BridgeTheme(scheme: "dark", insets: BridgeInsets(top: 98, bottom: 84))))
    queue.enqueue(.chromeLocale("zh-CN"))

    // Held until web sends `ready`.
    #expect(queue.flushIfReady() == nil)

    let readyPayload = queue.markReady()
    #expect(readyPayload?["type"]?.stringValue == "batch")
    #expect(readyPayload?["messages"]?.arrayValue?.count == 2)

    // Single message after ready sends unwrapped.
    queue.enqueue(.chromeActionTrigger(actionID: "upload"))
    let single = queue.flushIfReady()
    #expect(single?["type"]?.stringValue == "chrome.action_trigger")
    let js = try BridgeOutboundQueue.javaScriptDispatchCall(for: single!)
    #expect(js.contains("window.afield && window.afield.receive("))

    // Inbound parsing for declarative top-bar actions and native confirmation overlay.
    let actionsMsg = WebToNativeMessage.parse(.object([
        "v": .int(3),
        "type": .string("chrome.actions"),
        "title": .string("云盘"),
        "actions": .array([
            .object(["id": .string("upload"), "label": .string("上传"), "symbol": .string("arrow.up.doc")]),
        ]),
    ]))
    if case .chromeActions(let title, _, let actions) = actionsMsg {
        #expect(title == "云盘")
        #expect(actions.count == 1)
        #expect(actions[0].id == "upload")
    } else {
        Issue.record("Failed to parse chrome.actions")
    }

    let confirmMsg = WebToNativeMessage.parse(.object([
        "v": .int(3),
        "type": .string("ui.confirm"),
        "req_id": .string("req_1"),
        "title": .string("删除设备"),
        "confirm_label": .string("删除"),
        "destructive": .bool(true),
    ]))
    if case .uiConfirm(let reqID, let title, _, let confirmLabel, _, let destructive, _) = confirmMsg {
        #expect(reqID == "req_1")
        #expect(title == "删除设备")
        #expect(confirmLabel == "删除")
        #expect(destructive == true)
    } else {
        Issue.record("Failed to parse ui.confirm")
    }
}

@Test func aapRawWatchEnvelopeExtractsMetadataAndCachesRoundTrip() async throws {
    let rawEvent: JSONValue = .object([
        "type": .string("snapshot"),
        "snapshot": .object([
            "session": .object([
                "id": .string("claude:s1"),
                "agent": .object(["id": .string("claude"), "title": .string("Claude Code")]),
                "title": .string("重构 iOS 架构"),
                "cwd": .string("/work/afield"),
                "status": .string("waiting_interaction"),
                "created_at": .string("2026-12-10T10:00:00Z"),
                "updated_at": .string("2026-12-10T10:05:00Z"),
                "capabilities": .object(["send": .object(["supported": .bool(true), "available": .bool(true)])]),
                "selections": .array([]),
                "commands": .array([]),
                "actions": .array([]),
                "ext": .object(["afield/pinned": .bool(true), "afield/unread": .bool(true)]),
            ]),
            "load": .object(["state": .string("ready")]),
            "epoch": .string("ep_1"),
            "turns": .array([]),
            "has_more": .bool(false),
            "queued": .array([]),
            "interactions": .array([
                .object([
                    "id": .string("int_1"),
                    "role": .string("permission"),
                    "blocking": .bool(true),
                    "title": .string("允许运行 swift test？"),
                    "actions": .array([
                        .object(["id": .string("allow"), "kind": .string("button"), "label": .string("允许")]),
                    ]),
                    "created_at": .string("2026-12-10T10:05:00Z"),
                ]),
            ]),
            "slots": .array([]),
        ]),
    ])

    let envelope = AAPRawWatchEnvelope(raw: rawEvent)
    #expect(envelope.type == "snapshot")
    #expect(envelope.session?.id == "claude:s1")
    #expect(envelope.session?.isPinned == true)
    #expect(envelope.session?.isUnread == true)
    #expect(envelope.interactions?.count == 1)
    #expect(envelope.interactions?.first?.title == "允许运行 swift test？")
    #expect(envelope.load?.state == "ready")

    // LocalCache round-trip
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("afield-cache-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let cache = LocalCache(directory: tmpDir)
    let cached = CachedAAPSnapshot(deviceID: "dev-1", sessionID: "claude:s1", snapshot: rawEvent["snapshot"]!)
    await cache.saveConversationSnapshot(cached)
    let loaded = await cache.conversationSnapshot(deviceID: "dev-1", sessionID: "claude:s1")
    #expect(loaded?.metadata?.session.title == "重构 iOS 架构")
}

@Test func bridgeErrorMapperPreservesExactWireErrorCodes() {
    let notPaired = BridgeErrorMapper.wireError(for: PairingError(.e2eNotPaired, "unpaired"))
    #expect(notPaired.code == "e2e_not_paired")

    let mismatch = BridgeErrorMapper.wireError(for: PairingError(.devicePubMismatch, "mismatch"))
    #expect(mismatch.code == "device_pub_mismatch")

    let denied = BridgeErrorMapper.wireError(for: MeshCallError(.permissionDenied, "denied"))
    #expect(denied.code == "permission_denied")

    let exhausted = BridgeErrorMapper.wireError(for: MeshCallError(.resourceExhausted, "behind"))
    #expect(exhausted.code == "resource_exhausted")

    let unauth = BridgeErrorMapper.wireError(for: ControlHTTPError.unauthorized("expired"))
    #expect(unauth.code == "unauthenticated")

    let badPath = BridgeErrorMapper.wireError(for: ControlHTTPError.invalidRelativePath("//evil"))
    #expect(badPath.code == "invalid_argument")

    let cancelled = BridgeErrorMapper.wireError(for: CancellationError())
    #expect(cancelled.code == "cancelled")
}

@Test func nativeWebBridgeParsesDeviceAndSessionNavigationMessages() {
    let openSession = WebToNativeMessage.parse(.object([
        "v": .int(3),
        "type": .string("nav.open_session"),
        "device_id": .string("dev_1"),
        "session_id": .string("claude:s1"),
    ]))
    #expect(openSession == .navOpenSession(deviceID: "dev_1", sessionID: "claude:s1"))

    let openNew = WebToNativeMessage.parse(.object([
        "v": .int(3),
        "type": .string("nav.open_new_session"),
        "device_id": .string("dev_1"),
        "cwd": .string("/work/repo"),
    ]))
    #expect(openNew == .navOpenNewSession(deviceID: "dev_1", agentID: nil, cwd: "/work/repo"))

    let openDevSettings = WebToNativeMessage.parse(.object([
        "v": .int(3),
        "type": .string("nav.open_device_settings"),
        "device_id": .string("dev_1"),
        "section": .string("encryption"),
    ]))
    #expect(openDevSettings == .navOpenDeviceSettings(deviceID: "dev_1", section: "encryption"))

    let pairDev = WebToNativeMessage.parse(.object([
        "v": .int(3),
        "type": .string("nav.pair_device"),
        "device_id": .string("dev_enc"),
    ]))
    #expect(pairDev == .navPairDevice(deviceID: "dev_enc"))

    let route = NativeToWebMessage.chromeRoute(BridgeRoute(
        kind: "device",
        deviceID: "dev_enc",
        encrypted: true,
        paired: false
    )).toJSONValue()
    #expect(route["paired"]?.boolValue == false)

    let providersRoute = NativeToWebMessage.chromeRoute(BridgeRoute(
        kind: "providers",
        userID: "usr_123"
    )).toJSONValue()
    #expect(providersRoute["kind"]?.stringValue == "providers")
    #expect(providersRoute["user_id"]?.stringValue == "usr_123")

    let prefsMsg = NativeToWebMessage.chromePrefs([
        "detail": .string("verbose"),
        "send_while_running": .string("steer"),
    ]).toJSONValue()
    #expect(prefsMsg["type"]?.stringValue == "chrome.prefs")
    #expect(prefsMsg["detail"]?.stringValue == "verbose")
    #expect(prefsMsg["send_while_running"]?.stringValue == "steer")
}

@Test("MobileLoginPayload, OIDC AuthConfigResponse, and UserView decode v3 contracts")
func mobileLoginAndAuthContractDecoding() throws {
    let v3QR = Data("""
    {
      "type": "afield.mobile-login",
      "version": 3,
      "serverUrl": "https://afield.pipicore.cn/api/control",
      "userId": "usr_42",
      "userLabel": "Alice · alice@example.com",
      "loginToken": "aaml_0123456789abcdef0123456789abcdef",
      "expiresAt": "2026-12-11T04:00:00Z"
    }
    """.utf8)
    let decodedV3 = try JSONDecoder().decode(MobileLoginPayload.self, from: v3QR)
    #expect(decodedV3.isSupportedMobileLoginCode)
    #expect(decodedV3.serverURL == "https://afield.pipicore.cn/api/control")
    #expect(decodedV3.userID == "usr_42")
    #expect(decodedV3.userLabel == "Alice · alice@example.com")

    let v1QR = Data("""
    {
      "type": "afield.mobile-login",
      "version": 1,
      "webUrl": "https://web.example.com",
      "userId": "usr_legacy",
      "loginToken": "aaml_legacy_0123456789abcdef"
    }
    """.utf8)
    let decodedV1 = try JSONDecoder().decode(MobileLoginPayload.self, from: v1QR)
    #expect(decodedV1.isSupportedMobileLoginCode)
    #expect(decodedV1.serverURL == "https://web.example.com")
    #expect(decodedV1.userLabel == "usr_legacy")

    let oidcConfig = Data("""
    {
      "auth_mode": "oidc",
      "needs_bootstrap": false,
      "registration_open": false,
      "oauth_enabled": true,
      "oauth_provider_label": "Afield Account",
      "oidc": {
        "issuer": "https://account.afield.pipicore.cn",
        "client_id": "afield-v1",
        "scopes": "openid profile email"
      },
      "server_time": "2026-12-11T03:00:00Z"
    }
    """.utf8)
    let cfg = try JSONDecoder().decode(AuthConfigResponse.self, from: oidcConfig)
    #expect(cfg.authMode == "oidc")
    #expect(cfg.oidc?.scopes == "openid profile email")

    let userJSON = Data("""
    {
      "id": "usr_admin",
      "email": null,
      "display_name": "Admin",
      "avatar": "https://example.com/a.png",
      "role": "admin",
      "created_at": "2026-12-11T00:00:00Z",
      "plan": "pro",
      "entitlements": { "afield.max_devices": 8 }
    }
    """.utf8)
    let user = try JSONDecoder().decode(UserView.self, from: userJSON)
    #expect(user.isAdmin == true)
    #expect(user.email == "")
    #expect(user.label == "Admin")
    #expect(user.plan == "pro")
    #expect(user.entitlements?["afield.max_devices"]?.intValue == 8)
}

@Test("BridgeOutboundQueue coalesces consecutive item_upsert bursts without reordering across control events")
func bridgeQueueCoalescesItemUpserts() {
    let queue = BridgeOutboundQueue()
    _ = queue.markReady()

    func makeUpsert(itemID: String, text: String) -> NativeToWebMessage {
        .aapEvent(
            deviceID: "dev1",
            sessionID: "ses1",
            event: .object([
                "type": .string("item_upsert"),
                "turn_id": .string("turn1"),
                "item": .object([
                    "id": .string(itemID),
                    "type": .string("message"),
                    "text": .string(text),
                ]),
            ])
        )
    }

    // Three bursts for item A + one for item B in the same frame coalesce to 2 events (latest A + B).
    queue.enqueue(makeUpsert(itemID: "itemA", text: "hel"))
    queue.enqueue(makeUpsert(itemID: "itemA", text: "hello "))
    queue.enqueue(makeUpsert(itemID: "itemB", text: "tool"))
    queue.enqueue(makeUpsert(itemID: "itemA", text: "hello world"))

    let batch = queue.flushIfReady()
    let msgs = batch?["messages"]?.arrayValue
    #expect(msgs?.count == 2)
    #expect(msgs?[0]["event"]?["item"]?["text"]?.stringValue == "hello world")
    #expect(msgs?[1]["event"]?["item"]?["text"]?.stringValue == "tool")

    // A non-item_upsert event (e.g. session_upsert) acts as an ordering barrier.
    queue.enqueue(makeUpsert(itemID: "itemA", text: "before"))
    queue.enqueue(.aapEvent(
        deviceID: "dev1",
        sessionID: "ses1",
        event: .object(["type": .string("session_upsert")])
    ))
    queue.enqueue(makeUpsert(itemID: "itemA", text: "after"))
    let barrierBatch = queue.flushIfReady()
    #expect(barrierBatch?["messages"]?.arrayValue?.count == 3)
}
