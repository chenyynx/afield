import Foundation
import Testing
import AfieldClientCore
import AfieldData
import MeshCall
@testable import AfieldAppCore

/// The v1 Changes RPC payloads (generated `ChangesResponse` / `ChangeScopesResponse`)
/// mapped onto the sheet's models, and the failure classification that keeps an
/// old connector graceful.
@Suite struct ChangesV1MappingTests {
    @Test func mapsAChangesResponseOntoTheSheetModel() {
        let response = ChangesResponse(
            isGit: true,
            root: "/work/repo",
            base: "abc123",
            head: nil,
            files: [
                ChangesFile(
                    path: "Sources/A.swift",
                    oldPath: nil,
                    status: "modified",
                    added: 3,
                    removed: 1,
                    binary: false,
                    patch: "diff --git a/Sources/A.swift b/Sources/A.swift",
                    truncated: false
                ),
                ChangesFile(
                    path: "img.png",
                    oldPath: nil,
                    status: "added",
                    added: 0,
                    removed: 0,
                    binary: true,
                    patch: "",
                    truncated: false
                ),
            ],
            fileCount: 2,
            truncated: false,
            scope: "commit",
            commit: "abc123"
        )
        let mapped = ChangesV1Service.mapChanges(response)
        #expect(mapped.isGit)
        #expect(mapped.root == "/work/repo")
        #expect(mapped.base == "abc123")
        #expect(mapped.head == nil)
        #expect(mapped.fileCount == 2)
        #expect(mapped.truncated == false)
        #expect(mapped.scope == "commit")
        #expect(mapped.commit == "abc123")
        #expect(mapped.source == nil)
        #expect(mapped.files.map(\.path) == ["Sources/A.swift", "img.png"])
        let first = mapped.files[0]
        #expect(first.status == "modified")
        #expect(first.added == 3)
        #expect(first.removed == 1)
        #expect(first.binary == false)
        #expect(first.oldPath == nil)
        #expect(first.patch.hasPrefix("diff --git"))
        let second = mapped.files[1]
        #expect(second.binary)
        #expect(second.patch.isEmpty)
        #expect(mapped.added == 3)
        #expect(mapped.removed == 1)
    }

    @Test func mapsNullBaseAndOptionalFields() {
        let response = ChangesResponse(
            isGit: false,
            root: "/work/plain",
            base: nil,
            head: nil,
            files: [],
            fileCount: 0,
            truncated: true,
            source: "cumulative",
            outsideIncomplete: true,
            outsideWindowed: false
        )
        let mapped = ChangesV1Service.mapChanges(response)
        #expect(mapped.isGit == false)
        #expect(mapped.base == "")
        #expect(mapped.truncated)
        #expect(mapped.source == "cumulative")
        #expect(mapped.outsideIncomplete == true)
        #expect(mapped.outsideWindowed == false)
        #expect(mapped.isEmpty)
    }

    @Test func mapsAScopesResponseAndKeepsTurnScopeOffWhenAbsent() {
        let response = ChangeScopesResponse(
            supported: true,
            isGit: true,
            root: "/work/repo",
            branch: "feat/chat",
            upstream: "origin/feat/chat",
            baseRef: "origin/main",
            options: [
                ChangeScopesOption(id: "all", source: "pushedCommitsAndOwnEdits", base: "aaa", head: nil),
                ChangeScopesOption(id: "ownEdits", source: "ownEdits", base: "HEAD", head: nil),
            ],
            commits: [
                ChangeScopesCommit(
                    sha: "bbb",
                    shortSha: "bbb",
                    subject: "Fix it",
                    authorTime: "2026-12-17T10:00:00+08:00",
                    parents: ["aaa"]
                ),
            ],
            commitsTruncated: false
        )
        let scopes = ChangesV1Service.mapScopes(response)
        #expect(scopes.supported)
        #expect(scopes.isGit)
        #expect(scopes.branch == "feat/chat")
        #expect(scopes.upstream == "origin/feat/chat")
        #expect(scopes.baseRef == "origin/main")
        #expect(scopes.options.map(\.id) == ["all", "ownEdits"])
        #expect(scopes.options[0].source == "pushedCommitsAndOwnEdits")
        #expect(scopes.options[0].base == "aaa")
        #expect(scopes.option("ownEdits")?.base == "HEAD")
        #expect(scopes.commits.count == 1)
        #expect(scopes.commits[0].subject == "Fix it")
        #expect(scopes.commits[0].parents == ["aaa"])
        #expect(scopes.commitsTruncated == false)
        // Wave 4a: the connector advertises no turn scope, so the menu must
        // not offer "本轮编辑".
        #expect(scopes.turnScope == false)
        #expect(scopes.offersTurns == false)
        #expect(scopes.offersChoice)
    }

