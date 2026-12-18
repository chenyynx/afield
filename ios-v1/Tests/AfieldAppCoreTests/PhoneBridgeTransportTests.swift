import Foundation
import MeshCall
import Testing
@testable import AfieldAppCore

/// M2 #15 Phone Bridge P-3: the client now reaches the computer through the
/// owner-tunnel `phone_attach` duplex instead of the retired `/api/v2/phone/ws`
/// socket. These tests pin the frame parser and the client state machine over
/// a scripted transport (no tunnel, no Network.framework iCTRL socket).
private final class FakePhoneBridgeDuplex: PhoneBridgeDuplex, @unchecked Sendable {
    private let lock = NSLock()
    private var storedSent: [MeshCall.JSONValue] = []
    private var storedCancelled = false
    private let continuation: AsyncThrowingStream<MeshCall.JSONValue, any Error>.Continuation
    let stream: AsyncThrowingStream<MeshCall.JSONValue, any Error>

    init() {
        var captured: AsyncThrowingStream<MeshCall.JSONValue, any Error>.Continuation!
        stream = AsyncThrowingStream { continuation in
            captured = continuation
        }
        continuation = captured
    }

    var sent: [MeshCall.JSONValue] { lock.withLock { storedSent } }
    var cancelled: Bool { lock.withLock { storedCancelled } }

    func send(_ frame: MeshCall.JSONValue) async throws {
        lock.withLock { storedSent.append(frame) }
    }

    func frames() -> AsyncThrowingStream<MeshCall.JSONValue, any Error> {
        stream
    }

    func cancel() async {
        lock.withLock { storedCancelled = true }
        continuation.finish()
    }

    func push(_ frame: MeshCall.JSONValue) {
        continuation.yield(frame)
    }

    func finish(throwing error: (any Error)? = nil) {
        continuation.finish(throwing: error)
    }
}

private final class FakePhoneBridgeTransport: PhoneBridgeTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var storedDevices: [String]
    private var storedCreated: [FakePhoneBridgeDuplex] = []
    private var storedAttachError: Error?

    init(devices: [String]) {
        storedDevices = devices
    }

    var devices: [String] {
        get { lock.withLock { storedDevices } }
        set { lock.withLock { storedDevices = newValue } }
    }

    var created: [FakePhoneBridgeDuplex] { lock.withLock { storedCreated } }
    var latest: FakePhoneBridgeDuplex? { created.last }
    var attachError: Error? {
        get { lock.withLock { storedAttachError } }
        set { lock.withLock { storedAttachError = newValue } }
    }

    func onlineDeviceIDs() async -> [String] {
        devices
    }

    func attach(deviceID: String, port: UInt16) async throws -> any PhoneBridgeDuplex {
        if let error = attachError { throw error }
        let duplex = FakePhoneBridgeDuplex()
        lock.withLock { storedCreated.append(duplex) }
        return duplex
    }
}

private func objectFrame(_ fields: [String: MeshCall.JSONValue]) -> MeshCall.JSONValue {
    .object(fields)
}

@MainActor
private func waitUntil(
    _ label: String,
    timeout: TimeInterval = 3,
    _ condition: @MainActor () -> Bool
) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() >= deadline {
            Issue.record("Timed out waiting for \(label)")
            return
        }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

