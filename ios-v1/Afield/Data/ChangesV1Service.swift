import AfieldClientCore
import AfieldData
import Foundation

/// Changes sheet data over the v1 `afield.v1.Device` tunnel (M2 #10).
///
/// The connector is the single source of truth for a session's changes: it
/// owns the workspace and git, and answers `get_changes` (the branch or one
/// commit's diff) and `get_change_scopes` (the scope menu). The control plane
/// stores no conversation content and never computes these numbers.
nonisolated final class ChangesV1Service: Sendable {
    let runtime: V1SessionRuntime

    init(runtime: V1SessionRuntime) {
        self.runtime = runtime
    }

    /// The session workspace's read-only diff (`scope=branch` or `commit`).
    func changes(
        connectorId: V2ConnectorID,
        sessionId: V2SessionID,
        query: V2SessionChangesQuery
    ) async throws -> V2SessionChanges {
        let client = try await runtime.pool.deviceClient(for: connectorId)
        let response = try await client.getChanges(
            sessionID: sessionId,
            root: nil,
            scope: query.scope,
            base: query.scope == "branch" ? query.base : nil,
            head: query.scope == "branch" ? query.head : nil,
            commit: query.scope == "commit" ? query.commit : nil,
            turn: query.scope == "turn" ? query.turn : nil,
            maxBytes: nil,
            maxFiles: nil
        )
        return Self.mapChanges(response)
    }

    /// What the scope menu can offer. Every way of not having it — an old
    /// connector without `get_change_scopes`, a failed read — is
    /// `.unsupported`: the menu is an enhancement, never a reason to fail the
    /// sheet.
    func scopes(connectorId: V2ConnectorID, sessionId: V2SessionID) async -> V2SessionChangeScopes {
        do {
            let client = try await runtime.pool.deviceClient(for: connectorId)
            let response = try await client.getChangeScopes(sessionID: sessionId, root: nil)
            return Self.mapScopes(response)
        } catch {
            return .unsupported
        }
    }

    /// Maps the generated `ChangesResponse` onto the sheet's model.
    static func mapChanges(_ response: ChangesResponse) -> V2SessionChanges {
        V2SessionChanges(
            isGit: response.isGit,
            root: response.root,
            base: response.base ?? "",
            head: response.head,
            files: response.files.map(mapFile),
            fileCount: response.fileCount,
            truncated: response.truncated,
            source: response.source,
            scope: response.scope,
            commit: response.commit,
            turn: response.turn,
            outsideIncomplete: response.outsideIncomplete,
            outsideWindowed: response.outsideWindowed
        )
    }

    private static func mapFile(_ file: ChangesFile) -> V2FileDiff {
        V2FileDiff(
            path: file.path,
            oldPath: file.oldPath,
            status: file.status,
            added: file.added,
            removed: file.removed,
            binary: file.binary,
            patch: file.patch,
            truncated: file.truncated,
            source: file.source,
            outsideRepo: file.outsideRepo,
            ignored: file.ignored
        )
    }

    /// Maps the generated `ChangeScopesResponse` onto the menu's model.
    static func mapScopes(_ response: ChangeScopesResponse) -> V2SessionChangeScopes {
        var scopes = V2SessionChangeScopes(supported: response.supported)
        scopes.isGit = response.isGit
        scopes.branch = response.branch
        scopes.upstream = response.upstream
        scopes.baseRef = response.baseRef
        scopes.options = response.options.map {
            V2SessionChangeScopes.Option(id: $0.id, source: $0.source, base: $0.base, head: $0.head)
        }
        scopes.commits = response.commits.map {
            V2SessionChangeScopes.Commit(
                sha: $0.sha,
                shortSha: $0.shortSha,
                subject: $0.subject,
                authorTime: $0.authorTime,
                parents: $0.parents
            )
        }
        scopes.commitsTruncated = response.commitsTruncated
        scopes.turnScope = response.turnScope ?? false
        scopes.turns = (response.turns ?? []).map {
            V2SessionChangeScopes.Turn(
                id: $0.id,
                fileCount: $0.fileCount,
                startedAt: $0.startedAt,
                endedAt: $0.endedAt,
                partial: $0.partial
            )
        }
        scopes.turnsTruncated = response.turnsTruncated ?? false
        return scopes
    }
}