    @Test func oldConnectorMethodNotFoundReadsAsChangesUnavailable() {
        let mesh = MeshCallError(.methodNotFound, "no such method")
        #expect(V2SessionDetailService.changesV1Error(mesh) is SessionChangesUnavailable)

        let other = MeshCallError("failed_precondition", "git scopes ran out of time")
        let mapped = V2SessionDetailService.changesV1Error(other)
        let runtime = mapped as? V2RuntimeError
        #expect(runtime?.code == "failed_precondition")
        #expect(runtime?.message == "git scopes ran out of time")
    }

    @Test func goneTurnNotFoundReadsAsTurnChangesGone() {
        let gone = MeshCallError("not_found", "not_found: turn not found")
        #expect(
            V2SessionDetailService.changesV1Error(gone, query: V2SessionChangesQuery.turn("t1")) is SessionTurnChangesGone
        )
        // Another scope's not_found keeps its message; a different turn-scope
        // failure is not "that turn is gone".
        let otherScope = V2SessionDetailService.changesV1Error(gone, query: V2SessionChangesQuery.branchDefault)
        let otherScopeRuntime = otherScope as? V2RuntimeError
        #expect(otherScopeRuntime != nil)
        let otherMessage = MeshCallError("not_found", "not_found: session not found")
        let otherMessageRuntime = V2SessionDetailService.changesV1Error(
            otherMessage, query: V2SessionChangesQuery.turn("t1")
        ) as? V2RuntimeError
        #expect(otherMessageRuntime != nil)
    }

    @Test func mapsATurnScopePageAndOutsideRepoFiles() {
        let turnResponse = ChangesResponse(
            isGit: true,
            root: "/work/plain",
            base: "turn",
            head: nil,
            files: [
                ChangesFile(
                    path: "notes/todo.md",
                    oldPath: nil,
                    status: "modified",
                    added: 2,
                    removed: 0,
                    binary: false,
                    patch: "diff --git a/notes/todo.md b/notes/todo.md",
                    truncated: false,
                    source: "turn",
                    outsideRepo: nil,
                    ignored: nil
                ),
            ],
            fileCount: 1,
            truncated: false,
            scope: "turn",
            turn: "turn-1"
        )
        let turnPage = ChangesV1Service.mapChanges(turnResponse)
        #expect(turnPage.scope == "turn")
        #expect(turnPage.turn == "turn-1")
        #expect(turnPage.source == nil)
        #expect(turnPage.files[0].source == "turn")
        #expect(turnPage.files[0].outsideRepo == nil)

        let mergedResponse = ChangesResponse(
            isGit: true,
            root: "/work/repo",
            base: "abc123",
            head: nil,
            files: [
                ChangesFile(
                    path: "/home/u/.env",
                    oldPath: nil,
                    status: "modified",
                    added: 1,
                    removed: 0,
                    binary: false,
                    patch: "diff --git a//home/u/.env b//home/u/.env",
                    truncated: false,
                    source: "cumulative",
                    outsideRepo: true,
                    ignored: true
                ),
            ],
            fileCount: 1,
            truncated: false,
            source: nil,
            outsideIncomplete: true,
            outsideWindowed: true
        )
        let merged = ChangesV1Service.mapChanges(mergedResponse)
        #expect(merged.source == nil)
        #expect(merged.outsideIncomplete == true)
        #expect(merged.outsideWindowed == true)
        let outside = merged.files[0]
        #expect(outside.source == "cumulative")
        #expect(outside.outsideRepo == true)
        #expect(outside.ignored == true)
    }

    @Test func mapsTurnScopeTurnsIntoTheMenuModel() {
        let response = ChangeScopesResponse(
            supported: true,
            isGit: true,
            root: "/work/repo",
            branch: "feat/chat",
            upstream: nil,
            baseRef: "origin/main",
            options: [
                ChangeScopesOption(id: "all", source: "pushedCommitsAndOwnEdits", base: "aaa", head: nil),
            ],
            commits: [],
            commitsTruncated: false,
            turnScope: true,
            turns: [
                ChangeScopesTurn(
                    id: "turn-2",
                    fileCount: 3,
                    startedAt: "2026-12-17T10:00:00+08:00",
                    endedAt: "2026-12-17T10:01:00+08:00",
                    partial: true
                ),
                ChangeScopesTurn(
                    id: "turn-1",
                    fileCount: 1,
                    startedAt: nil,
                    endedAt: nil,
                    partial: false
                ),
            ],
            turnsTruncated: true
        )
        let scopes = ChangesV1Service.mapScopes(response)
        #expect(scopes.turnScope)
        #expect(scopes.offersTurns)
        #expect(scopes.turnsTruncated)
        #expect(scopes.turns.map(\.id) == ["turn-2", "turn-1"])
        #expect(scopes.turns[0].fileCount == 3)
        #expect(scopes.turns[0].startedAt == "2026-12-17T10:00:00+08:00")
        #expect(scopes.turns[0].endedAt == "2026-12-17T10:01:00+08:00")
        #expect(scopes.turns[0].partial == true)
        #expect(scopes.turns[1].partial == false)
        #expect(scopes.turns[1].startedAt == nil)
    }
}
