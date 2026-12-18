from __future__ import annotations

import base64
import hashlib
from typing import Any

from meshcall import MeshCallError

from afield_control.core.models import PresenceReport
from afield_control.core.utc import utc_now_iso


def _pkce_pair() -> tuple[str, str]:
    verifier = "verifier-" + "y" * 40
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode("ascii")).digest()).decode("ascii").rstrip("=")
    return verifier, challenge


async def _register_user_and_device(http_client, app, *, email: str = "wiki@example.test") -> tuple[dict[str, str], str]:
    user = (
        await http_client.post(
            "/auth/register",
            json={"email": email, "password": "password-1234", "display_name": "Wiki"},
        )
    ).json()
    hdr = {"Authorization": f"Bearer {user['access_token']}"}
    device = (
        await http_client.post(
            "/devices/register",
            json={"name": "Wiki Box", "platform": "linux", "mode_hint": "normal"},
            headers=hdr,
        )
    ).json()["device"]
    await app.state.device_service.handle_presence_report(
        authenticated_device_id=device["id"],
        report=PresenceReport(
            device_id=device["id"],
            platform="linux",
            connector_version="3.0.0",
            mode_hint="normal",
            sent_at=utc_now_iso(),
        ),
    )
    return hdr, device["id"]


class FakeWikiVault:
    """Minimal in-memory afield.v1.Device fs handler rooted at ``root``."""

    def __init__(self, root: str, files: dict[str, bytes]) -> None:
        self.root = root.rstrip("/")
        self.files = dict(files)
        self.calls: list[tuple[str, dict[str, Any], dict[str, str]]] = []

    def rel(self, path: str) -> str:
        prefix = self.root + "/"
        if path == self.root:
            return ""
        if not path.startswith(prefix):
            raise AssertionError(f"path outside fake vault: {path}")
        return path[len(prefix):]

    def abs(self, relative: str) -> str:
        return f"{self.root}/{relative}" if relative else self.root

    def sha(self, relative: str) -> str:
        return hashlib.sha256(self.files[relative]).hexdigest()

    def __call__(self, service: str, method: str, payload: dict[str, Any], meta: dict[str, str]):
        self.calls.append((method, dict(payload), dict(meta)))
        if service != "afield.v1.Device":
            raise AssertionError(f"unexpected service {service}")
        if method == "fs_stat":
            relative = self.rel(str(payload["file_path"]))
            if relative not in self.files:
                raise MeshCallError("not_found", f"no such file or directory: {payload['file_path']}")
            data = self.files[relative]
            return {
                "path": self.abs(relative),
                "name": relative.rsplit("/", 1)[-1],
                "kind": "file",
                "is_dir": False,
                "is_file": True,
                "is_symlink": False,
                "size_bytes": len(data),
                "mtime": "2026-12-18T00:00:00.000Z",
                "sha256": hashlib.sha256(data).hexdigest() if payload.get("include_sha256") else None,
            }
        if method == "fs_read":
            relative = self.rel(str(payload["file_path"]))
            if relative not in self.files:
                raise MeshCallError("not_found", f"no such file or directory: {payload['file_path']}")
            data = self.files[relative]
            offset = int(payload.get("offset_bytes") or 0)
            cap = int(payload["max_bytes"])
            chunk = data[offset : offset + cap]
            text: str | None
            if offset == 0:
                try:
                    if b"\x00" in chunk:
                        raise UnicodeDecodeError("utf-8", chunk, 0, 1, "nul")
                    text = chunk.decode("utf-8")
                except UnicodeDecodeError:
                    text = None
            else:
                text = None
            end = offset + len(chunk)
            return {
                "path": self.abs(relative),
                "encoding": "utf8" if text is not None else "base64",
                "content": text if text is not None else base64.b64encode(chunk).decode("ascii"),
                "size_bytes": len(data),
                "offset_bytes": offset,
                "bytes_read": len(chunk),
                "truncated": end < len(data),
                "eof": end >= len(data),
                "mtime": "2026-12-18T00:00:00.000Z",
            }
        if method == "fs_write":
            relative = self.rel(str(payload["file_path"]))
            data = str(payload["content"]).encode("utf-8")
            if_match = payload.get("if_match")
            exists = relative in self.files
            if if_match == "" and exists:
                raise MeshCallError("already_exists", f"file already exists: {payload['file_path']}")
            if if_match is not None and if_match != "":
                if not exists:
                    raise MeshCallError(
                        "failed_precondition",
                        f"file disappeared (expected sha256={if_match})",
                        details={"reason": "stale"},
                    )
                current = self.sha(relative)
                if current.lower() != str(if_match).lower():
                    raise MeshCallError(
                        "failed_precondition",
                        f"file changed on disk (expected sha256={if_match}, found sha256={current})",
                        details={"reason": "stale"},
                    )
            self.files[relative] = data
            return {
                "path": self.abs(relative),
                "size_bytes": len(data),
                "mtime": "2026-12-18T00:00:01.000Z",
                "sha256": hashlib.sha256(data).hexdigest(),
            }
        if method == "fs_move":
            source = self.rel(str(payload["path"]))
            destination = self.rel(str(payload["destination"]))
            if source not in self.files:
                raise MeshCallError("not_found", f"no such file or directory: {payload['path']}")
            if destination in self.files:
                raise MeshCallError("already_exists", f"destination already exists: {payload['destination']}")
            self.files[destination] = self.files.pop(source)
            return {"path": self.abs(destination), "previous_path": self.abs(source)}
        if method == "fs_trash":
            relative = self.rel(str(payload["path"]))
            if relative not in self.files:
                raise MeshCallError("not_found", f"no such file or directory: {payload['path']}")
            batch = "20261218-000000"
            trashed = f".trash/{batch}/{relative}"
            self.files[trashed] = self.files.pop(relative)
            return {
                "path": self.abs(trashed),
                "previous_path": self.abs(relative),
                "relative_path": relative,
                "batch": batch,
            }
        if method == "fs_list":
            target = self.rel(str(payload["dir_path"]))
            prefix = f"{target}/" if target else ""
            entries: list[dict[str, Any]] = []
            seen_dirs: set[str] = set()
            for relative in sorted(self.files):
                if not relative.startswith(prefix):
                    continue
                rest = relative[len(prefix):]
                if "/" in rest:
                    name = rest.split("/", 1)[0]
                    if name not in seen_dirs and not name.startswith("."):
                        seen_dirs.add(name)
                        entries.append(
                            {
                                "name": name,
                                "path": self.abs(f"{prefix}{name}"),
                                "kind": "dir",
                                "is_dir": True,
                                "is_symlink": False,
                                "size_bytes": 0,
                                "mtime": "2026-12-18T00:00:00.000Z",
                            }
                        )
                else:
                    if rest.startswith("."):
                        continue
                    entries.append(
                        {
                            "name": rest,
                            "path": self.abs(relative),
                            "kind": "file",
                            "is_dir": False,
                            "is_symlink": False,
                            "size_bytes": len(self.files[relative]),
                            "mtime": "2026-12-18T00:00:00.000Z",
                        }
                    )
            entries.sort(key=lambda row: (not row["is_dir"], row["name"]))
            return {
                "path": self.abs(target),
                "parent": self.root,
                "entries": entries,
                "truncated": False,
            }
        if method == "fs_walk":
            target = self.rel(str(payload["path"]))
            prefix = f"{target}/" if target else ""
            files: list[dict[str, Any]] = []
            for relative in sorted(self.files):
                if not relative.startswith(prefix):
                    continue
                rest = relative[len(prefix):]
                if any(part.startswith(".") for part in rest.split("/")):
                    continue
                data = self.files[relative]
                files.append(
                    {
                        "path": self.abs(relative),
                        "relative_path": rest,
                        "name": rest.rsplit("/", 1)[-1],
                        "size_bytes": len(data),
                        "modified_ms": 1_700_000_000_000,
                    }
                )
            return {"path": self.abs(target), "files": files, "truncated": False}
        if method == "fs_search_content":
            return {
                "path": payload["path"],
                "query": payload["query"],
                "mode": payload.get("mode", "all"),
                "folder": payload.get("folder", ""),
                "results": [
                    {
                        "path": "notes/A.md",
                        "title": "A",
                        "snippet": "hello <mark>知识管理</mark>",
                        "score": -1.25,
                        "modified_ms": 1_700_000_000_000,
                        "size_bytes": 5,
                        "sha256": "a" * 64,
                    }
                ],
                "total": 1,
                "truncated": False,
                "indexed_files": 2,
            }
        raise AssertionError(f"unexpected device method {method}")


