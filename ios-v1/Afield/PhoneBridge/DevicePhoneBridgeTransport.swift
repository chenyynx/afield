import AfieldClientCore
import Foundation
import MeshCall

/// The real Phone Bridge transport: each attach opens the owner-tunnel
/// `afield.v1.Device/phone_attach` duplex on one paired computer. The
/// connector is the side that reaches the phone's loopback iCTRL; this end
/// only relays the phone's local iCTRL TCP connections as frames.
nonisolated struct DevicePhoneBridgeTransport: PhoneBridgeTransport {
    let runtime: V1SessionRuntime
    let directory: ControlDeviceDirectory

    func onlineDeviceIDs() async -> [String] {
        let devices = await directory.currentDevices()
        return devices
            .filter { $0.presence == "online" && ($0.ownership ?? "owned") == "owned" }
            .map(\.id)
    }

    func attach(deviceID: String, port: UInt16) async throws -> any PhoneBridgeDuplex {
        let client = try await runtime.pool.deviceClient(for: deviceID)
        let call = try await client.phoneAttach(
            port: Double(port),
            purpose: "phone-control"
        )
        return MeshCallPhoneBridgeDuplex(call: call)
    }
}

/// One `DuplexCall<PhoneToConnectorFrame, ConnectorToPhoneFrame>` adapted to
/// the bridge's send / frame-stream / cancel seam. Output frames are read
/// concurrently with sending (MeshCall's duplex needs both sides draining).
final class MeshCallPhoneBridgeDuplex: PhoneBridgeDuplex, @unchecked Sendable {
    private let call: DuplexCall<MeshCall.JSONValue, MeshCall.JSONValue>

    init(call: DuplexCall<MeshCall.JSONValue, MeshCall.JSONValue>) {
        self.call = call
    }

    func send(_ frame: MeshCall.JSONValue) async throws {
        try await call.send(frame)
    }

    func cancel() async {
        await call.cancel()
    }

    func frames() -> AsyncThrowingStream<MeshCall.JSONValue, any Error> {
        let call = self.call
        return AsyncThrowingStream(bufferingPolicy: .bufferingOldest(2048)) { continuation in
            let task = Task {
                do {
                    for try await frame in call {
                        if case .dropped = continuation.yield(frame) { break }
                    }
                    continuation.finish()
                } catch {
                    if Task.isCancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
                Task { await call.cancel() }
            }
        }
    }
}
