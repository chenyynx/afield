from __future__ import annotations

import asyncio
import time

from afield_control.core.models import PushNotificationRequest
from afield_control.core.push import ENCRYPTED_PUSH_TITLE, GENERIC_ENCRYPTED_ALERTS
from afield_control.services.push_service import (
    PUSH_NOTIFICATIONS_KNOWN_LIMIT,
    parse_known_notification_ids,
)


async def _register_user(http_client, email: str) -> tuple[dict, dict[str, str]]:
    response = await http_client.post(
        "/auth/register",
        json={"email": email, "password": "password-1234", "display_name": email.split("@")[0]},
    )
    assert response.status_code in (200, 201), response.text
    body = response.json()
    return body, {"Authorization": f"Bearer {body['access_token']}"}


async def _register_device(http_client, headers: dict[str, str], *, name: str, mode_hint: str = "normal") -> dict:
    payload = {"name": name, "platform": "macos", "mode_hint": mode_hint}
    if mode_hint == "encrypted":
        payload["e2e_public_key_hint"] = "M" * 43
    response = await http_client.post("/devices/register", json=payload, headers=headers)
    assert response.status_code == 200, response.text
    return response.json()["device"]


def test_parse_known_notification_ids_ignores_empty_and_caps_at_limit() -> None:
    assert parse_known_notification_ids(None) == set()
    assert parse_known_notification_ids("") == set()
    assert parse_known_notification_ids(" , a ,, b , ") == {"a", "b"}
    raw = ",".join(f"id-{index}" for index in range(PUSH_NOTIFICATIONS_KNOWN_LIMIT + 12))
    parsed = parse_known_notification_ids(raw)
    assert len(parsed) == PUSH_NOTIFICATIONS_KNOWN_LIMIT
    assert "id-0" in parsed
    assert f"id-{PUSH_NOTIFICATIONS_KNOWN_LIMIT}" not in parsed


async def test_normal_record_is_recorded_and_returned_without_push_route(app, http_client) -> None:
    cfg = (await http_client.get("/push/config")).json()
    assert cfg["ios_route"] == "disabled"

    user, hdr = await _register_user(http_client, "push-normal@example.test")
    device = await _register_device(http_client, hdr, name="Studio Mac")

    ack = await app.state.push_service.notify_from_device(
        authenticated_device_id=device["id"],
        req=PushNotificationRequest(
            device_id=device["id"],
            event_type="approval",
            session_id="claude:s1",
            agent_id="claude",
            title="确认执行命令",
            body="Claude Code · Studio Mac",
        ),
    )
    assert ack.queued == 0  # no remote token, still projected for local notifications

    response = await http_client.get("/push/notifications", headers=hdr)
    assert response.status_code == 200, response.text
    body = response.json()
    assert body["server_time"]
    assert len(body["notifications"]) == 1
    record = body["notifications"][0]
    assert record["id"].startswith("push:approval:")
    assert record["type"] == "approval"
    assert record["device_id"] == device["id"]
    assert record["encrypted"] is False
    assert record["session_id"] == "claude:s1"
    assert record["agent_id"] == "claude"
    assert record["title"] == "确认执行命令"
    assert record["preview"] == "Claude Code · Studio Mac"
    assert record["summary"] == "待处理审批"
    assert record["created_at"]
    assert user["user"]["id"]


async def test_encrypted_record_is_content_free(app, http_client) -> None:
    _, hdr = await _register_user(http_client, "push-encrypted@example.test")
    device = await _register_device(http_client, hdr, name="Enc Phone", mode_hint="encrypted")

    ack = await app.state.push_service.notify_from_device(
        authenticated_device_id=device["id"],
        req=PushNotificationRequest(
            device_id=device["id"],
            event_type="approval",
            session_id="secret-session-42",
            agent_id="secret-agent",
            title="Secret Command",
            body="rm -rf /secret",
        ),
    )
    assert ack.content_stripped is True

    response = await http_client.get("/push/notifications", headers=hdr)
    assert response.status_code == 200, response.text
    record = response.json()["notifications"][0]
    assert record["encrypted"] is True
    assert record["title"] == ENCRYPTED_PUSH_TITLE
    assert record["preview"] == GENERIC_ENCRYPTED_ALERTS["approval"]
    assert record["summary"] == GENERIC_ENCRYPTED_ALERTS["approval"]
    assert "session_id" not in record
    assert "agent_id" not in record
    serialized = response.text
    for secret in ("secret-session-42", "secret-agent", "Secret Command", "rm -rf /secret"):
        assert secret not in serialized


