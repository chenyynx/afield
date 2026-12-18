"""Wiki Anywhere MCP server: vault registry grants, 12 wiki tools and audit.

Every call authenticates an opaque wiki MCP token (``mcp_tokens``), resolves
one vault from the token's grant, keeps every path inside that vault, forwards
file operations to the connector's ``afield.v1.Device`` RPCs through the
owner tunnel, and appends one metadata-only audit row (never note content).
"""

from __future__ import annotations

import base64
import json
import mimetypes
import ntpath
import posixpath
import re
import time
from dataclasses import dataclass
from typing import Any

from loguru import logger
from meshcall import MeshCallError

from afield_control.core.auth import hash_secret_digest
from afield_control.core.errors import (
    DeviceOfflineError,
    ForbiddenError,
    NotFoundError,
    UnauthenticatedError,
    ValidationError,
)
from afield_control.core.models import (
    ALL_WIKI_SCOPES,
    PERSONA_READ_SCOPE,
    WIKI_ENDPOINT_PATH,
    WIKI_READ_SCOPE,
    WIKI_RESOURCE_KEY,
    WIKI_WRITE_SCOPE,
)
from afield_control.infra.db.repositories import ControlRepository, WikiVaultRow
from afield_control.infra.redis_store import RedisControlStore
from afield_control.infra.router_pool import DEVICE_SERVICE_NAME, RouterPoolPort

MCP_PROTOCOL_VERSION = "2025-06-18"
SUPPORTED_MCP_PROTOCOL_VERSIONS = frozenset({"2025-06-18", "2025-03-26", "2024-11-05"})

MAX_NOTE_BYTES = 1_048_576
MAX_WRITE_BYTES = 2 * 1024 * 1024
MAX_ATTACHMENT_BYTES = 10 * 1024 * 1024
FS_READ_CHUNK_BYTES = 5 * 1024 * 1024
MAX_SEARCH_LIMIT = 50
MAX_DIR_LIMIT = 200
DEFAULT_DIR_LIMIT = 100
DEFAULT_ATTACHMENTS_LIMIT = 100
MAX_ATTACHMENT_LIST_LIMIT = 200
MAX_WALK_FILES = 5_000

_WINDOWS_DRIVE_RE = re.compile(r"^[A-Za-z]:")

WIKI_MCP_INSTRUCTIONS = (
    "Wiki Anywhere exposes the user's markdown Wiki vaults through the Afield Connector. "
    "Call wiki_list_vaults first to see which vaults this connection may access. "
    "Search before reading when you do not know the exact path. Writes require the sha256 "
    "returned by wiki_read_note (base_hash) so a note changed by the user or another agent "
    "is never silently overwritten; a stale error means re-read and merge. Deletes go to "
    "the vault trash and can be restored."
)

