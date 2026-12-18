import AfieldClientCore
import Foundation

/// Synchronises the phone's local vault registry with the control plane's
/// `/wiki/vaults` rows so MCP clients can be granted per-vault access.
///
/// The vault lives on the connector; the server row only records where it is
/// and whether it is sensitive. A failure here must never block local Wiki
/// use (it is reported through diagnostics instead).
nonisolated protocol WikiVaultRegistrySync: Sendable {
    func upsert(connectorId: String, root: String, name: String, sensitive: Bool) async throws
    func setSensitive(connectorId: String, root: String, sensitive: Bool) async throws
    func remove(connectorId: String, root: String) async throws
}

/// Production implementation backed by `AuthSession`'s `/wiki/vaults` calls.
nonisolated struct ControlWikiVaultRegistry: WikiVaultRegistrySync {
    let auth: AuthSession

    func upsert(connectorId: String, root: String, name: String, sensitive: Bool) async throws {
        _ = try await auth.upsertWikiVault(
            connectorID: connectorId,
            root: root,
            name: name,
            sensitive: sensitive
        )
    }

    func setSensitive(connectorId: String, root: String, sensitive: Bool) async throws {
        let vaults = try await auth.listWikiVaults()
        guard let match = vaults.first(where: { $0.connectorID == connectorId && $0.root == root })
        else { return }
        _ = try await auth.setWikiVaultSensitive(vaultID: match.id, sensitive: sensitive)
    }

    func remove(connectorId: String, root: String) async throws {
        let vaults = try await auth.listWikiVaults()
        guard let match = vaults.first(where: { $0.connectorID == connectorId && $0.root == root })
        else { return }
        try await auth.deleteWikiVault(vaultID: match.id)
    }
}
