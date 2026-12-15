import AfieldClientCore
import Foundation

/// App-wide owner of the single v1 session stack: keychain-backed identity,
/// AuthSession, ControlPlaneClient and the per-device DeviceTunnelPool.
/// One instance lives on AppState so diagnostics, login and (next) the device
/// list all share the same session, tunnel pool and trust records.
nonisolated final class V1SessionRuntime: Sendable {
    let keychain: AfieldClientCore.KeychainStore
    let identity: ClientIdentityStore
    let trust: TrustStore
    let auth: AuthSession
    let control: ControlPlaneClient
    let pool: DeviceTunnelPool

    init(urlSession: URLSession = .shared) {
        let keychain = AfieldClientCore.KeychainStore()
        let identity = ClientIdentityStore(store: keychain)
        let trust = TrustStore(store: keychain)
        let auth = AuthSession(store: keychain, identity: identity, urlSession: urlSession)
        let control = ControlPlaneClient(auth: auth)
        let pool = DeviceTunnelPool(issuer: control, trust: trust, identity: identity)
        self.keychain = keychain
        self.identity = identity
        self.trust = trust
        self.auth = auth
        self.control = control
        self.pool = pool
    }

    /// Tears down every router mesh and pooled tunnel; the AuthSession itself
    /// is cleared separately by `auth.signOut()`.
    func closeConnections() async {
        await pool.closeAll()
        await control.close()
    }
}