async def test_dedup_suppresses_second_record(app, http_client) -> None:
    _, hdr = await _register_user(http_client, "push-dedup@example.test")
    device = await _register_device(http_client, hdr, name="Dedup Mac")
    req = PushNotificationRequest(
        device_id=device["id"],
        event_type="activity",
        session_id="claude:s2",
        title="会话更新",
        body="done",
    )

    await app.state.push_service.notify_from_device(authenticated_device_id=device["id"], req=req)
    await app.state.push_service.notify_from_device(authenticated_device_id=device["id"], req=req)

    body = (await http_client.get("/push/notifications", headers=hdr)).json()
    assert len(body["notifications"]) == 1


async def test_known_ids_control_immediate_vs_long_poll(app, http_client) -> None:
    _, hdr = await _register_user(http_client, "push-longpoll@example.test")
    device = await _register_device(http_client, hdr, name="Long Poll Mac")

    def request(title: str) -> PushNotificationRequest:
        return PushNotificationRequest(
            device_id=device["id"],
            event_type="activity",
            session_id="claude:s3",
            title=title,
            body="body",
        )

    await app.state.push_service.notify_from_device(authenticated_device_id=device["id"], req=request("first"))
    first = (await http_client.get("/push/notifications", headers=hdr)).json()["notifications"]
    assert len(first) == 1
    first_id = first[0]["id"]

    # An unseen id present in the projection answers immediately even with wait > 0.
    started = time.monotonic()
    immediate = await http_client.get(
        "/push/notifications",
        params={"wait": 5, "known": "some-older-id"},
        headers=hdr,
    )
    assert immediate.status_code == 200
    assert time.monotonic() - started < 1.0
    assert [item["id"] for item in immediate.json()["notifications"]] == [first_id]

    # wait=0 returns immediately even when every id is known.
    started = time.monotonic()
    zero_wait = await http_client.get(
        "/push/notifications",
        params={"wait": 0, "known": first_id},
        headers=hdr,
    )
    assert zero_wait.status_code == 200
    assert time.monotonic() - started < 1.0
    assert [item["id"] for item in zero_wait.json()["notifications"]] == [first_id]

    # With all ids known, the request holds and returns early as soon as a new record lands.
    poll_task = asyncio.create_task(
        http_client.get(
            "/push/notifications",
            params={"wait": 5, "known": first_id},
            headers=hdr,
        )
    )
    await asyncio.sleep(0.15)
    started_new = time.monotonic()
    await app.state.push_service.notify_from_device(authenticated_device_id=device["id"], req=request("second"))
    response = await asyncio.wait_for(poll_task, timeout=4.0)
    assert response.status_code == 200
    assert time.monotonic() - started_new < 2.0
    notifications = response.json()["notifications"]
    assert [item["title"] for item in notifications] == ["second", "first"]

    # A timeout (wait > 0, nothing new) still returns the full current projection.
    all_ids = ",".join(item["id"] for item in notifications)
    started = time.monotonic()
    timed_out = await http_client.get(
        "/push/notifications",
        params={"wait": 1, "known": all_ids},
        headers=hdr,
    )
    assert timed_out.status_code == 200
    elapsed = time.monotonic() - started
    assert elapsed >= 0.8
    assert [item["title"] for item in timed_out.json()["notifications"]] == ["second", "first"]


