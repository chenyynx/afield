import AfieldClientCore
import Foundation

/// Maps v1 `afield.v1.Control` device records onto the frozen v2 `V2Connector`
/// shape the views consume.
nonisolated enum DeviceConnectorMapper {
    static func connector(
        from device: ListDevicesResponseDeviceRecord,
        accountID: String
    ) -> V2Connector {
        V2Connector(
            id: device.id,
            userId: device.ownerUserID ?? accountID,
            name: device.name,
            connectorKind: device.platform,
            deviceOs: device.platform,
            status: V2ConnectorPresence(rawValue: device.presence) ?? .unknown,
            lastSeenAt: device.lastSeenAt,
            createdAt: device.createdAt,
            updatedAt: device.lastSeenAt,
            color: device.color,
            connectorVersion: device.connectorVersion,
            modeHint: device.modeHint,
            e2ePublicKeyHint: device.e2ePublicKeyHint,
            ownership: device.ownership,
            shareId: device.shareID,
            shareRole: device.shareRole,
            sharedAt: device.sharedAt,
            ownerUserId: device.ownerUserID,
            ownerDisplayName: device.ownerDisplayName,
            summary: device.summary.map {
                V2ConnectorSummary(
                    runtimes: $0.runtimes,
                    activeSessions: $0.activeSessions,
                    pendingApprovals: $0.pendingApprovals
                )
            }
        )
    }

    static func connector(from device: DeviceRecord, accountID: String) -> V2Connector {
        V2Connector(
            id: device.id,
            userId: device.ownerUserID ?? accountID,
            name: device.name,
            connectorKind: device.platform,
            deviceOs: device.platform,
            status: V2ConnectorPresence(rawValue: device.presence) ?? .unknown,
            lastSeenAt: device.lastSeenAt,
            createdAt: device.createdAt,
            updatedAt: device.lastSeenAt,
            color: device.color,
            connectorVersion: device.connectorVersion,
            modeHint: device.modeHint,
            e2ePublicKeyHint: device.e2ePublicKeyHint,
            ownership: device.ownership,
            shareId: device.shareID,
            shareRole: device.shareRole,
            sharedAt: device.sharedAt,
            ownerUserId: device.ownerUserID,
            ownerDisplayName: device.ownerDisplayName,
            summary: device.summary.map {
                V2ConnectorSummary(
                    runtimes: $0.runtimes,
                    activeSessions: $0.activeSessions,
                    pendingApprovals: $0.pendingApprovals
                )
            }
        )
    }
}
