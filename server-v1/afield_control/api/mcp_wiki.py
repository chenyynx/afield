from __future__ import annotations

from typing import Annotated, Any

from fastapi import APIRouter, Depends, Header, Request, Response
from fastapi.responses import JSONResponse

from afield_control.api.deps import get_wiki_mcp_service, public_origin
from afield_control.core.errors import UnauthenticatedError
from afield_control.services.wiki_mcp_service import WikiMcpService

router = APIRouter(tags=["mcp"])

_WIKI_SCOPE_CHALLENGE = "wiki:read wiki:write"
_WIKI_PRM_PATH = "/.well-known/oauth-protected-resource/mcp/wiki"


def _www_authenticate(origin: str) -> str:
    resource_meta = f"{origin.rstrip('/')}{_WIKI_PRM_PATH}"
    return f'Bearer resource_metadata="{resource_meta}", scope="{_WIKI_SCOPE_CHALLENGE}"'


@router.get("/.well-known/oauth-protected-resource/mcp/wiki")
async def oauth_protected_resource_wiki(
    request: Request,
    wiki: Annotated[WikiMcpService, Depends(get_wiki_mcp_service)],
) -> dict[str, Any]:
    return wiki.protected_resource_metadata(public_origin(request))


@router.post("/mcp/wiki")
async def mcp_wiki_streamable_http(
    request: Request,
    wiki: Annotated[WikiMcpService, Depends(get_wiki_mcp_service)],
    authorization: str | None = Header(default=None),
) -> Response:
    challenge = _www_authenticate(public_origin(request))
    if not authorization or not authorization.lower().startswith("bearer "):
        return JSONResponse(
            status_code=401,
            content={"error": "unauthorized", "detail": "MCP Bearer token is required"},
            headers={"WWW-Authenticate": challenge},
        )
    raw_token = authorization[7:].strip()
    try:
        principal = await wiki.authenticate_token(raw_token)
    except UnauthenticatedError as exc:
        return JSONResponse(
            status_code=401,
            content={"error": "invalid_token", "detail": exc.message},
            headers={"WWW-Authenticate": challenge},
        )

    body = await request.json()
    if not isinstance(body, dict):
        return JSONResponse(
            status_code=400,
            content={"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "invalid request"}},
        )
    ip = request.client.host if request.client else None
    reply = await wiki.handle_jsonrpc(principal=principal, request=body, ip=ip)
    if reply is None:
        return Response(status_code=202)
    return JSONResponse(content=reply)