async def test_negative_and_excessive_wait_are_clamped(app, http_client, monkeypatch) -> None:
    _, hdr = await _register_user(http_client, "push-clamp@example.test")

    # wait=0 projection is empty; even a large wait must respect the 25 s clamp.
    import afield_control.services.push_service as push_service_module

    monkeypatch.setattr(push_service_module, "PUSH_NOTIFICATIONS_MAX_WAIT_SECONDS", 1)
    monkeypatch.setattr(push_service_module, "PUSH_NOTIFICATIONS_POLL_INTERVAL_SECONDS", 0.05)
    since = time.monotonic()
    clamped = await http_client.get("/push/notifications", params={"wait": 999}, headers=hdr)
    assert clamped.status_code == 200
    elapsed = time.monotonic() - since
    assert 0.8 <= elapsed < 5.0

    negative = await http_client.get("/push/notifications", params={"wait": -50}, headers=hdr)
    assert negative.status_code == 200
    assert negative.json()["notifications"] == []


async def test_unauthenticated_and_cross_user_isolation(app, http_client) -> None:
    unauth = await http_client.get("/push/notifications")
    assert unauth.status_code == 401

    _, hdr1 = await _register_user(http_client, "push-u1@example.test")
    _, hdr2 = await _register_user(http_client, "push-u2@example.test")
    device = await _register_device(http_client, hdr1, name="U1 Mac")

    await app.state.push_service.notify_from_device(
        authenticated_device_id=device["id"],
        req=PushNotificationRequest(
            device_id=device["id"],
            event_type="error",
            session_id="claude:s4",
            title="运行异常",
        ),
    )

    u1 = (await http_client.get("/push/notifications", headers=hdr1)).json()["notifications"]
    u2 = (await http_client.get("/push/notifications", headers=hdr2)).json()["notifications"]
    assert len(u1) == 1
    assert u2 == []


async def test_projection_is_bounded_newest_first(app, http_client) -> None:
    _, hdr = await _register_user(http_client, "push-bounded@example.test")
    device = await _register_device(http_client, hdr, name="Bounded Mac")

    total = 55
    for index in range(total):
        await app.state.push_service.notify_from_device(
            authenticated_device_id=device["id"],
            req=PushNotificationRequest(
                device_id=device["id"],
                event_type="activity",
                session_id=f"claude:s{index}",
                title=f"event-{index}",
            ),
        )

    notifications = (await http_client.get("/push/notifications", headers=hdr)).json()["notifications"]
    assert len(notifications) == 50
    assert [item["title"] for item in notifications[:3]] == ["event-54", "event-53", "event-52"]
    assert notifications[-1]["title"] == "event-5"


async def test_long_poll_stops_early_when_client_disconnects(app, monkeypatch) -> None:
    import afield_control.services.push_service as push_service_module

    monkeypatch.setattr(push_service_module, "PUSH_NOTIFICATIONS_MAX_WAIT_SECONDS", 5)
    monkeypatch.setattr(push_service_module, "PUSH_NOTIFICATIONS_POLL_INTERVAL_SECONDS", 0.02)
    calls = 0

    async def disconnected() -> bool:
        nonlocal calls
        calls += 1
        return calls >= 2

    started = time.monotonic()
    response = await app.state.push_service.recent_notifications(
        user_id="disconnect-user",
        wait_seconds=5,
        known_raw="",
        is_disconnected=disconnected,
    )
    elapsed = time.monotonic() - started
    assert response.notifications == []
    assert calls == 2
    assert elapsed < 1.0


async def test_http_notifications_route_passes_disconnect_predicate(app, http_client, monkeypatch) -> None:
    _, hdr = await _register_user(http_client, "push-disconnect-http@example.test")
    captured: dict[str, object] = {}
    original = app.state.push_service.recent_notifications

    async def spy(*args, **kwargs):
        captured["is_disconnected"] = kwargs.get("is_disconnected")
        return await original(*args, **kwargs)

    monkeypatch.setattr(app.state.push_service, "recent_notifications", spy)
    response = await http_client.get("/push/notifications", params={"wait": 0}, headers=hdr)
    assert response.status_code == 200
    assert callable(captured.get("is_disconnected"))
