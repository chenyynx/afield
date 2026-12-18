import Foundation
import MeshCall
import Network
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// Transport seam for the Phone Bridge. The production implementation opens
/// the owner-tunnel `afield.v1.Device/phone_attach` duplex on a paired
/// computer; tests inject a scripted transport.
protocol PhoneBridgeTransport: Sendable {
    /// Online owner computers that can accept a phone attach, in list order.
    func onlineDeviceIDs() async -> [String]
    func attach(deviceID: String, port: UInt16) async throws -> any PhoneBridgeDuplex
}

/// One open `phone_attach` duplex call: ordered frame sends, the stream of
/// connector→phone frames, and cancellation.
protocol PhoneBridgeDuplex: Sendable {
    func send(_ frame: MeshCall.JSONValue) async throws
    func frames() -> AsyncThrowingStream<MeshCall.JSONValue, any Error>
    func cancel() async
}

/// App-side Phone Bridge: attaches to a paired computer over the owner tunnel
/// (`afield.v1.Device/phone_attach` duplex) and dials iCTRL on loopback for
/// every `open` frame. The computer relays the frames to its connector; the
/// server never sees iCTRL's plaintext.
@MainActor
@Observable
final class PhoneBridgeClient {
    enum Status: Equatable {
        case off
        case connecting
        case connected
        case error(String)
    }

    enum IctrlStatus: Equatable {
        case unknown
        case checking
        case available
        case unavailable
    }

    static let bridgeVersion = "1"

    private(set) var status: Status = .off
    private(set) var ictrlStatus: IctrlStatus = .unknown
    private(set) var currentComputerName: String?
    private(set) var lastError: String?
    private(set) var lastActivityAt: Date?
    private(set) var latencyMilliseconds: Int?
    private(set) var isEnabled: Bool
    private(set) var isFatalError = false

    @ObservationIgnored private let transport: any PhoneBridgeTransport
    @ObservationIgnored private let enabledKey: String
    @ObservationIgnored private let deviceIdKey: String
    @ObservationIgnored private let deviceId: String
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var probeTask: Task<Void, Never>?
    @ObservationIgnored private var link: (any PhoneBridgeDuplex)?
    @ObservationIgnored private var tunnels: [String: BridgeTunnel] = [:]
    @ObservationIgnored private var seqByBridge: [String: Int] = [:]
    @ObservationIgnored private var pingStartedAt: Date?
    @ObservationIgnored private var reconnectDelay: UInt64 = 1
    @ObservationIgnored private var sendQueue: [MeshCall.JSONValue] = []
    @ObservationIgnored private var sendTask: Task<Void, Never>?
    @ObservationIgnored private var sendGeneration = 0
    @ObservationIgnored private var runGeneration = 0

