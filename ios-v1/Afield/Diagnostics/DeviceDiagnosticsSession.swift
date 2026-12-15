import AfieldClientCore
import AfieldData
import Foundation

nonisolated struct DeviceLogDevice: Sendable, Hashable, Identifiable {
    let id: String
    let name: String
    let platform: String
    let presence: String
    let modeHint: String

    var isOnline: Bool { presence == "online" }
    var isEncrypted: Bool { modeHint == "encrypted" }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? id : trimmed
    }
}

/// Diagnostics view over the shared v1 session runtime: owner devices from
/// `afield.v1.Control` and per-device logs over the shared tunnel pool.
actor DeviceDiagnosticsSession {
    private let runtime: V1SessionRuntime

    init(runtime: V1SessionRuntime) {
        self.runtime = runtime
    }

    func listDevices() async throws -> [DeviceLogDevice] {
        let devices = try await runtime.control.listDevices()
        await runtime.pool.updateModeHints(devices)
        return devices
            .filter { !$0.isShared }
            .map {
                DeviceLogDevice(
                    id: $0.id,
                    name: $0.name,
                    platform: $0.platform,
                    presence: $0.presence,
                    modeHint: $0.modeHint
                )
            }
            .sorted { lhs, rhs in
                if lhs.isOnline != rhs.isOnline { return lhs.isOnline }
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            }
    }

    func logsSource(for deviceID: String) async throws -> LogsClientDeviceLogsSource {
        let client = try await runtime.pool.logsClient(for: deviceID)
        return LogsClientDeviceLogsSource(client: client)
    }
}
