from __future__ import annotations

import base64

import httpx
import pytest

from afield_control.app import create_app
from afield_control.core.config import ControlSettings, OidcAuthConfig
from afield_control.core.models import OidcPublicConfig
from afield_control.core.oidc import VerifiedOidcIdentity
from afield_control.infra.oidc import UpstreamOidcProfile, UpstreamOidcUserStatus

PNG_DATA_URL = "data:image/png;base64," + base64.b64encode(b"\x89PNG\r\n\x1a\n" + b"0" * 32).decode()


async def _register(client: httpx.AsyncClient, email: str, password: str = "super-secret-123") -> dict:
    resp = await client.post(
        "/auth/register",
        json={"email": email, "password": password, "display_name": email.split("@")[0]},
    )
    assert resp.status_code == 200, resp.text
    return resp.json()


async def test_account_self_service_profile_email_avatar_password(http_client: httpx.AsyncClient) -> None:
    first = await _register(http_client, "owner@example.test")
    headers = {"Authorization": f"Bearer {first['access_token']}"}
    assert first["user"]["email_verified"] is False

    me = await http_client.get("/auth/me", headers=headers)
    assert me.status_code == 200
    assert me.json()["email_verified"] is False
    assert me.json()["disabled"] is False

    # Profile display name is trimmed and validated.
    updated = await http_client.put("/auth/me/profile", headers=headers, json={"display_name": "  New Name  "})
    assert updated.status_code == 200, updated.text
    assert updated.json()["display_name"] == "New Name"
    assert (await http_client.put("/auth/me/profile", headers=headers, json={"display_name": "   "})).status_code == 422
    too_long = await http_client.put("/auth/me/profile", headers=headers, json={"display_name": "x" * 65})
    assert too_long.status_code == 422

    # Binding an email normalizes it and marks it verified (verification is disabled here).
    bound = await http_client.put("/auth/me/email", headers=headers, json={"email": " New@Example.TEST "})
    assert bound.status_code == 200, bound.text
    assert bound.json()["email"] == "new@example.test"
    assert bound.json()["email_verified"] is True
    assert (await http_client.put("/auth/me/email", headers=headers, json={"email": "not-an-email"})).status_code == 422

    other = await _register(http_client, "other@example.test")
    other_headers = {"Authorization": f"Bearer {other['access_token']}"}
    conflict = await http_client.put("/auth/me/email", headers=headers, json={"email": "other@example.test"})
    assert conflict.status_code == 409
    assert conflict.json()["code"] == "email_in_use"
    # Rebinding your own address is allowed and keeps it verified.
    same = await http_client.put("/auth/me/email", headers=headers, json={"email": "new@example.test"})
    assert same.status_code == 200
    assert same.json()["email_verified"] is True
    assert other_headers  # second account exists independently

    # Email verification codes are disabled on this control plane.
    code = await http_client.post("/auth/email-code", headers=headers, json={"email": "new@example.test", "purpose": "bind"})
    assert code.status_code == 409
    assert code.json()["code"] == "email_verification_disabled"

    # Avatar accepts a data:image URL, rejects malformed or oversized payloads, and can be cleared.
    avatar = await http_client.put("/auth/me/avatar", headers=headers, json={"avatar": PNG_DATA_URL})
    assert avatar.status_code == 200, avatar.text
    assert avatar.json()["avatar"] == PNG_DATA_URL
    bad_avatar = await http_client.put("/auth/me/avatar", headers=headers, json={"avatar": "https://example.test/a.png"})
    assert bad_avatar.status_code == 422
    too_big = await http_client.put(
        "/auth/me/avatar", headers=headers, json={"avatar": "data:image/png;base64," + "A" * (256 * 1024)}
    )
    assert too_big.status_code == 413
    cleared = await http_client.delete("/auth/me/avatar", headers=headers)
    assert cleared.status_code == 200
    assert cleared.json()["avatar"] is None

    # Change password: short rejected, new password logs in, old one stops working.
    short = await http_client.post("/auth/change-password", headers=headers, json={"new_password": "short"})
    assert short.status_code == 422
    changed = await http_client.post("/auth/change-password", headers=headers, json={"new_password": "brand-new-pass-1"})
    assert changed.status_code == 200, changed.text
    assert changed.json() == {"ok": True}
    old_login = await http_client.post("/auth/login", json={"email": "new@example.test", "password": "super-secret-123"})
    assert old_login.status_code == 401
    new_login = await http_client.post("/auth/login", json={"email": "new@example.test", "password": "brand-new-pass-1"})
    assert new_login.status_code == 200

    refreshed_me = await http_client.get("/auth/me", headers=headers)
    assert refreshed_me.json()["display_name"] == "New Name"
    assert refreshed_me.json()["email"] == "new@example.test"
    assert refreshed_me.json()["email_verified"] is True