    init(transport: any PhoneBridgeTransport, storageScope: String) {
        self.transport = transport
        enabledKey = "phoneBridge.enabled.\(storageScope)"
        deviceIdKey = "phoneBridge.deviceId.\(storageScope)"
        isEnabled = UserDefaults.standard.bool(forKey: enabledKey)
        if let stored = UserDefaults.standard.string(forKey: deviceIdKey),
           !stored.isEmpty {
            deviceId = stored
        } else {
            let id = "iphone-\(UUID().uuidString.lowercased())"
            UserDefaults.standard.set(id, forKey: deviceIdKey)
            deviceId = id
        }
        probeIctrl()
        if isEnabled { start() }
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: enabledKey)
        if enabled {
            start()
        } else {
            stop()
        }
    }

    func start() {
        guard isEnabled, task == nil else { return }
        lastError = nil
        isFatalError = false
        pingStartedAt = nil
        setStatus(.connecting)
        runGeneration += 1
        let generation = runGeneration
        task = Task { [weak self] in
            await self?.run(generation: generation)
        }
    }

    func stop() {
        runGeneration += 1
        task?.cancel()
        task = nil
        probeTask?.cancel()
        probeTask = nil
        closeTunnels()
        let current = link
        link = nil
        if let current {
            Task { await current.cancel() }
        }
        resetSendQueue()
        isFatalError = false
        currentComputerName = nil
        pingStartedAt = nil
        latencyMilliseconds = nil
        setStatus(.off)
    }

    func probeIctrl() {
        probeTask?.cancel()
        ictrlStatus = .checking
        probeTask = Task { [weak self] in
            var request = URLRequest(
                url: URL(string: "http://127.0.0.1:8200/schema")!
            )
            request.timeoutInterval = 2
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard !Task.isCancelled else { return }
                if let http = response as? HTTPURLResponse,
                   http.statusCode == 200,
                   !data.isEmpty {
                    self?.ictrlStatus = .available
                } else {
                    self?.ictrlStatus = .unavailable
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.ictrlStatus = .unavailable
            }
        }
    }

    /// Sends one ping; the pong latency lands in `latencyMilliseconds`.
    func testConnection() {
        guard status == .connected, link != nil else { return }
        pingStartedAt = Date()
        latencyMilliseconds = nil
        send(.object(["type": .string("ping")]))
    }

    // MARK: - Attach loop

    private func run(generation: Int) async {
        guard generation == runGeneration else { return }
        var fatal = false
        reconnectDelay = 1
        while !Task.isCancelled && isEnabled && generation == runGeneration {
            resetSendQueue()
            do {
                let devices = await transport.onlineDeviceIDs()
                guard generation == runGeneration, !Task.isCancelled else { return }
                guard let deviceID = devices.first else {
                    setStatus(.connecting)
                    lastError = String(localized: "没有在线的电脑。")
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                let opened = try await transport.attach(deviceID: deviceID, port: 8200)
                guard generation == runGeneration, !Task.isCancelled else {
                    await opened.cancel()
                    return
                }
                link = opened
                lastActivityAt = Date()
                setStatus(.connecting)
                send(helloFrame())
                let heartbeat = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(15))
                        guard let self, !Task.isCancelled else { return }
                        if let last = self.lastActivityAt,
                           Date().timeIntervalSince(last) > 45 {
                            await self.cancelCurrentLink()
                            return
                        }
                        self.send(.object(["type": .string("ping")]))
                    }
                }
                defer { heartbeat.cancel() }
                for try await frame in opened.frames() {
                    if Task.isCancelled { break }
                    lastActivityAt = Date()
                    handle(frame)
                }
                if Task.isCancelled { break }
                throw URLError(.networkConnectionLost)
            } catch {
                if Task.isCancelled { break }
                if isPermanent(error) || isFatalError {
                    let message = isFatalError
                        ? (lastError ?? "phone bridge unavailable")
                        : describe(error)
                    lastError = message
                    isFatalError = true
                    setStatus(.error(message))
                    fatal = true
                    break
                }
                if generation != runGeneration { return }
                closeTunnels()
                await clearCurrentLink()
                resetSendQueue()
                pingStartedAt = nil
                currentComputerName = nil
                lastError = describe(error)
                setStatus(.error(lastError ?? "phone bridge unavailable"))
                try? await Task.sleep(for: .seconds(Int(reconnectDelay)))
                guard generation == runGeneration else { return }
                reconnectDelay = min(reconnectDelay * 2, 5)
                continue
            }
        }
        guard generation == runGeneration else { return }
        closeTunnels()
        await clearCurrentLink()
        currentComputerName = nil
        task = nil
        if !Task.isCancelled && !fatal {
            setStatus(.off)
        }
    }

    private func cancelCurrentLink() async {
        let current = link
        link = nil
        resetSendQueue()
        if let current { await current.cancel() }
    }

    private func clearCurrentLink() async {
        await cancelCurrentLink()
    }

    private func handle(_ frame: MeshCall.JSONValue) {
        guard let parsed = PhoneBridgeFrame.parse(frame) else { return }
        switch parsed {
        case .registered:
            lastError = nil
            isFatalError = false
            reconnectDelay = 1
            pingStartedAt = nil
            setStatus(.connected)
        case let .open(bridgeId, port, connectorName):
            openTunnel(bridgeId: bridgeId, port: port)
            if let connectorName, !connectorName.isEmpty {
                currentComputerName = connectorName
            }
        case let .data(bridgeId, payload):
            tunnels[bridgeId]?.send(payload)
        case let .close(bridgeId, _):
            closeTunnel(bridgeId)
        case .ping:
            send(.object(["type": .string("pong")]))
        case let .error(bridgeId, code, message):
            // A bridge-level error closes that tunnel only; a channel-level
            // error leaves the reconnect loop to decide (the connector also
            // ends the stream).
            lastError = message
            if let bridgeId {
                closeTunnel(bridgeId)
            } else if code == "phone_bridge_disabled" || code == "permission_denied" {
                isFatalError = true
                setStatus(.error(message))
            }
        case .pong:
            if let started = pingStartedAt {
                latencyMilliseconds = max(
                    0,
                    Int(Date().timeIntervalSince(started) * 1000)
                )
                pingStartedAt = nil
            }
        }
    }

    private var deviceName: String {
        #if canImport(UIKit)
        return UIDevice.current.name
        #else
        return ProcessInfo.processInfo.hostName
        #endif
    }

    private func helloFrame() -> MeshCall.JSONValue {
        let version = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "0"
        return .object([
            "type": .string("hello"),
            "deviceId": .string(deviceId),
            "name": .string(deviceName),
            "appVersion": .string(version),
            "bridgeVersion": .string(Self.bridgeVersion),
        ])
    }

    private func send(_ frame: MeshCall.JSONValue) {
        sendQueue.append(frame)
        guard sendTask == nil else { return }
        let generation = sendGeneration
        sendTask = Task { [weak self] in
            await self?.drainSendQueue(generation: generation)
        }
    }

    /// One writer task keeps frame order: a reordered `data` frame would
    /// corrupt the iCTRL HTTP stream on the computer's side.
    private func drainSendQueue(generation: Int) async {
        while generation == sendGeneration, !sendQueue.isEmpty {
            let frame = sendQueue.removeFirst()
            guard let link else { break }
            do {
                try await link.send(frame)
            } catch {
                break
            }
            guard generation == sendGeneration else { return }
        }
        if generation == sendGeneration {
            sendTask = nil
        }
    }

    private func resetSendQueue() {
        sendGeneration += 1
        sendTask?.cancel()
        sendTask = nil
        sendQueue.removeAll()
    }

    private func openTunnel(bridgeId: String, port: UInt16) {
        closeTunnel(bridgeId)
        // The connector allowlists 8200; the phone enforces the same boundary
        // so a compromised computer cannot turn the device into a generic
        // loopback port proxy.
        guard port == 8200 else {
            send(.object([
                "type": .string("error"),
                "bridgeId": .string(bridgeId),
                "code": .string("port_refused"),
                "message": .string("only 8200 is allowed"),
            ]))
            return
        }
        guard let tunnel = BridgeTunnel(bridgeId: bridgeId, port: port) else {
            send(.object([
                "type": .string("error"),
                "bridgeId": .string(bridgeId),
                "code": .string("port_refused"),
                "message": .string("invalid local port"),
            ]))
            return
        }
        seqByBridge[bridgeId] = 0
        tunnel.onReady = { [weak self] in
            self?.send(.object([
                "type": .string("ready"),
                "bridgeId": .string(bridgeId),
                "port": .int(8200),
            ]))
        }
        tunnel.onData = { [weak self] payload in
            self?.sendTunnelData(bridgeId: bridgeId, payload: payload)
        }
        tunnel.onClose = { [weak self] in
            guard let self else { return }
            self.send(.object([
                "type": .string("close"),
                "bridgeId": .string(bridgeId),
                "reason": .string("eof"),
            ]))
            self.finishTunnel(bridgeId)
        }
        tunnel.onFailure = { [weak self] code in
            guard let self else { return }
            let message = code == "port_refused"
                ? "could not reach iCTRL on 127.0.0.1:8200"
                : "the iCTRL connection failed"
            self.send(.object([
                "type": .string("error"),
                "bridgeId": .string(bridgeId),
                "code": .string(code),
                "message": .string(message),
            ]))
            self.finishTunnel(bridgeId)
        }
        tunnels[bridgeId] = tunnel
        tunnel.start()
    }

    private func sendTunnelData(bridgeId: String, payload: Data) {
        let next = (seqByBridge[bridgeId] ?? 0) + 1
        seqByBridge[bridgeId] = next
        send(.object([
            "type": .string("data"),
            "bridgeId": .string(bridgeId),
            "seq": .int(Int64(next)),
            "data": .string(payload.base64EncodedString()),
        ]))
    }

    private func finishTunnel(_ bridgeId: String) {
        tunnels.removeValue(forKey: bridgeId)
        seqByBridge.removeValue(forKey: bridgeId)
        if tunnels.isEmpty {
            currentComputerName = nil
        }
    }

    private func closeTunnel(_ bridgeId: String) {
        tunnels.removeValue(forKey: bridgeId)?.cancel()
        seqByBridge.removeValue(forKey: bridgeId)
        if tunnels.isEmpty {
            currentComputerName = nil
        }
    }

    private func closeTunnels() {
        for tunnel in tunnels.values {
            tunnel.cancel()
        }
        tunnels.removeAll()
        seqByBridge.removeAll()
    }

    private func isPermanent(_ error: Error) -> Bool {
        guard let mesh = error as? MeshCallError else { return false }
        switch mesh.code.rawValue {
        case "permission_denied", "unauthenticated", "not_found",
             "failed_precondition", "unsupported_capability":
            return true
        default:
            return false
        }
    }

    private func describe(_ error: Error) -> String {
        guard let mesh = error as? MeshCallError else {
            return error.localizedDescription
        }
        if mesh.reason == "phone_bridge_disabled" {
            return String(localized: "这台电脑未开启手机控制（Phone Bridge）。")
        }
        let trimmed = mesh.message.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? mesh.code.rawValue : trimmed
    }

    private func setStatus(_ next: Status) {
        guard next != status else { return }
        status = next
        switch next {
        case .connected:
            ClientDiagnosticsLog.shared.record(
                kind: "phone.bridge.connect",
                detail: ["device": deviceId],
                dedupe: false
            )
        case let .error(message):
            ClientDiagnosticsLog.shared.record(
                kind: "phone.bridge.error",
                detail: ["device": deviceId, "error": message],
                dedupe: true
            )
        case .off, .connecting:
            break
        }
    }
}