async def _register_client(http_client, name: str = "Wiki Client") -> str:
    res = await http_client.post(
        "/oauth/register",
        json={"client_name": name, "redirect_uris": ["https://afield.local/cb"]},
    )
    assert res.status_code == 201
    return res.json()["client_id"]


async def _wiki_mcp_call(http_client, token: str, payload: dict[str, Any]):
    return await http_client.post(
        "/mcp/wiki",
        json=payload,
        headers={"Authorization": f"Bearer {token}"},
    )


async def test_wiki_vault_registry_prm_pat_and_token_lifecycle(app, http_client, router_pool) -> None:
    hdr, device_id = await _register_user_and_device(http_client, app, email="wiki-reg@example.test")

    prm = await http_client.get("/.well-known/oauth-protected-resource/mcp/wiki")
    assert prm.status_code == 200
    body = prm.json()
    assert body["resource"] == "https://api.v1.example.test/mcp/wiki"
    assert body["scopes_supported"] == ["wiki:read", "wiki:write", "persona:read"]
    assert body["authorization_servers"] == ["https://api.v1.example.test"]

    # Register (upsert) a vault on an owned device.
    created = await http_client.post(
        "/wiki/vaults",
        json={"connector_id": device_id, "root": "/vault", "name": "My Wiki"},
        headers=hdr,
    )
    assert created.status_code == 200
    vault = created.json()["vault"]
    assert vault["name"] == "My Wiki"
    assert vault["sensitive"] is False
    again = (
        await http_client.post(
            "/wiki/vaults",
            json={"connector_id": device_id, "root": "/vault", "name": "Renamed Wiki"},
            headers=hdr,
        )
    ).json()["vault"]
    assert again["id"] == vault["id"]
    assert again["name"] == "Renamed Wiki"

    second = (
        await http_client.post(
            "/wiki/vaults",
            json={"connector_id": device_id, "root": "/vault2", "name": "Second"},
            headers=hdr,
        )
    ).json()["vault"]
    assert second["id"] != vault["id"]
    listed = await http_client.get("/wiki/vaults", headers=hdr)
    assert [v["id"] for v in listed.json()["vaults"]] == [vault["id"], second["id"]]
    assert (await http_client.post(
        "/wiki/vaults",
        json={"connector_id": "dev-missing", "root": "/x"},
        headers=hdr,
    )).status_code == 404
    deleted = await http_client.delete(f"/wiki/vaults/{second['id']}", headers=hdr)
    assert deleted.json()["ok"] is True
    assert [v["id"] for v in (await http_client.get("/wiki/vaults", headers=hdr)).json()["vaults"]] == [vault["id"]]

    # PAT with wiki:read only.
    pat_res = await http_client.post(
        "/mcp/wiki/pats",
        json={"name": "CLI", "scopes": ["wiki:read"], "vault_ids": [vault["id"]], "expires_in_days": 7},
        headers=hdr,
    )
    assert pat_res.status_code == 201
    pat = pat_res.json()
    assert pat["token"].startswith("aamcp_pat_")
    assert pat["scopes"] == ["wiki:read"]
    assert pat["vault_ids"] == [vault["id"]]

    # PRM points 401s at the wiki metadata document with the wiki scope challenge.
    unauthorized = await http_client.post("/mcp/wiki", json={"jsonrpc": "2.0", "id": 1, "method": "ping"})
    assert unauthorized.status_code == 401
    assert "/.well-known/oauth-protected-resource/mcp/wiki" in unauthorized.headers["www-authenticate"]
    assert "wiki:read wiki:write" in unauthorized.headers["www-authenticate"]
    bad_token = await http_client.post(
        "/mcp/wiki",
        json={"jsonrpc": "2.0", "id": 1, "method": "ping"},
        headers={"Authorization": "Bearer aamcp_bogus"},
    )
    assert bad_token.status_code == 401

    init = await _wiki_mcp_call(http_client, pat["token"], {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
    assert init.status_code == 200
    assert init.json()["result"]["serverInfo"]["name"] == "afield-wiki"
    tools = await _wiki_mcp_call(http_client, pat["token"], {"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
    names = [t["name"] for t in tools.json()["result"]["tools"]]
    assert "wiki_list_vaults" in names and "wiki_search" in names
    assert "wiki_write_note" not in names and "wiki_trash" not in names
    assert len(names) == 6

    vaults_call = await _wiki_mcp_call(
        http_client,
        pat["token"],
        {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "wiki_list_vaults", "arguments": {}}},
    )
    vaults_result = vaults_call.json()["result"]
    assert vaults_result["isError"] is False
    assert vaults_result["structuredContent"]["vaults"] == [
        {"id": vault["id"], "name": "Renamed Wiki", "sensitive": False, "last_seen_at": again["last_seen_at"]}
    ]
    forbidden_write = await _wiki_mcp_call(
        http_client,
        pat["token"],
        {
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": {"name": "wiki_write_note", "arguments": {"vault_id": vault["id"], "path": "A.md", "content": "x", "base_hash": "a" * 64}},
        },
    )
    assert forbidden_write.json()["error"]["code"] == -32003

    # Sensitive vaults disappear without persona:read and are refused on direct access.
    patched = await http_client.patch(
        f"/wiki/vaults/{vault['id']}",
        json={"sensitive": True},
        headers=hdr,
    )
    assert patched.json()["vault"]["sensitive"] is True
    hidden = await _wiki_mcp_call(
        http_client,
        pat["token"],
        {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "wiki_list_vaults", "arguments": {}}},
    )
    assert hidden.json()["result"]["structuredContent"]["vaults"] == []
    denied = await _wiki_mcp_call(
        http_client,
        pat["token"],
        {"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "wiki_list_dir", "arguments": {"vault_id": vault["id"]}}},
    )
    assert denied.json()["result"]["isError"] is True
    assert "persona_read_required" in denied.json()["result"]["content"][0]["text"]

    persona_pat = (
        await http_client.post(
            "/mcp/wiki/pats",
            json={"name": "Persona", "scopes": ["wiki:read", "persona:read"], "vault_ids": [vault["id"]]},
            headers=hdr,
        )
    ).json()
    persona_list = await _wiki_mcp_call(
        http_client,
        persona_pat["token"],
        {"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "wiki_list_vaults", "arguments": {}}},
    )
    assert len(persona_list.json()["result"]["structuredContent"]["vaults"]) == 1

    # PAT validation: needs wiki:read, known vaults, persona for sensitive vaults.
    assert (await http_client.post(
        "/mcp/wiki/pats",
        json={"scopes": ["wiki:write"], "vault_ids": [vault["id"]]},
        headers=hdr,
    )).status_code == 422
    assert (await http_client.post(
        "/mcp/wiki/pats",
        json={"scopes": ["wiki:read"], "vault_ids": [vault["id"]]},
        headers=hdr,
    )).status_code == 422
    assert (await http_client.post(
        "/mcp/wiki/pats",
        json={"scopes": ["wiki:read"], "vault_ids": ["vault_missing"]},
        headers=hdr,
    )).status_code == 422

    tokens = await http_client.get("/mcp/wiki/tokens", headers=hdr)
    token_ids = [t["id"] for t in tokens.json()["tokens"]]
    assert pat["id"] in token_ids and persona_pat["id"] in token_ids
    revoked = await http_client.delete(f"/mcp/wiki/tokens/{pat['id']}", headers=hdr)
    assert revoked.json()["ok"] is True
    after_revoke = await _wiki_mcp_call(
        http_client,
        pat["token"],
        {"jsonrpc": "2.0", "id": 8, "method": "ping"},
    )
    assert after_revoke.status_code == 401

    audit = await http_client.get("/mcp/wiki/audit", headers=hdr)
    entries = audit.json()["entries"]
    tools = [e["tool"] for e in entries]
    assert "wiki_list_vaults" in tools
    assert any(e["tool"] == "wiki_write_note" and e["outcome"].startswith("error:") for e in entries)
    assert all("content" not in e for e in entries)


async def test_wiki_oauth_consent_scopes_refresh_and_resource_binding(app, http_client, router_pool) -> None:
    hdr, device_id = await _register_user_and_device(http_client, app, email="wiki-oauth@example.test")
    vault = (
        await http_client.post(
            "/wiki/vaults",
            json={"connector_id": device_id, "root": "/vault", "name": "OAuth Wiki"},
            headers=hdr,
        )
    ).json()["vault"]
    client_id = await _register_client(http_client)
    resource = "https://api.v1.example.test/mcp/wiki"
    verifier, challenge = _pkce_pair()

    preview = await http_client.get(
        "/oauth/authorize",
        params={
            "client_id": client_id,
            "redirect_uri": "https://afield.local/cb",
            "scope": "wiki:read wiki:write",
            "resource": resource,
        },
        headers=hdr,
    )
    assert preview.status_code == 200
    preview_body = preview.json()
    assert preview_body["mode"] == "wiki"
    assert preview_body["resource"] == resource
    assert preview_body["eligible_devices"] == []
    assert [v["id"] for v in preview_body["eligible_vaults"]] == [vault["id"]]
    assert preview_body["sensitive_allowed"] is False
    scope_map = {s["scope"]: s for s in preview_body["scopes"]}
    assert scope_map["wiki:read"]["default_checked"] is True
    assert scope_map["wiki:write"]["default_checked"] is True
    assert scope_map["persona:read"]["high_risk"] is True
    assert preview_body["scopes"] and "devices:read" not in scope_map

    async def approve(scopes: list[str], vault_ids: list[str], resource_value: str | None = resource):
        return await http_client.post(
            "/oauth/authorize",
            json={
                "client_id": client_id,
                "redirect_uri": "https://afield.local/cb",
                "code_challenge": challenge,
                "code_challenge_method": "S256",
                "scopes": scopes,
                "vault_ids": vault_ids,
                **({"resource": resource_value} if resource_value is not None else {}),
            },
            headers=hdr,
        )

    assert (await approve(["wiki:read"], [])).status_code == 422
    assert (await approve(["wiki:write"], [vault["id"]])).status_code == 422
    assert (await approve(["wiki:read", "devices:read"], [vault["id"]])).status_code == 422
    assert (await approve(["wiki:read"], ["vault_missing"])).status_code == 404

    await http_client.patch(f"/wiki/vaults/{vault['id']}", json={"sensitive": True}, headers=hdr)
    assert (await approve(["wiki:read"], [vault["id"]])).status_code == 422
    awaited = await approve(["wiki:read", "wiki:write", "persona:read"], [vault["id"]])
    assert awaited.status_code == 200
    code = awaited.json()["code"]
    token_res = await http_client.post(
        "/oauth/token",
        data={
            "grant_type": "authorization_code",
            "client_id": client_id,
            "code": code,
            "redirect_uri": "https://afield.local/cb",
            "code_verifier": verifier,
        },
    )
    assert token_res.status_code == 200
    tokens = token_res.json()
    assert tokens["access_token"].startswith("aamcp_")
    assert tokens["refresh_token"].startswith("aamcp_r_")
    assert tokens["scope"] == "wiki:read wiki:write persona:read"

    # Wiki token works on /mcp/wiki (all 12 tools) but is bound to the wiki resource.
    tools = await _wiki_mcp_call(http_client, tokens["access_token"], {"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
    assert len(tools.json()["result"]["tools"]) == 12
    generic = await http_client.post(
        "/mcp",
        json={"jsonrpc": "2.0", "id": 1, "method": "ping"},
        headers={"Authorization": f"Bearer {tokens['access_token']}"},
    )
    assert generic.status_code == 401

    # Refresh rotates both tokens; the old refresh token and the old access token stop working.
    refreshed = await http_client.post(
        "/oauth/token",
        data={
            "grant_type": "refresh_token",
            "client_id": client_id,
            "refresh_token": tokens["refresh_token"],
        },
    )
    assert refreshed.status_code == 200
    rotated = refreshed.json()
    assert rotated["access_token"] != tokens["access_token"]
    assert rotated["refresh_token"] != tokens["refresh_token"]
    assert (await http_client.post(
        "/oauth/token",
        data={
            "grant_type": "refresh_token",
            "client_id": client_id,
            "refresh_token": tokens["refresh_token"],
        },
    )).status_code == 400
    assert (await _wiki_mcp_call(http_client, tokens["access_token"], {"jsonrpc": "2.0", "id": 2, "method": "ping"})).status_code == 401
    assert (await _wiki_mcp_call(http_client, rotated["access_token"], {"jsonrpc": "2.0", "id": 3, "method": "ping"})).status_code == 200

    # Revoking the grant kills the live token immediately.
    grants = await http_client.get("/mcp/grants", headers=hdr)
    wiki_grants = [g for g in grants.json()["grants"] if g["resource_key"] == "wiki-anywhere"]
    assert len(wiki_grants) == 1
    assert wiki_grants[0]["vault_ids"] == [vault["id"]]
    await http_client.delete(f"/mcp/grants/{wiki_grants[0]['id']}", headers=hdr)
    assert (await _wiki_mcp_call(http_client, rotated["access_token"], {"jsonrpc": "2.0", "id": 4, "method": "ping"})).status_code == 401


async def test_wiki_tools_map_connector_rpc_paths_guards_and_images(app, http_client, router_pool, redis_client) -> None:
    hdr, device_id = await _register_user_and_device(http_client, app, email="wiki-tools@example.test")
    vault = (
        await http_client.post(
            "/wiki/vaults",
            json={"connector_id": device_id, "root": "/vault", "name": "Tools Wiki"},
            headers=hdr,
        )
    ).json()["vault"]
    other_vault = (
        await http_client.post(
            "/wiki/vaults",
            json={"connector_id": device_id, "root": "/vault-other", "name": "Other"},
            headers=hdr,
        )
    ).json()["vault"]
    fake = FakeWikiVault(
        "/vault",
        {
            "notes/A.md": "# A\nhello 知识管理\n".encode("utf-8"),
            "notes/B.md": b"# B\nother\n",
            "notes/img.png": b"\x89PNG\r\n\x1a\n" + b"\x00" * 8,
            "notes/empty.txt": b"",
            "notes/data.json": b'{"ok": true}',
            "notes/blob.bin": b"\x00\x01\x02\xff",
            "notes/.hidden.md": b"hidden",
            ".trash/20261218-000000/notes/Old.md": b"old",
        },
    )
    router_pool.rpc_handlers[device_id] = fake
    pat = (
        await http_client.post(
            "/mcp/wiki/pats",
            json={"name": "Tools", "scopes": ["wiki:read", "wiki:write"], "vault_ids": [vault["id"]]},
            headers=hdr,
        )
    ).json()
    token = pat["token"]
    call_id = 0

    async def tool(name: str, arguments: dict[str, Any]):
        nonlocal call_id
        call_id += 1
        res = await _wiki_mcp_call(
            http_client,
            token,
            {"jsonrpc": "2.0", "id": call_id, "method": "tools/call", "params": {"name": name, "arguments": arguments}},
        )
        assert res.status_code == 200
        return res.json()

    # wiki_read_note: stat + read, sha256 returned and guaranteed consistent.
    read = await tool("wiki_read_note", {"vault_id": vault["id"], "path": "notes/A.md"})
    payload = read["result"]["structuredContent"]
    assert payload["path"] == "notes/A.md"
    assert payload["content"] == "# A\nhello 知识管理\n"
    assert payload["sha256"] == hashlib.sha256("# A\nhello 知识管理\n".encode("utf-8")).hexdigest()
    assert payload["size"] == len("# A\nhello 知识管理\n".encode("utf-8"))
    methods = [m for m, _, _ in fake.calls]
    assert methods[:2] == ["fs_stat", "fs_read"]
    assert fake.calls[0][1]["include_sha256"] is True
    assert fake.calls[1][1]["max_bytes"] == 1_048_576
    assert fake.calls[1][2]["afield-caller"] == "mcp"
    assert fake.calls[1][2]["afield-via"] == "mcp"

    # Path guards: traversal and absolute paths never reach the connector.
    calls_before = len(fake.calls)
    for bad_path in ("../escape.md", "notes/../../escape.md", "/etc/passwd", "notes\\..\\..\\x.md"):
        bad = await tool("wiki_read_note", {"vault_id": vault["id"], "path": bad_path})
        assert bad["result"]["isError"] is True
        assert "vault" in bad["result"]["content"][0]["text"]
    assert len(fake.calls) == calls_before

    # Vault must be in this grant.
    not_granted = await tool("wiki_list_dir", {"vault_id": other_vault["id"]})
    assert not_granted["result"]["isError"] is True
    assert "vault_not_granted" in not_granted["result"]["content"][0]["text"]

    # wiki_write_note: base_hash required, stale maps to an error, success sends if_match.
    missing_hash = await tool("wiki_write_note", {"vault_id": vault["id"], "path": "notes/A.md", "content": "x"})
    assert missing_hash["result"]["isError"] is True
    assert "base_hash is required" in missing_hash["result"]["content"][0]["text"]
    stale = await tool(
        "wiki_write_note",
        {"vault_id": vault["id"], "path": "notes/A.md", "content": "new", "base_hash": "0" * 64},
    )
    assert stale["result"]["isError"] is True
    assert stale["result"]["content"][0]["text"].startswith("stale:")
    written = await tool(
        "wiki_write_note",
        {"vault_id": vault["id"], "path": "notes/A.md", "content": "updated\n", "base_hash": payload["sha256"]},
    )
    assert written["result"]["isError"] is False
    assert written["result"]["structuredContent"]["bytes_written"] == len(b"updated\n")
    assert fake.files["notes/A.md"] == b"updated\n"
    assert fake.calls[-1][1]["if_match"] == payload["sha256"]

    # wiki_append_note uses the read hash for its guarded write and adds a newline.
    current_hash = hashlib.sha256(b"updated\n").hexdigest()
    appended = await tool(
        "wiki_append_note",
        {"vault_id": vault["id"], "path": "notes/A.md", "content": "more", "base_hash": current_hash},
    )
    assert appended["result"]["isError"] is False
    assert fake.files["notes/A.md"] == b"updated\nmore"
    wrong_hash = await tool(
        "wiki_append_note",
        {"vault_id": vault["id"], "path": "notes/A.md", "content": "x", "base_hash": "f" * 64},
    )
    assert wrong_hash["result"]["isError"] is True
    assert wrong_hash["result"]["content"][0]["text"].startswith("stale:")

    # wiki_create_note uses create-only if_match "" and surfaces existing files.
    exists = await tool("wiki_create_note", {"vault_id": vault["id"], "path": "notes/B.md", "content": "nope"})
    assert exists["result"]["isError"] is True
    created = await tool("wiki_create_note", {"vault_id": vault["id"], "path": "notes/C.md", "content": "# C\n"})
    assert created["result"]["isError"] is False
    assert fake.files["notes/C.md"] == b"# C\n"
    assert fake.calls[-1][1]["if_match"] == ""

    # wiki_move
    moved = await tool("wiki_move", {"vault_id": vault["id"], "path": "notes/C.md", "destination": "notes/D.md"})
    assert moved["result"]["isError"] is False
    assert moved["result"]["structuredContent"]["path"] == "notes/D.md"
    assert moved["result"]["structuredContent"]["previous_path"] == "notes/C.md"
    assert "notes/D.md" in fake.files

    # wiki_trash + wiki_restore round-trip through .trash.
    trashed = await tool("wiki_trash", {"vault_id": vault["id"], "path": "notes/D.md"})
    trash_path = trashed["result"]["structuredContent"]["trash_path"]
    assert trash_path == ".trash/20261218-000000/notes/D.md"
    assert trash_path in fake.files
    not_trash = await tool(
        "wiki_restore",
        {"vault_id": vault["id"], "trash_path": "notes/A.md"},
    )
    assert not_trash["result"]["isError"] is True
    restored = await tool("wiki_restore", {"vault_id": vault["id"], "trash_path": trash_path})
    assert restored["result"]["isError"] is False
    assert restored["result"]["structuredContent"]["path"] == "notes/D.md"
    assert "notes/D.md" in fake.files

    # wiki_list_dir maps entries to vault-relative paths and paginates.
    listed = await tool("wiki_list_dir", {"vault_id": vault["id"]})
    entries = listed["result"]["structuredContent"]["entries"]
    assert listed["result"]["structuredContent"]["path"] == ""
    assert listed["result"]["structuredContent"]["total"] >= 1
    assert entries[0]["type"] == "directory"
    assert entries[0]["path"] == "notes"
    assert entries[0]["size"] is None
    assert all(not e["path"].startswith(".") for e in entries)
    nested = await tool("wiki_list_dir", {"vault_id": vault["id"], "path": "notes", "limit": 2, "offset": 1})
    nested_payload = nested["result"]["structuredContent"]
    assert nested_payload["path"] == "notes"
    assert len(nested_payload["entries"]) == 2
    assert nested_payload["truncated"] is True

    # wiki_search maps connector snake_case output to the AA camelCase tool shape.
    search = await tool(
        "wiki_search",
        {
            "vault_id": vault["id"],
            "query": "hello",
            "folder": "notes",
            "limit": 5,
            "offset": 1,
            "snippet_chars": 120,
            "mode": "any",
        },
    )
    search_payload = search["result"]["structuredContent"]
    assert search_payload["folder"] == "notes"
    assert search_payload["mode"] == "any"
    assert search_payload["indexedFiles"] == 2
    assert search_payload["results"][0] == {
        "path": "notes/A.md",
        "title": "A",
        "snippet": "hello <mark>知识管理</mark>",
        "score": -1.25,
        "modifiedMs": 1_700_000_000_000,
        "size": 5,
        "sha256": "a" * 64,
    }
    search_call = next(c for c in fake.calls if c[0] == "fs_search_content")
    assert search_call[1] == {
        "path": "/vault",
        "query": "hello",
        "folder": "notes",
        "limit": 5,
        "offset": 1,
        "snippet_chars": 120,
        "mode": "any",
    }
    escaped_folder = await tool(
        "wiki_search",
        {"vault_id": vault["id"], "query": "hello", "folder": "../outside"},
    )
    assert escaped_folder["result"]["isError"] is True

    # wiki_list_attachments excludes markdown, hidden and .trash entries.
    attachments = await tool("wiki_list_attachments", {"vault_id": vault["id"]})
    att_payload = attachments["result"]["structuredContent"]
    paths = [item["path"] for item in att_payload["attachments"]]
    assert "notes/img.png" in paths
    assert "notes/data.json" in paths
    assert not any(p.lower().endswith(".md") for p in paths)
    assert not any(p.startswith(".trash") or "/.hidden" in p for p in paths)
    assert att_payload["total"] == len(paths)
    att_folder = await tool(
        "wiki_list_attachments",
        {"vault_id": vault["id"], "folder": "notes", "limit": 1, "offset": 0},
    )
    assert att_folder["result"]["structuredContent"]["path"] == "notes"
    assert att_folder["result"]["structuredContent"]["truncated"] is True

    # wiki_read_attachment: images become MCP image content, text is text, binaries stay opaque.
    image = await tool("wiki_read_attachment", {"vault_id": vault["id"], "path": "notes/img.png"})
    content = image["result"]["content"]
    assert len(content) == 1
    assert content[0]["type"] == "image"
    assert content[0]["mimeType"] == "image/png"
    assert base64.b64decode(content[0]["data"]) == fake.files["notes/img.png"]
    assert "structuredContent" not in image["result"]
    text_att = await tool("wiki_read_attachment", {"vault_id": vault["id"], "path": "notes/data.json"})
    assert text_att["result"]["structuredContent"]["content"] == '{"ok": true}'
    binary = await tool("wiki_read_attachment", {"vault_id": vault["id"], "path": "notes/blob.bin"})
    assert binary["result"]["structuredContent"]["binary"] is True
    empty = await tool("wiki_read_attachment", {"vault_id": vault["id"], "path": "notes/empty.txt"})
    assert empty["result"]["structuredContent"]["size"] == 0
    assert empty["result"]["structuredContent"]["content"] == ""
    too_big = await tool(
        "wiki_read_attachment",
        {"vault_id": vault["id"], "path": "notes/img.png", "max_bytes": 4},
    )
    assert too_big["result"]["isError"] is True
    assert "maxBytes" in too_big["result"]["content"][0]["text"]

    # Offline device -> tool error, not a crash.
    await redis_client.delete(f"afield:v1:presence:{device_id}")
    offline = await tool("wiki_list_vaults", {})
    assert offline["result"]["isError"] is False  # listing vaults needs no device call
    offline_read = await tool("wiki_read_note", {"vault_id": vault["id"], "path": "notes/A.md"})
    assert offline_read["result"]["isError"] is True
    assert "offline" in offline_read["result"]["content"][0]["text"]

    # Audit rows never carry note content.
    audit = await http_client.get("/mcp/wiki/audit", headers=hdr)
    serialized = str(audit.json())
    assert "hello 知识管理" not in serialized
    assert any(e["tool"] == "wiki_read_attachment" and e["outcome"] == "ok" for e in audit.json()["entries"])