WIKI_TOOLS_CATALOG: list[dict[str, Any]] = [
    {
        "name": "wiki_list_vaults",
        "description": "List the Wiki vaults this connection may access.",
        "required_scope": WIKI_READ_SCOPE,
        "annotations": {"readOnlyHint": True},
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "wiki_search",
        "description": "Full-text search a Wiki vault. Returns matching notes with snippets.",
        "required_scope": WIKI_READ_SCOPE,
        "annotations": {"readOnlyHint": True},
        "inputSchema": {
            "type": "object",
            "required": ["vault_id", "query"],
            "properties": {
                "vault_id": {"type": "string"},
                "query": {"type": "string"},
                "folder": {"type": "string", "description": "Optional vault-relative folder scope."},
                "limit": {"type": "integer", "minimum": 1, "maximum": MAX_SEARCH_LIMIT},
                "offset": {"type": "integer", "minimum": 0},
                "snippet_chars": {"type": "integer", "minimum": 40, "maximum": 300},
                "mode": {"type": "string", "enum": ["all", "any", "phrase"]},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "wiki_list_dir",
        "description": "List one folder inside a Wiki vault (folders and files, paginated).",
        "required_scope": WIKI_READ_SCOPE,
        "annotations": {"readOnlyHint": True},
        "inputSchema": {
            "type": "object",
            "required": ["vault_id"],
            "properties": {
                "vault_id": {"type": "string"},
                "path": {"type": "string", "description": "Vault-relative folder path (default root)."},
                "limit": {"type": "integer", "minimum": 1, "maximum": MAX_DIR_LIMIT},
                "offset": {"type": "integer", "minimum": 0},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "wiki_read_note",
        "description": "Read one Markdown note. Returns its text and the SHA-256 hash for writes.",
        "required_scope": WIKI_READ_SCOPE,
        "annotations": {"readOnlyHint": True},
        "inputSchema": {
            "type": "object",
            "required": ["vault_id", "path"],
            "properties": {
                "vault_id": {"type": "string"},
                "path": {"type": "string"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "wiki_write_note",
        "description": "Replace a note's content. base_hash must be the sha256 returned by wiki_read_note.",
        "required_scope": WIKI_WRITE_SCOPE,
        "annotations": {"readOnlyHint": False},
        "inputSchema": {
            "type": "object",
            "required": ["vault_id", "path", "content", "base_hash"],
            "properties": {
                "vault_id": {"type": "string"},
                "path": {"type": "string"},
                "content": {"type": "string"},
                "base_hash": {"type": "string"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "wiki_append_note",
        "description": "Append text to a note without rewriting the whole note.",
        "required_scope": WIKI_WRITE_SCOPE,
        "annotations": {"readOnlyHint": False},
        "inputSchema": {
            "type": "object",
            "required": ["vault_id", "path", "content"],
            "properties": {
                "vault_id": {"type": "string"},
                "path": {"type": "string"},
                "content": {"type": "string"},
                "base_hash": {"type": "string"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "wiki_create_note",
        "description": "Create a new note. Fails if the path already exists.",
        "required_scope": WIKI_WRITE_SCOPE,
        "annotations": {"readOnlyHint": False},
        "inputSchema": {
            "type": "object",
            "required": ["vault_id", "path"],
            "properties": {
                "vault_id": {"type": "string"},
                "path": {"type": "string"},
                "content": {"type": "string"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "wiki_move",
        "description": "Move or rename a file or folder inside the vault.",
        "required_scope": WIKI_WRITE_SCOPE,
        "annotations": {"readOnlyHint": False},
        "inputSchema": {
            "type": "object",
            "required": ["vault_id", "path", "destination"],
            "properties": {
                "vault_id": {"type": "string"},
                "path": {"type": "string"},
                "destination": {"type": "string"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "wiki_trash",
        "description": "Move a file or folder to the vault trash (recoverable).",
        "required_scope": WIKI_WRITE_SCOPE,
        "annotations": {"readOnlyHint": False},
        "inputSchema": {
            "type": "object",
            "required": ["vault_id", "path"],
            "properties": {
                "vault_id": {"type": "string"},
                "path": {"type": "string"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "wiki_restore",
        "description": "Restore an item from the vault trash.",
        "required_scope": WIKI_WRITE_SCOPE,
        "annotations": {"readOnlyHint": False},
        "inputSchema": {
            "type": "object",
            "required": ["vault_id", "trash_path"],
            "properties": {
                "vault_id": {"type": "string"},
                "trash_path": {"type": "string"},
                "destination": {"type": "string"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "wiki_list_attachments",
        "description": "List non-Markdown attachments in a vault folder.",
        "required_scope": WIKI_READ_SCOPE,
        "annotations": {"readOnlyHint": True},
        "inputSchema": {
            "type": "object",
            "required": ["vault_id"],
            "properties": {
                "vault_id": {"type": "string"},
                "folder": {"type": "string"},
                "limit": {"type": "integer", "minimum": 1, "maximum": MAX_ATTACHMENT_LIST_LIMIT},
                "offset": {"type": "integer", "minimum": 0},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "wiki_read_attachment",
        "description": "Read an attachment. Images are returned as image content; text as text.",
        "required_scope": WIKI_READ_SCOPE,
        "annotations": {"readOnlyHint": True},
        "inputSchema": {
            "type": "object",
            "required": ["vault_id", "path"],
            "properties": {
                "vault_id": {"type": "string"},
                "path": {"type": "string"},
                "max_bytes": {"type": "integer", "minimum": 1, "maximum": MAX_ATTACHMENT_BYTES},
            },
            "additionalProperties": False,
        },
    },
]


@dataclass(frozen=True)
class WikiPrincipal:
    user_id: str
    client_id: str
    client_name: str
    grant_id: str
    token_id: str
    scopes: tuple[str, ...]
    vault_ids: tuple[str, ...]


def _clamp_int(raw: Any, fallback: int, lo: int, hi: int) -> int:
    if isinstance(raw, bool) or not isinstance(raw, int):
        return fallback
    return max(lo, min(raw, hi))


def _looks_windows(root: str) -> bool:
    return bool(_WINDOWS_DRIVE_RE.match(root)) or root.startswith(("\\\\", "//")) or (
        "\\" in root and not root.startswith("/")
    )


def _vault_path(root: str, relative: str | None) -> str:
    """Resolve a client-supplied path and prove it stays inside the vault."""
    raw = (relative or "").replace("\\", "/").strip()
    if not raw or raw == ".":
        parts: list[str] = []
    else:
        if raw.startswith(("/", "~")) or _WINDOWS_DRIVE_RE.match(raw):
            raise ValidationError("path must be relative to the vault")
        parts = [part for part in raw.split("/") if part not in ("", ".")]
        if any(part == ".." for part in parts):
            raise ValidationError("path must stay inside the vault")
    if _looks_windows(root):
        norm = ntpath.normpath(root)
        joined = ntpath.join(norm, *parts) if parts else norm
        prefix = norm.rstrip("\\/") + "\\"
        if joined.lower() != norm.lower() and not joined.lower().startswith(prefix.lower()):
            raise ValidationError("path must stay inside the vault")
        return joined
    norm = posixpath.normpath(root)
    joined = posixpath.join(norm, *parts) if parts else norm
    prefix = norm.rstrip("/") + "/"
    if joined != norm and not joined.startswith(prefix):
        raise ValidationError("path must stay inside the vault")
    return joined


def _relative_path(root: str, absolute: str) -> str:
    if _looks_windows(root):
        return ntpath.relpath(absolute, root).replace("\\", "/")
    return posixpath.relpath(absolute, root)


def _is_root(root: str, target: str) -> bool:
    if _looks_windows(root):
        return ntpath.normcase(ntpath.normpath(root)) == ntpath.normcase(ntpath.normpath(target))
    return posixpath.normpath(root) == posixpath.normpath(target)


class WikiMcpService:
    """Authenticates wiki MCP tokens and dispatches the 12 Wiki Anywhere tools."""

    def __init__(
        self,
        *,
        repo: ControlRepository,
        redis_store: RedisControlStore,
        router_pool: RouterPoolPort,
    ) -> None:
        self._repo = repo
        self._redis = redis_store
        self._routers = router_pool
        self._last_touch: dict[str, float] = {}

    # ------------------------------------------------------------------
    # Resource metadata & token authentication
    # ------------------------------------------------------------------

    def protected_resource_metadata(self, issuer: str) -> dict[str, Any]:
        base = issuer.rstrip("/")
        return {
            "resource": f"{base}{WIKI_ENDPOINT_PATH}",
            "authorization_servers": [base],
            "scopes_supported": list(ALL_WIKI_SCOPES),
            "bearer_methods_supported": ["header"],
        }

    async def authenticate_token(self, raw_token: str) -> WikiPrincipal:
        token = await self._repo.get_mcp_token_by_access_hash(hash_secret_digest(raw_token))
        now = int(time.time())
        if token is None or token.revoked_at is not None or token.expires_at < now:
            raise UnauthenticatedError("invalid, expired, or revoked wiki MCP token")
        if token.resource_key != WIKI_RESOURCE_KEY:
            raise UnauthenticatedError("token is not valid for /mcp/wiki")
        grant = await self._repo.get_mcp_grant(token.grant_id)
        if grant is None or grant.revoked_at is not None or grant.resource_key != WIKI_RESOURCE_KEY:
            raise UnauthenticatedError("wiki MCP grant is revoked")
        owner = await self._repo.get_user_by_id(grant.user_id)
        if owner is None or owner.disabled:
            raise UnauthenticatedError("account is unavailable")
        await self._touch(token.id)
        return WikiPrincipal(
            user_id=grant.user_id,
            client_id=grant.client_id,
            client_name=grant.client_name,
            grant_id=grant.id,
            token_id=token.id,
            scopes=tuple(grant.scopes),
            vault_ids=tuple(grant.vault_ids),
        )

    async def _touch(self, token_id: str) -> None:
        now = time.monotonic()
        last = self._last_touch.get(token_id, 0.0)
        if now - last < 60:
            return
        if len(self._last_touch) > 10_000:
            self._last_touch.clear()
        self._last_touch[token_id] = now
        try:
            await self._repo.touch_mcp_token(token_id)
        except Exception:  # noqa: BLE001 - last-used is best effort
            pass

    # ------------------------------------------------------------------
    # MCP Streamable HTTP JSON-RPC
    # ------------------------------------------------------------------

    async def handle_jsonrpc(
        self,
        *,
        principal: WikiPrincipal,
        request: dict[str, Any],
        ip: str | None = None,
    ) -> dict[str, Any] | None:
        req_id = request.get("id")
        method = request.get("method")
        params = request.get("params") or {}

        if method == "notifications/initialized":
            return None
        if method == "ping":
            return _rpc_result(req_id, {})
        if method == "initialize":
            requested_ver = params.get("protocolVersion")
            negotiated_ver = (
                requested_ver
                if isinstance(requested_ver, str) and requested_ver in SUPPORTED_MCP_PROTOCOL_VERSIONS
                else MCP_PROTOCOL_VERSION
            )
            return _rpc_result(
                req_id,
                {
                    "protocolVersion": negotiated_ver,
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": "afield-wiki", "version": "0.1.0"},
                    "instructions": WIKI_MCP_INSTRUCTIONS,
                },
            )
        if method == "tools/list":
            tools = [
                {
                    "name": t["name"],
                    "description": t["description"],
                    "annotations": t["annotations"],
                    "inputSchema": t["inputSchema"],
                }
                for t in WIKI_TOOLS_CATALOG
                if t["required_scope"] in principal.scopes
            ]
            return _rpc_result(req_id, {"tools": tools})
        if method == "tools/call":
            tool_name = str(params.get("name") or "")
            arguments = params.get("arguments") or {}
            if not isinstance(arguments, dict):
                return _rpc_error(req_id, -32602, "arguments must be an object")
            try:
                payload = await self.call_tool(
                    principal=principal,
                    tool_name=tool_name,
                    arguments=arguments,
                    ip=ip,
                )
            except (ForbiddenError, UnauthenticatedError) as exc:
                return _rpc_error(req_id, -32003, exc.message)
            except (NotFoundError, ValidationError, DeviceOfflineError) as exc:
                return _rpc_result(
                    req_id,
                    {"content": [{"type": "text", "text": exc.message}], "isError": True},
                )
            except Exception as exc:  # noqa: BLE001
                return _rpc_result(
                    req_id,
                    {"content": [{"type": "text", "text": str(exc)}], "isError": True},
                )
            if isinstance(payload, dict) and isinstance(payload.get("__mcp_content__"), list):
                return _rpc_result(
                    req_id,
                    {"content": payload["__mcp_content__"], "isError": False},
                )
            return _rpc_result(
                req_id,
                {
                    "content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False)}],
                    "structuredContent": payload,
                    "isError": False,
                },
            )
        return _rpc_error(req_id, -32601, f"method not found: {method}")

    async def call_tool(
        self,
        *,
        principal: WikiPrincipal,
        tool_name: str,
        arguments: dict[str, Any],
        ip: str | None = None,
    ) -> dict[str, Any]:
        started = time.monotonic()
        outcome = "ok"
        try:
            return await self._execute_tool(
                principal=principal,
                tool_name=tool_name,
                arguments=arguments,
            )
        except Exception as exc:
            outcome = f"error:{type(exc).__name__}"
            raise
        finally:
            latency_ms = int((time.monotonic() - started) * 1000)
            vault_id = arguments.get("vault_id")
            path_value: str | None = None
            for key in ("path", "destination", "trash_path"):
                raw = arguments.get(key)
                if isinstance(raw, str) and raw:
                    path_value = raw
                    break
            try:
                await self._repo.record_mcp_audit(
                    user_id=principal.user_id,
                    client_id=principal.client_id,
                    resource_key=WIKI_RESOURCE_KEY,
                    vault_id=vault_id if isinstance(vault_id, str) else None,
                    tool=tool_name,
                    path=path_value,
                    outcome=outcome,
                    latency_ms=latency_ms,
                    ip=ip,
                )
            except Exception:  # noqa: BLE001 - auditing must not fail the call
                logger.exception("failed to append wiki MCP audit tool={}", tool_name)

    # ------------------------------------------------------------------
    # Tool implementations
    # ------------------------------------------------------------------

    async def _execute_tool(
        self,
        *,
        principal: WikiPrincipal,
        tool_name: str,
        arguments: dict[str, Any],
    ) -> dict[str, Any]:
        tool_spec = next((t for t in WIKI_TOOLS_CATALOG if t["name"] == tool_name), None)
        if tool_spec is None:
            raise NotFoundError(f"unknown MCP tool: {tool_name}")
        required_scope = tool_spec["required_scope"]
        if required_scope not in principal.scopes:
            raise ForbiddenError(f"MCP grant lacks required scope '{required_scope}'")

        if tool_name == "wiki_list_vaults":
            vaults: list[dict[str, Any]] = []
            for vault_id in principal.vault_ids:
                vault = await self._repo.get_wiki_vault(principal.user_id, vault_id)
                if vault is None:
                    continue
                if vault.sensitive and PERSONA_READ_SCOPE not in principal.scopes:
                    continue
                vaults.append(
                    {
                        "id": vault.id,
                        "name": vault.name,
                        "sensitive": vault.sensitive,
                        "last_seen_at": vault.last_seen_at,
                    }
                )
            return {"vaults": vaults}

        vault_id = str(arguments.get("vault_id") or "")
        if not vault_id:
            raise ValidationError("vault_id is required")
        if tool_name == "wiki_search":
            vault = await self._vault(principal, vault_id)
            return await self._wiki_search(principal, vault, arguments)
        if tool_name == "wiki_list_dir":
            vault = await self._vault(principal, vault_id)
            return await self._wiki_list_dir(principal, vault, arguments)
        if tool_name == "wiki_read_note":
            vault = await self._vault(principal, vault_id)
            return await self._wiki_read_note(principal, vault, arguments)
        if tool_name == "wiki_write_note":
            vault = await self._vault(principal, vault_id)
            return await self._wiki_write_note(principal, vault, arguments)
        if tool_name == "wiki_append_note":
            vault = await self._vault(principal, vault_id)
            return await self._wiki_append_note(principal, vault, arguments)
        if tool_name == "wiki_create_note":
            vault = await self._vault(principal, vault_id)
            return await self._wiki_create_note(principal, vault, arguments)
        if tool_name == "wiki_move":
            vault = await self._vault(principal, vault_id)
            return await self._wiki_move(principal, vault, arguments)
        if tool_name == "wiki_trash":
            vault = await self._vault(principal, vault_id)
            return await self._wiki_trash(principal, vault, arguments)
        if tool_name == "wiki_restore":
            vault = await self._vault(principal, vault_id)
            return await self._wiki_restore(principal, vault, arguments)
        if tool_name == "wiki_list_attachments":
            vault = await self._vault(principal, vault_id)
            return await self._wiki_list_attachments(principal, vault, arguments)
        if tool_name == "wiki_read_attachment":
            vault = await self._vault(principal, vault_id)
            return await self._wiki_read_attachment(principal, vault, arguments)
        raise NotFoundError(f"unknown MCP tool: {tool_name}")

    async def _vault(self, principal: WikiPrincipal, vault_id: str) -> WikiVaultRow:
        if vault_id not in principal.vault_ids:
            raise ValidationError("vault_not_granted: this client is not authorized for that vault")
        vault = await self._repo.get_wiki_vault(principal.user_id, vault_id)
        if vault is None:
            raise NotFoundError("vault_not_found")
        if vault.sensitive and PERSONA_READ_SCOPE not in principal.scopes:
            raise ValidationError("persona_read_required: this vault is marked sensitive")
        return vault

    async def _call_fs(
        self,
        principal: WikiPrincipal,
        vault: WikiVaultRow,
        method: str,
        payload: dict[str, Any],
        *,
        timeout: float = 30.0,
    ) -> dict[str, Any]:
        dev = await self._repo.get_device(vault.connector_id)
        if dev is None or dev.user_id != vault.user_id:
            raise NotFoundError("vault_not_found: the vault's device is not available")
        presence = await self._redis.get_presence(dev.id)
        effective_mode = presence.mode_hint if presence is not None else dev.mode_hint
        if effective_mode == "encrypted":
            raise ForbiddenError("encrypted devices cannot be accessed through MCP")
        if presence is None:
            raise DeviceOfflineError(f"device {dev.id} is offline")
        try:
            result = await self._routers.call_device_rpc(
                device_id=dev.id,
                service=DEVICE_SERVICE_NAME,
                method=method,
                payload=payload,
                on_behalf_of=f"user:{vault.user_id}",
                via="mcp",
                mcp_client=principal.client_name,
                timeout=timeout,
            )
        except MeshCallError as exc:
            details = exc.details if isinstance(exc.details, dict) else {}
            reason = details.get("reason")
            message = exc.message
            if isinstance(reason, str) and reason and reason not in message:
                message = f"{reason}: {message}"
            if exc.code in ("permission_denied", "unauthenticated"):
                raise ForbiddenError(message) from exc
            raise ValidationError(message) from exc
        return result if isinstance(result, dict) else {}

    async def _read_note(
        self,
        principal: WikiPrincipal,
        vault: WikiVaultRow,
        target: str,
        *,
        max_bytes: int,
    ) -> tuple[str, str, int]:
        # Stat + read in sequence; if the file moved between them, retry once.
        last_error = "note changed while reading; retry"
        for _ in range(2):
            stat = await self._call_fs(
                principal,
                vault,
                "fs_stat",
                {"file_path": target, "include_sha256": True},
            )
            if not stat.get("is_file"):
                raise ValidationError("note is not a regular file")
            size = int(stat.get("size_bytes") or 0)
            if size > max_bytes:
                raise ValidationError("note is larger than the allowed read size")
            read = await self._call_fs(
                principal,
                vault,
                "fs_read",
                {"file_path": target, "max_bytes": max_bytes, "offset_bytes": 0},
            )
            if (
                stat.get("mtime") != read.get("mtime")
                or size != int(read.get("size_bytes") or 0)
                or int(read.get("bytes_read") or 0) != size
            ):
                last_error = "note changed while reading; retry"
                continue
            if read.get("truncated") or read.get("encoding") != "utf8":
                raise ValidationError("note is too large or is not UTF-8 text")
            sha = stat.get("sha256")
            if not isinstance(sha, str) or len(sha) != 64:
                raise ValidationError("could not hash note")
            return str(read.get("content") or ""), sha, size
        raise ValidationError(last_error)

    async def _wiki_search(
        self,
        principal: WikiPrincipal,
        vault: WikiVaultRow,
        arguments: dict[str, Any],
    ) -> dict[str, Any]:
        query = arguments.get("query")
        if not isinstance(query, str) or not query.strip():
            raise ValidationError("query is required")
        folder_raw = arguments.get("folder") or ""
        if not isinstance(folder_raw, str):
            raise ValidationError("folder must be a string")
        folder = ""
        if folder_raw.strip():
            folder_path = _vault_path(vault.root, folder_raw)
            folder_value = _relative_path(vault.root, folder_path)
            folder = "" if folder_value == "." else folder_value
        limit = _clamp_int(arguments.get("limit"), 20, 1, MAX_SEARCH_LIMIT)
        offset = _clamp_int(arguments.get("offset"), 0, 0, 1_000_000)
        snippet_chars = _clamp_int(arguments.get("snippet_chars"), 200, 40, 300)
        mode = arguments.get("mode") if arguments.get("mode") in ("all", "any", "phrase") else "all"
        result = await self._call_fs(
            principal,
            vault,
            "fs_search_content",
            {
                "path": vault.root,
                "query": query,
                "folder": folder,
                "limit": limit,
                "offset": offset,
                "snippet_chars": snippet_chars,
                "mode": mode,
            },
        )
        results = [
            {
                "path": item.get("path"),
                "title": item.get("title"),
                "snippet": item.get("snippet"),
                "score": item.get("score"),
                "modifiedMs": item.get("modified_ms"),
                "size": item.get("size_bytes"),
                "sha256": item.get("sha256"),
            }
            for item in result.get("results", [])
            if isinstance(item, dict)
        ]
        return {
            "query": query,
            "mode": mode,
            "folder": folder,
            "results": results,
            "total": int(result.get("total") or 0),
            "truncated": bool(result.get("truncated")),
            "indexedFiles": int(result.get("indexed_files") or 0),
        }

    async def _wiki_list_dir(
        self,
        principal: WikiPrincipal,
        vault: WikiVaultRow,
        arguments: dict[str, Any],
    ) -> dict[str, Any]:
        raw_path = arguments.get("path") or ""
        if not isinstance(raw_path, str):
            raise ValidationError("path must be a string")
        limit = _clamp_int(arguments.get("limit"), DEFAULT_DIR_LIMIT, 1, MAX_DIR_LIMIT)
        offset = _clamp_int(arguments.get("offset"), 0, 0, 1_000_000)
        target = _vault_path(vault.root, raw_path)
        result = await self._call_fs(
            principal,
            vault,
            "fs_list",
            {"dir_path": target, "show_hidden": False},
        )
        entries: list[dict[str, Any]] = []
        target_rel = "" if _is_root(vault.root, target) else _relative_path(vault.root, target)
        for entry in result.get("entries", []):
            if not isinstance(entry, dict):
                continue
            # Build the vault-relative path from the entry name, not the
            # connector's absolute path (a root like `~/wiki` is expanded
            # only on the device).
            name = str(entry.get("name") or "")
            if not name:
                continue
            relative = f"{target_rel}/{name}" if target_rel else name
            if relative.startswith(".trash") or "/.trash/" in relative:
                continue
            if any(part.startswith(".") for part in relative.split("/")):
                continue
            if entry.get("is_dir"):
                entry_type = "directory"
            elif entry.get("kind") == "file":
                entry_type = "file"
            else:
                entry_type = "other"
            entries.append(
                {
                    "name": entry.get("name"),
                    "path": relative,
                    "type": entry_type,
                    "size": entry.get("size_bytes") if entry_type == "file" else None,
                }
            )
        page = entries[offset : offset + limit]
        rel_target = "" if _is_root(vault.root, target) else _relative_path(vault.root, target)
        return {
            "path": rel_target,
            "entries": page,
            "total": len(entries),
            "truncated": offset + limit < len(entries),
        }

    async def _wiki_read_note(
        self,
        principal: WikiPrincipal,
        vault: WikiVaultRow,
        arguments: dict[str, Any],
    ) -> dict[str, Any]:
        raw_path = arguments.get("path")
        if not isinstance(raw_path, str) or not raw_path.strip():
            raise ValidationError("path is required")
        target = _vault_path(vault.root, raw_path)
        content, sha, size = await self._read_note(
            principal, vault, target, max_bytes=MAX_NOTE_BYTES
        )
        return {
            "path": _relative_path(vault.root, target),
            "content": content,
            "sha256": sha,
            "size": size,
        }

    def _checked_content(self, arguments: dict[str, Any], *, required: bool) -> str:
        content = arguments.get("content")
        if content is None and not required:
            return ""
        if not isinstance(content, str):
            raise ValidationError("content must be a string")
        if len(content.encode("utf-8")) > MAX_WRITE_BYTES:
            raise ValidationError("content is larger than 2 MB")
        return content

    async def _wiki_write_note(
        self,
        principal: WikiPrincipal,
        vault: WikiVaultRow,
        arguments: dict[str, Any],
    ) -> dict[str, Any]:
        raw_path = arguments.get("path")
        if not isinstance(raw_path, str) or not raw_path.strip():
            raise ValidationError("path is required")
        base_hash = arguments.get("base_hash")
        if not isinstance(base_hash, str) or not base_hash:
            raise ValidationError("base_hash is required: call wiki_read_note first")
        content = self._checked_content(arguments, required=True)
        target = _vault_path(vault.root, raw_path)
        result = await self._call_fs(
            principal,
            vault,
            "fs_write",
            {
                "file_path": target,
                "content": content,
                "encoding": "utf8",
                "if_match": base_hash,
            },
        )
        return {
            "path": _relative_path(vault.root, target),
            "sha256": result.get("sha256"),
            "bytes_written": result.get("size_bytes"),
        }

    async def _wiki_append_note(
        self,
        principal: WikiPrincipal,
        vault: WikiVaultRow,
        arguments: dict[str, Any],
    ) -> dict[str, Any]:
        raw_path = arguments.get("path")
        if not isinstance(raw_path, str) or not raw_path.strip():
            raise ValidationError("path is required")
        content = self._checked_content(arguments, required=True)
        base_hash = arguments.get("base_hash")
        if base_hash is not None and not isinstance(base_hash, str):
            raise ValidationError("base_hash must be a string")
        target = _vault_path(vault.root, raw_path)
        existing, current_hash, _ = await self._read_note(
            principal, vault, target, max_bytes=MAX_WRITE_BYTES
        )
        if base_hash and base_hash != current_hash:
            raise ValidationError(
                f"stale: note changed on disk (current sha256={current_hash})"
            )
        separator = "" if existing.endswith("\n") or not existing else "\n"
        updated = f"{existing}{separator}{content}"
        result = await self._call_fs(
            principal,
            vault,
            "fs_write",
            {
                "file_path": target,
                "content": updated,
                "encoding": "utf8",
                "if_match": current_hash,
            },
        )
        return {
            "path": _relative_path(vault.root, target),
            "sha256": result.get("sha256"),
            "bytes_written": result.get("size_bytes"),
        }

    async def _wiki_create_note(
        self,
        principal: WikiPrincipal,
        vault: WikiVaultRow,
        arguments: dict[str, Any],
    ) -> dict[str, Any]:
        raw_path = arguments.get("path")
        if not isinstance(raw_path, str) or not raw_path.strip():
            raise ValidationError("path is required")
        content = self._checked_content(arguments, required=False)
        target = _vault_path(vault.root, raw_path)
        result = await self._call_fs(
            principal,
            vault,
            "fs_write",
            {
                "file_path": target,
                "content": content,
                "encoding": "utf8",
                "if_match": "",
            },
        )
        return {
            "path": _relative_path(vault.root, target),
            "sha256": result.get("sha256"),
            "bytes_written": result.get("size_bytes"),
        }

    async def _wiki_move(
        self,
        principal: WikiPrincipal,
        vault: WikiVaultRow,
        arguments: dict[str, Any],
    ) -> dict[str, Any]:
        raw_path = arguments.get("path")
        raw_destination = arguments.get("destination")
        if not isinstance(raw_path, str) or not raw_path.strip():
            raise ValidationError("path is required")
        if not isinstance(raw_destination, str) or not raw_destination.strip():
            raise ValidationError("destination is required")
        source = _vault_path(vault.root, raw_path)
        target = _vault_path(vault.root, raw_destination)
        result = await self._call_fs(
            principal,
            vault,
            "fs_move",
            {"path": source, "destination": target},
        )
        return {
            "path": _relative_path(vault.root, target),
            "previous_path": _relative_path(vault.root, source),
            "result": result,
        }

    async def _wiki_trash(
        self,
        principal: WikiPrincipal,
        vault: WikiVaultRow,
        arguments: dict[str, Any],
    ) -> dict[str, Any]:
        raw_path = arguments.get("path")
        if not isinstance(raw_path, str) or not raw_path.strip():
            raise ValidationError("path is required")
        target = _vault_path(vault.root, raw_path)
        result = await self._call_fs(
            principal,
            vault,
            "fs_trash",
            {"root": vault.root, "path": target},
        )
        batch = result.get("batch")
        original = result.get("relative_path")
        trash_path: str | None = None
        if isinstance(batch, str) and batch and isinstance(original, str) and original:
            trash_path = f".trash/{batch}/{original}"
        else:
            trashed = result.get("path")
            if isinstance(trashed, str) and trashed:
                trash_path = _relative_path(vault.root, trashed)
        return {
            "path": _relative_path(vault.root, target),
            "trash_path": trash_path,
        }

    async def _wiki_restore(
        self,
        principal: WikiPrincipal,
        vault: WikiVaultRow,
        arguments: dict[str, Any],
    ) -> dict[str, Any]:
        raw_trash_path = arguments.get("trash_path")
        if not isinstance(raw_trash_path, str) or not raw_trash_path.strip():
            raise ValidationError("trash_path is required")
        source = _vault_path(vault.root, raw_trash_path)
        if not _relative_path(vault.root, source).startswith(".trash/"):
            raise ValidationError("trash_path must point inside .trash")
        raw_destination = arguments.get("destination")
        if raw_destination is not None and not isinstance(raw_destination, str):
            raise ValidationError("destination must be a string")
        destination = raw_destination if isinstance(raw_destination, str) and raw_destination.strip() else _trash_original_path(raw_trash_path)
        target = _vault_path(vault.root, destination)
        result = await self._call_fs(
            principal,
            vault,
            "fs_move",
            {"path": source, "destination": target},
        )
        return {
            "path": _relative_path(vault.root, target),
            "previous_path": _relative_path(vault.root, source),
            "result": result,
        }

    async def _wiki_list_attachments(
        self,
        principal: WikiPrincipal,
        vault: WikiVaultRow,
        arguments: dict[str, Any],
    ) -> dict[str, Any]:
        raw_folder = arguments.get("folder") or ""
        if not isinstance(raw_folder, str):
            raise ValidationError("folder must be a string")
        limit = _clamp_int(
            arguments.get("limit"), DEFAULT_ATTACHMENTS_LIMIT, 1, MAX_ATTACHMENT_LIST_LIMIT
        )
        offset = _clamp_int(arguments.get("offset"), 0, 0, 1_000_000)
        target = _vault_path(vault.root, raw_folder)
        folder_rel = "" if _is_root(vault.root, target) else _relative_path(vault.root, target)
        result = await self._call_fs(
            principal,
            vault,
            "fs_walk",
            {"path": target, "max_files": MAX_WALK_FILES},
        )
        items: list[dict[str, Any]] = []
        for file in result.get("files", []):
            if not isinstance(file, dict):
                continue
            rel_in_target = str(file.get("relative_path") or "")
            if not rel_in_target:
                continue
            full_rel = f"{folder_rel}/{rel_in_target}" if folder_rel else rel_in_target
            if full_rel.lower().endswith(".md"):
                continue
            if full_rel.startswith(".trash") or "/.trash/" in full_rel:
                continue
            if any(part.startswith(".") for part in full_rel.split("/")):
                continue
            items.append(
                {
                    "path": full_rel,
                    "name": file.get("name"),
                    "size": file.get("size_bytes"),
                    "modified_ms": file.get("modified_ms"),
                }
            )
        page = items[offset : offset + limit]
        return {
            "path": folder_rel,
            "attachments": page,
            "total": len(items),
            "truncated": offset + limit < len(items),
        }

    async def _wiki_read_attachment(
        self,
        principal: WikiPrincipal,
        vault: WikiVaultRow,
        arguments: dict[str, Any],
    ) -> dict[str, Any]:
        raw_path = arguments.get("path")
        if not isinstance(raw_path, str) or not raw_path.strip():
            raise ValidationError("path is required")
        max_bytes = _clamp_int(
            arguments.get("max_bytes"), MAX_ATTACHMENT_BYTES, 1, MAX_ATTACHMENT_BYTES
        )
        target = _vault_path(vault.root, raw_path)
        stat = await self._call_fs(
            principal,
            vault,
            "fs_stat",
            {"file_path": target, "include_sha256": False},
        )
        if not stat.get("is_file"):
            raise ValidationError("attachment is not a regular file")
        size = int(stat.get("size_bytes") or 0)
        if size > max_bytes:
            raise ValidationError(f"file exceeds maxBytes ({size} > {max_bytes})")
        chunks: list[bytes] = []
        offset = 0
        while True:
            if size == 0:
                request_bytes = 1
            else:
                request_bytes = min(FS_READ_CHUNK_BYTES, size - offset)
            read = await self._call_fs(
                principal,
                vault,
                "fs_read",
                {
                    "file_path": target,
                    "max_bytes": max(1, request_bytes),
                    "offset_bytes": offset,
                },
                timeout=60.0,
            )
            if read.get("encoding") == "utf8":
                raw = str(read.get("content") or "").encode("utf-8")
            else:
                try:
                    raw = base64.b64decode(str(read.get("content") or ""), validate=True)
                except Exception as exc:  # noqa: BLE001
                    raise ValidationError("connector returned invalid base64 data") from exc
            chunks.append(raw)
            offset += len(raw)
            if read.get("eof") or not raw or offset >= size:
                break
        data = b"".join(chunks)
        media_type = mimetypes.guess_type(target)[0] or "application/octet-stream"
        rel = _relative_path(vault.root, target)
        if media_type.startswith("image/"):
            return {
                "__mcp_content__": [
                    {
                        "type": "image",
                        "data": base64.b64encode(data).decode("ascii"),
                        "mimeType": media_type,
                    }
                ]
            }
        if media_type.startswith("text/") or media_type in (
            "application/json",
            "application/xml",
        ):
            text = data.decode("utf-8", errors="replace")
            return {"path": rel, "media_type": media_type, "size": size, "content": text}
        return {
            "path": rel,
            "media_type": media_type,
            "size": size,
            "binary": True,
            "note": "binary attachment; use the Afield app to download it",
        }


def _trash_original_path(trash_path: str) -> str:
    parts = [part for part in trash_path.replace("\\", "/").split("/") if part]
    if len(parts) >= 3 and parts[0] == ".trash":
        return "/".join(parts[2:])
    return parts[-1] if parts else "restored"


def _rpc_result(req_id: Any, result: dict[str, Any]) -> dict[str, Any]:
    return {"jsonrpc": "2.0", "id": req_id, "result": result}


def _rpc_error(req_id: Any, code: int, message: str) -> dict[str, Any]:
    return {"jsonrpc": "2.0", "id": req_id, "error": {"code": code, "message": message}}