/// Decoded connector→phone frames. Pure so the package tests can pin the wire
/// contract without a socket or a Network.framework tunnel.
nonisolated enum PhoneBridgeFrame: Equatable {
    case registered
    case open(bridgeId: String, port: UInt16, connectorName: String?)
    case data(bridgeId: String, payload: Data)
    case close(bridgeId: String, reason: String?)
    case error(bridgeId: String?, code: String, message: String)
    case ping
    case pong

    static func parse(_ frame: MeshCall.JSONValue) -> PhoneBridgeFrame? {
        guard let object = frame.objectValue,
              let type = object["type"]?.stringValue
        else { return nil }
        switch type {
        case "registered":
            return .registered
        case "open":
            guard
                let bridgeId = object["bridgeId"]?.stringValue,
                let portValue = object["port"]?.intValue,
                let port = UInt16(exactly: portValue)
            else { return nil }
            return .open(
                bridgeId: bridgeId,
                port: port,
                connectorName: object["connectorName"]?.stringValue
            )
        case "data":
            guard
                let bridgeId = object["bridgeId"]?.stringValue,
                let encoded = object["data"]?.stringValue,
                let payload = Data(base64Encoded: encoded)
            else { return nil }
            return .data(bridgeId: bridgeId, payload: payload)
        case "close":
            guard let bridgeId = object["bridgeId"]?.stringValue else { return nil }
            return .close(bridgeId: bridgeId, reason: object["reason"]?.stringValue)
        case "error":
            return .error(
                bridgeId: object["bridgeId"]?.stringValue,
                code: object["code"]?.stringValue ?? "phone_error",
                message: object["message"]?.stringValue ?? "phone bridge error"
            )
        case "ping":
            return .ping
        case "pong":
            return .pong
        default:
            return nil
        }
    }
}

