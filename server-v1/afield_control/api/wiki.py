from __future__ import annotations

import time
from typing import Annotated, Any

from fastapi import APIRouter, Depends, Request
from pydantic import BaseModel, Field

from afield_control.api.deps import require_full_user
from afield_control.core.auth import generate_opaque_token, hash_secret_digest
from afield_control.core.errors import NotFoundError, ValidationError
from afield_control.core.models import (
    ALL_WIKI_SCOPES,
    PERSONA_READ_SCOPE,
    WIKI_READ_SCOPE,
    WIKI_RESOURCE_KEY,
    OkResponse,
    UserView,
)
from afield_control.infra.db.repositories import ControlRepository, WikiVaultRow

router = APIRouter(tags=["wiki"])


class WikiVaultUpsertRequest(BaseModel):
    connector_id: str = Field(min_length=1)
    root: str = Field(min_length=1)
    name: str = ""
    sensitive: bool = False


class WikiVaultSensitiveRequest(BaseModel):
    sensitive: bool


class WikiPatCreateRequest(BaseModel):
    name: str = Field(default="", max_length=128)
    scopes: list[str] = Field(default_factory=lambda: [WIKI_READ_SCOPE])
    vault_ids: list[str] = Field(default_factory=list)
    expires_in_days: int = Field(default=30, ge=1, le=365)


def _vault_view(vault: WikiVaultRow) -> dict[str, Any]:
    return {
        "id": vault.id,
        "connector_id": vault.connector_id,
        "root": vault.root,
        "name": vault.name,
        "sensitive": vault.sensitive,
        "created_at": vault.created_at,
        "updated_at": vault.updated_at,
        "last_seen_at": vault.last_seen_at,
    }


def _repo(request: Request) -> ControlRepository:
    return request.app.state.repo


@router.get("/wiki/vaults")
async def list_wiki_vaults(
    user: Annotated[UserView, Depends(require_full_user)],
    request: Request,
) -> dict[str, Any]:
    vaults = await _repo(request).list_wiki_vaults(user.id)
    return {"vaults": [_vault_view(v) for v in vaults]}


@router.post("/wiki/vaults")
async def upsert_wiki_vault(
    payload: WikiVaultUpsertRequest,
    user: Annotated[UserView, Depends(require_full_user)],
    request: Request,
) -> dict[str, Any]:
    repo = _repo(request)
    device = await repo.get_device(payload.connector_id)
    if device is None or device.user_id != user.id:
        raise NotFoundError("device not found")
    root = payload.root.strip()
    if not root:
        raise ValidationError("root is required")
    vault = await repo.upsert_wiki_vault(
        user_id=user.id,
        connector_id=payload.connector_id,
        root=root,
        name=payload.name,
        sensitive=payload.sensitive,
    )
    return {"vault": _vault_view(vault)}


@router.patch("/wiki/vaults/{vault_id}")
async def update_wiki_vault(
    vault_id: str,
    payload: WikiVaultSensitiveRequest,
    user: Annotated[UserView, Depends(require_full_user)],
    request: Request,
) -> dict[str, Any]:
    vault = await _repo(request).set_wiki_vault_sensitive(
        user_id=user.id, vault_id=vault_id, sensitive=payload.sensitive
    )
    if vault is None:
        raise NotFoundError("vault not found")
    return {"vault": _vault_view(vault)}


@router.delete("/wiki/vaults/{vault_id}", response_model=OkResponse)
async def delete_wiki_vault(
    vault_id: str,
    user: Annotated[UserView, Depends(require_full_user)],
    request: Request,
) -> OkResponse:
    deleted = await _repo(request).delete_wiki_vault(user_id=user.id, vault_id=vault_id)
    if not deleted:
        raise NotFoundError("vault not found")
    return OkResponse(ok=True)