@Suite struct PhoneBridgeTransportTests {
    @Test func phoneBridgeFrameParsesContractFrames() {
        #expect(PhoneBridgeFrame.parse(objectFrame(["type": .string("registered")])) == .registered)
        #expect(
            PhoneBridgeFrame.parse(objectFrame([
                "type": .string("open"),
                "bridgeId": .string("pb_abc12345"),
                "port": .int(8200),
                "connectorName": .string("MacBook"),
            ])) == .open(bridgeId: "pb_abc12345", port: 8200, connectorName: "MacBook")
        )
        #expect(
            PhoneBridgeFrame.parse(objectFrame([
                "type": .string("data"),
                "bridgeId": .string("pb_abc12345"),
                "seq": .int(1),
                "data": .string(Data("hi".utf8).base64EncodedString()),
            ])) == .data(bridgeId: "pb_abc12345", payload: Data("hi".utf8))
        )
        #expect(
            PhoneBridgeFrame.parse(objectFrame([
                "type": .string("close"),
                "bridgeId": .string("pb_abc12345"),
                "reason": .string("eof"),
            ])) == .close(bridgeId: "pb_abc12345", reason: "eof")
        )
        #expect(
            PhoneBridgeFrame.parse(objectFrame([
                "type": .string("error"),
                "bridgeId": .string("pb_abc12345"),
                "code": .string("bad_frame"),
                "message": .string("bad"),
            ])) == .error(bridgeId: "pb_abc12345", code: "bad_frame", message: "bad")
        )
        #expect(
            PhoneBridgeFrame.parse(objectFrame([
                "type": .string("error"),
                "code": .string("liveness_timeout"),
                "message": .string("gone"),
            ])) == .error(bridgeId: nil, code: "liveness_timeout", message: "gone")
        )
        #expect(PhoneBridgeFrame.parse(objectFrame(["type": .string("ping")])) == .ping)
        #expect(PhoneBridgeFrame.parse(objectFrame(["type": .string("pong")])) == .pong)
        // Malformed frames are ignored, never guessed.
        #expect(PhoneBridgeFrame.parse(objectFrame(["port": .int(8200)])) == nil)
        #expect(PhoneBridgeFrame.parse(objectFrame(["type": .string("open"), "port": .int(8200)])) == nil)
        #expect(
            PhoneBridgeFrame.parse(objectFrame([
                "type": .string("data"),
                "bridgeId": .string("pb_abc12345"),
                "data": .string("not base64!"),
            ])) == nil
        )
        #expect(PhoneBridgeFrame.parse(.string("registered")) == nil)
    }

    @Test func attachSendsHelloAndFollowsPingPongAndOpenFrames() async {
        let scope = "test-\(UUID().uuidString)"
        defer { clearDefaults(scope: scope) }
        let transport = FakePhoneBridgeTransport(devices: ["device-1"])
        let client = PhoneBridgeClient(transport: transport, storageScope: scope)
        client.setEnabled(true)
        defer { client.setEnabled(false) }

        await waitUntil("attach") { transport.created.count == 1 }
        let duplex = transport.latest!
        await waitUntil("hello frame") { duplex.sent.contains { $0["type"]?.stringValue == "hello" } }
        let hello = duplex.sent.first { $0["type"]?.stringValue == "hello" }!
        #expect(hello["deviceId"]?.stringValue?.hasPrefix("iphone-") == true)
        #expect(hello["bridgeVersion"]?.stringValue == "1")
        #expect(hello["appVersion"]?.stringValue != nil)

        duplex.push(objectFrame(["type": .string("registered")]))
        await waitUntil("connected") { client.status == .connected }

        // The connector's heartbeat ping is answered with pong.
        duplex.push(objectFrame(["type": .string("ping")]))
        await waitUntil("pong") { duplex.sent.contains { $0["type"]?.stringValue == "pong" } }

        // The manual connection test measures pong latency.
        client.testConnection()
        await waitUntil("ping sent") { duplex.sent.contains { $0["type"]?.stringValue == "ping" } }
        duplex.push(objectFrame(["type": .string("pong")]))
        await waitUntil("latency") { client.latencyMilliseconds != nil }

        // A non-8200 open is refused without touching NWConnection.
        duplex.push(objectFrame([
            "type": .string("open"),
            "bridgeId": .string("pb_badport1"),
            "port": .int(22),
        ]))
        await waitUntil("port_refused") {
            duplex.sent.contains {
                $0["type"]?.stringValue == "error" && $0["code"]?.stringValue == "port_refused"
            }
        }

        // A channel-level disabled error is fatal: the loop stops and does
        // not hammer the connector.
        let attachesBeforeFatal = transport.created.count
        duplex.push(objectFrame([
            "type": .string("error"),
            "code": .string("phone_bridge_disabled"),
            "message": .string("Phone Bridge is disabled on this connector"),
        ]))
        await waitUntil("fatal") { client.isFatalError }
        #expect(client.status == .error("Phone Bridge is disabled on this connector"))
        try? await Task.sleep(for: .milliseconds(120))
        #expect(transport.created.count == attachesBeforeFatal)
    }

    @Test func disabledConnectorAttachIsFatalAndExplained() async {
        let scope = "test-\(UUID().uuidString)"
        defer { clearDefaults(scope: scope) }
        let transport = FakePhoneBridgeTransport(devices: ["device-1"])
        transport.attachError = MeshCallError(
            ErrorCode("failed_precondition"),
            "Phone Bridge is disabled on this connector",
            details: ["reason": .string("phone_bridge_disabled")]
        )
        let client = PhoneBridgeClient(transport: transport, storageScope: scope)
        client.setEnabled(true)
        defer { client.setEnabled(false) }
        await waitUntil("fatal") { client.isFatalError }
        #expect(client.lastError?.contains("手机控制") == true)
        #expect(transport.created.isEmpty)
    }

    @Test func lostStreamReconnectsOnTheNextAttach() async {
        let scope = "test-\(UUID().uuidString)"
        defer { clearDefaults(scope: scope) }
        let transport = FakePhoneBridgeTransport(devices: ["device-1"])
        let client = PhoneBridgeClient(transport: transport, storageScope: scope)
        client.setEnabled(true)
        defer { client.setEnabled(false) }
        await waitUntil("first attach") { transport.created.count == 1 }
        let first = transport.latest!
        await waitUntil("hello") { first.sent.contains { $0["type"]?.stringValue == "hello" } }
        first.push(objectFrame(["type": .string("registered")]))
        await waitUntil("connected") { client.status == .connected }

        first.finish(throwing: MeshCallError(.unavailable, "tunnel lost", retryable: true))
        await waitUntil("retry attach", timeout: 4) { transport.created.count == 2 }
        let second = transport.latest!
        await waitUntil("second hello") { second.sent.contains { $0["type"]?.stringValue == "hello" } }
        second.push(objectFrame(["type": .string("registered")]))
        await waitUntil("reconnected") { client.status == .connected }
    }

    @Test func disablingStopsTheAttachAndResetsState() async {
        let scope = "test-\(UUID().uuidString)"
        defer { clearDefaults(scope: scope) }
        let transport = FakePhoneBridgeTransport(devices: ["device-1"])
        let client = PhoneBridgeClient(transport: transport, storageScope: scope)
        client.setEnabled(true)
        await waitUntil("attach") { transport.created.count == 1 }
        let duplex = transport.latest!
        await waitUntil("hello") { duplex.sent.contains { $0["type"]?.stringValue == "hello" } }
        duplex.push(objectFrame(["type": .string("registered")]))
        await waitUntil("connected") { client.status == .connected }
        client.setEnabled(false)
        await waitUntil("off") { client.status == .off }
        await waitUntil("duplex cancelled") { duplex.cancelled }
        #expect(client.isEnabled == false)
        #expect(client.currentComputerName == nil)
        #expect(client.latencyMilliseconds == nil)
        #expect(duplex.cancelled)
    }

    private func clearDefaults(scope: String) {
        UserDefaults.standard.removeObject(forKey: "phoneBridge.enabled.\(scope)")
        UserDefaults.standard.removeObject(forKey: "phoneBridge.deviceId.\(scope)")
    }
}
