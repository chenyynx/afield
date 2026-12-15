import AfieldClientCore
import Foundation

/// Authenticated v1 device mutations backed by `afield.v1.Control`.
nonisolated final class V1DeviceController: Sendable {
    let runtime: V1SessionRuntime
    let accountID: String

    init(runtime: V1SessionRuntime, accountID: String) {
        self.runtime = runtime
        self.accountID = accountID
    }

    func connector(from device: ListDevicesResponseDeviceRecord) -> V2Connector {
        DeviceConnectorMapper.connector(from: device, accountID: accountID)
    }

    func connector(from device: DeviceRecord) -> V2Connector {
        DeviceConnectorMapper.connector(from: device, accountID: accountID)
    }

    func rename(deviceID: String, name: String) async throws -> V2Connector {
        do {
            let record = try await runtime.control.renameDevice(deviceID: deviceID, name: name)
            return connector(from: record)
        } catch {
            throw Self.map(error)
        }
    }

    /// Deleting an owned device revokes its credentials and drops the local
    /// trust pin and pooled tunnel; the server broadcasts the removal event.
    func delete(deviceID: String) async throws {
        do {
            try await runtime.control.deleteDevice(deviceID: deviceID)
        } catch {
            throw Self.map(error)
        }
        await runtime.pool.invalidate(deviceID: deviceID)
        try? runtime.trust.remove(deviceID: deviceID)
    }

    func setColor(deviceID: String, color: String?) async throws -> V2Connector {
        do {
            let record = try await runtime.control.setDeviceColor(deviceID: deviceID, color: color)
            return connector(from: record)
        } catch {
            throw Self.map(error)
        }
    }

    private static func map(_ error: Error) -> Error {
        if error is CancellationError { return error }
        if error is ControlDeviceError { return error }
        return ControlDeviceError(error)
    }
}