@router.post("/mcp/wiki/pats", status_code=201)
async def create_wiki_pat(
    payload: WikiPatCreateRequest,
    user: Annotated[UserView, Depends(require_full_user)],
    request: Request,
) -> dict[str, Any]:
    repo = _repo(request)
    scopes = list(dict.fromkeys(payload.scopes or [WIKI_READ_SCOPE]))
    if any(scope not in ALL_WIKI_SCOPES for scope in scopes):
        raise ValidationError("unsupported scope")
    if WIKI_READ_SCOPE not in scopes:
        raise ValidationError("wiki:read scope is required")
    selected_ids = list(dict.fromkeys(payload.vault_ids))
    if not selected_ids:
        raise ValidationError("at least one vault is required")
    vaults = {vault.id: vault for vault in await repo.list_wiki_vaults(user.id)}
    for vault_id in selected_ids:
        vault = vaults.get(vault_id)
        if vault is None:
            raise ValidationError(f"unknown vault: {vault_id}")
        if vault.sensitive and PERSONA_READ_SCOPE not in scopes:
            raise ValidationError("persona:read is required for sensitive vaults")
    name = payload.name.strip() or "CLI token"
    client_id = f"pat:{name}"
    raw_token = generate_opaque_token("aamcp_pat_", 32)
    expires_at = int(time.time()) + payload.expires_in_days * 86_400
    access_hash = hash_secret_digest(raw_token)
    # mcp_grants.client_id references mcp_oauth_clients; PATs are not DCR clients.
    await repo.ensure_mcp_oauth_client(client_id=client_id, client_name=f"PAT · {name}")
    grant = await repo.create_mcp_grant(
        user_id=user.id,
        client_id=client_id,
        client_name=f"PAT · {name}",
        scopes=scopes,
        device_ids=[],
        access_token_hash=access_hash,
        expires_at=expires_at,
        vault_ids=selected_ids,
        resource_key=WIKI_RESOURCE_KEY,
    )
    token = await repo.create_mcp_token(
        grant_id=grant.id,
        client_id=client_id,
        user_id=user.id,
        resource_key=WIKI_RESOURCE_KEY,
        scopes=scopes,
        access_hash=access_hash,
        refresh_hash=None,
        expires_at=expires_at,
        refresh_expires_at=None,
    )
    await repo.record_audit(
        user_id=user.id,
        actor=f"user:{user.id}",
        action="mcp.wiki.pat.create",
        metadata={
            "grant_id": grant.id,
            "token_id": token.id,
            "scopes": scopes,
            "vault_ids": selected_ids,
        },
    )
    return {
        "id": token.id,
        "token": raw_token,
        "grant_id": grant.id,
        "expires_at": expires_at,
        "scopes": scopes,
        "vault_ids": selected_ids,
    }


@router.get("/mcp/wiki/tokens")
async def list_wiki_tokens(
    user: Annotated[UserView, Depends(require_full_user)],
    request: Request,
) -> dict[str, Any]:
    repo = _repo(request)
    grants = {grant.id: grant for grant in await repo.list_mcp_grants_for_user(user.id)}
    tokens = await repo.list_mcp_tokens_for_user(user.id, resource_key=WIKI_RESOURCE_KEY)
    return {
        "tokens": [
            {
                "id": token.id,
                "grant_id": token.grant_id,
                "client_id": token.client_id,
                "client_name": grants[token.grant_id].client_name
                if token.grant_id in grants
                else token.client_id,
                "resource_key": token.resource_key,
                "scopes": token.scopes,
                "vault_ids": grants[token.grant_id].vault_ids
                if token.grant_id in grants
                else [],
                "expires_at": token.expires_at,
                "refresh_expires_at": token.refresh_expires_at,
                "revoked_at": token.revoked_at,
                "last_used_at": token.last_used_at,
                "created_at": token.created_at,
            }
            for token in tokens
        ]
    }


@router.delete("/mcp/wiki/tokens/{token_id}", response_model=OkResponse)
async def revoke_wiki_token(
    token_id: str,
    user: Annotated[UserView, Depends(require_full_user)],
    request: Request,
) -> OkResponse:
    revoked = await _repo(request).revoke_mcp_token(user_id=user.id, token_id=token_id)
    return OkResponse(ok=revoked)


@router.get("/mcp/wiki/audit")
async def list_wiki_audit(
    user: Annotated[UserView, Depends(require_full_user)],
    request: Request,
    limit: int = 50,
    offset: int = 0,
) -> dict[str, Any]:
    rows = await _repo(request).list_mcp_audit(
        user.id,
        limit=max(1, min(limit, 200)),
        offset=max(0, offset),
    )
    return {
        "entries": [
            {
                "id": row["id"],
                "client_id": row["client_id"],
                "resource_key": row["resource_key"],
                "vault_id": row["vault_id"],
                "tool": row["tool"],
                "path": row["path"],
                "outcome": row["outcome"],
                "latency_ms": row["latency_ms"],
                "created_at": row["created_at"],
            }
            for row in rows
        ]
    }