async def test_account_mutations_require_full_session(http_client: httpx.AsyncClient) -> None:
    admin = await _register(http_client, "admin@example.test")
    admin_headers = {"Authorization": f"Bearer {admin['access_token']}"}

    started = (
        await http_client.post("/auth/device/start", json={"access_level": "device", "client_name": "CLI"})
    ).json()
    claimed = await http_client.post(
        "/auth/device/claim", json={"user_code": started["user_code"]}, headers=admin_headers
    )
    assert claimed.status_code == 200
    polled = (
        await http_client.post("/auth/device/poll", json={"device_code": started["device_code"]})
    ).json()
    device_headers = {"Authorization": f"Bearer {polled['access_token']}"}

    for method, path, body in (
        ("PUT", "/auth/me/profile", {"display_name": "CLI"}),
        ("PUT", "/auth/me/email", {"email": "cli@example.test"}),
        ("POST", "/auth/email-code", {"email": "cli@example.test", "purpose": "bind"}),
        ("PUT", "/auth/me/avatar", {"avatar": PNG_DATA_URL}),
        ("DELETE", "/auth/me/avatar", None),
        ("POST", "/auth/change-password", {"new_password": "device-tier-pass"}),
    ):
        resp = await http_client.request(method, path, json=body, headers=device_headers)
        assert resp.status_code == 403, f"{method} {path}: {resp.status_code} {resp.text}"
        assert resp.json()["code"] == "full_access_required"


class _MinimalOidcVerifier:
    async def public_config(self) -> OidcPublicConfig:
        return OidcPublicConfig(
            issuer="https://account.afield.pipicore.cn",
            client_id="afield-v1",
            scopes="openid email",
        )

    async def verify_token(self, token: str) -> VerifiedOidcIdentity:
        assert token == "oidc-valid-jwt"
        return VerifiedOidcIdentity(
            issuer="https://account.afield.pipicore.cn",
            subject="oidc_u1",
            email="oidc@example.test",
            email_verified=True,
            display_name="OIDC User",
            role="member",
            plan=None,
            entitlements={},
            active_context=None,
            raw_claims={"sub": "oidc_u1", "azp": "afield-v1"},
        )

    async def fetch_userinfo(self, token: str) -> UpstreamOidcProfile | None:
        return None

    async def fetch_user_status(self, subject: str) -> UpstreamOidcUserStatus | None:
        return None

    async def close(self) -> None:
        return None


@pytest.mark.asyncio
async def test_oidc_mode_account_profile_allowed_but_password_change_rejected(
    db_engine, redis_client, router_pool
) -> None:
    cfg = ControlSettings(
        database_url="sqlite+aiosqlite:///:memory:",
        redis_url="redis://localhost:6379/0",
        secret_key="oidc-account-settings-secret",
        public_origin="https://api.v1.example.test",
        web_origin="https://v1.example.test",
        auth_mode="oidc",
        oidc_auth=OidcAuthConfig(
            issuer="https://account.afield.pipicore.cn",
            client_id="afield-v1",
        ),
    )
    app = create_app(
        settings=cfg,
        engine=db_engine,
        redis_client=redis_client,
        router_pool=router_pool,
        oidc_verifier=_MinimalOidcVerifier(),
        start_push_worker=False,
        start_drive_cleanup_worker=False,
        start_oidc_sync_worker=False,
        start_analytics_prewarm_worker=False,
    )
    async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="https://api.v1.example.test") as client:
        headers = {"Authorization": "Bearer oidc-valid-jwt"}
        me = await client.get("/auth/me", headers=headers)
        assert me.status_code == 200
        assert me.json()["email_verified"] is True

        updated = await client.put("/auth/me/profile", headers=headers, json={"display_name": "OIDC Renamed"})
        assert updated.status_code == 200, updated.text
        assert updated.json()["display_name"] == "OIDC Renamed"

        rejected = await client.post("/auth/change-password", headers=headers, json={"new_password": "new-pass-123"})
        assert rejected.status_code == 403
        assert rejected.json()["code"] == "local_auth_disabled"

        cfg_resp = await client.get("/auth/config")
        assert cfg_resp.json()["email_verification_required"] is False