/// One loopback TCP connection to iCTRL. Each bridge is one TCP stream, so
/// every accepted local connection gets its own tunnel.
@MainActor
private final class BridgeTunnel {
    let bridgeId: String
    let port: UInt16
    var onReady: (() -> Void)?
    var onData: ((Data) -> Void)?
    var onClose: (() -> Void)?
    var onFailure: ((String) -> Void)?

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.afield.phonebridge.tunnel")
    private var closed = false
    private var ready = false

    init?(bridgeId: String, port: UInt16) {
        guard let endpoint = NWEndpoint.Port(rawValue: port) else { return nil }
        self.bridgeId = bridgeId
        self.port = port
        connection = NWConnection(
            host: NWEndpoint.Host("127.0.0.1"),
            port: endpoint,
            using: .tcp
        )
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                Task { @MainActor in
                    self.ready = true
                    self.onReady?()
                }
            case .failed:
                Task { @MainActor in
                    self.finish(failure: self.ready ? "connection_failed" : "port_refused")
                }
            case .cancelled:
                Task { @MainActor in self.finish() }
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive()
    }

    func send(_ payload: Data) {
        guard !closed else { return }
        connection.send(
            content: payload,
            completion: .contentProcessed { _ in }
        )
    }

    func cancel() {
        guard !closed else { return }
        closed = true
        connection.cancel()
    }

    private func receive() {
        connection.receive(
            minimumIncompleteLength: 1,
            maximumLength: 64 * 1024
        ) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                Task { @MainActor in self.onData?(data) }
            }
            if error != nil {
                Task { @MainActor in
                    self.finish(
                        failure: self.ready ? "connection_failed" : "port_refused"
                    )
                }
                return
            }
            if isComplete {
                Task { @MainActor in self.finish() }
                return
            }
            Task { @MainActor in self.receive() }
        }
    }

    private func finish(failure: String? = nil) {
        guard !closed else { return }
        closed = true
        connection.cancel()
        if let failure {
            onFailure?(failure)
        } else {
            onClose?()
        }
        onFailure = nil
        onClose = nil
        onData = nil
        onReady = nil
    }
}
