from __future__ import annotations

import asyncio
import contextlib

import pytest

from afield_control.core.errors import ForbiddenError
from afield_control.core.models import (
    SessionInventoryReportItem,
    SessionListPayload,
    SessionSummary,
)
from afield_control.core.utc import utc_now_iso
from afield_control.infra.redis_store import PresenceSnapshot
from afield_control.services.session_inventory_service import normalize_session_state


async def _register_user(http_client, email: str) -> tuple[dict, dict[str, str]]:
    response = await http_client.post(
        "/auth/register",
        json={"email": email, "password": "password-1234", "display_name": email.split("@")[0]},
    )
    assert response.status_code in (200, 201), response.text
    body = response.json()
    return body, {"Authorization": f"Bearer {body['access_token']}"}


async def _register_device(http_client, headers: dict[str, str], *, name: str) -> dict:
    response = await http_client.post(
        "/devices/register",
        json={"name": name, "platform": "macos", "mode_hint": "normal"},
        headers=headers,
    )
    assert response.status_code == 200, response.text
    return response.json()["device"]


async def _user_id(http_client, headers: dict[str, str]) -> str:
    me = await http_client.get("/auth/me", headers=headers)
    assert me.status_code == 200, me.text
    return str(me.json()["id"])


async def _mark_online(app, device_id: str) -> None:
    await app.state.redis_store.set_presence(
        PresenceSnapshot(
            device_id=device_id,
            mode_hint="normal",
            platform="macos",
            connector_version="0.1.0",
            last_seen_at=utc_now_iso(),
            router_ids=("router-1",),
            summary=None,
            e2e_public_key_hint=None,
            stream_id="stream-1",
        )
    )


def _item(session_id: str, **overrides) -> SessionInventoryReportItem:
    values = {
        "id": session_id,
        "title": f"Session {session_id}",
        "agent": "claude",
        "cwd": "/tmp/work",
        "status": "idle",
        "updated_at": "2026-12-16T00:00:00.000Z",
    }
    values.update(overrides)
    return SessionInventoryReportItem(**values)


def test_normalize_session_state_maps_adapter_statuses() -> None:
    assert normalize_session_state("running") == "running"
    assert normalize_session_state("waiting_interaction") == "waiting"
    assert normalize_session_state("active") == "running"
    assert normalize_session_state("paused") == "waiting"
    assert normalize_session_state("idle") == "idle"
    assert normalize_session_state("something-new") == "idle"
    assert normalize_session_state(None) == "idle"


async def test_device_report_replaces_its_index_and_snapshot_reads_it(app, http_client) -> None:
    _, hdr = await _register_user(http_client, "inv-owner@example.test")
    user_id = await _user_id(http_client, hdr)
    device = await _register_device(http_client, hdr, name="Studio Mac")
    service = app.state.session_inventory_service

    ack = await service.report_from_device(
        authenticated_device_id=device["id"],
        device_id=device["id"],
        mode="replace",
        sessions=[
            _item("claude:s1", pinned=True, updated_at="2026-12-16T00:00:02.000Z"),
            _item("claude:s2", status="running", updated_at="2026-12-16T00:00:01.000Z"),
        ],
    )
    assert ack.stored == 2
    assert ack.removed == 0

    # Offline until presence arrives: rows stay, connector_status reads offline.
    snapshot = await service.snapshot_response(user_id)
    assert [e.session.id for e in snapshot.sessions] == ["claude:s1", "claude:s2"]
    assert {e.connector_status for e in snapshot.sessions} == {"offline"}
    assert snapshot.sessions[1].session.state == "running"

    await _mark_online(app, device["id"])
    online = await service.snapshot_response(user_id)
    assert {e.connector_status for e in online.sessions} == {"online"}

    # A second replace is the whole list: rows it does not mention are removed.
    ack = await service.report_from_device(
        authenticated_device_id=device["id"],
        device_id=device["id"],
        mode="replace",
        sessions=[_item("claude:s3")],
    )
    assert ack.stored == 1
    assert ack.removed == 2
    snapshot = await service.snapshot_response(user_id)
    assert [e.session.id for e in snapshot.sessions] == ["claude:s3"]

    # Upsert mode keeps the unmentioned rows and honours removed_session_ids.
    ack = await service.report_from_device(
        authenticated_device_id=device["id"],
        device_id=device["id"],
        mode="upsert",
        sessions=[_item("claude:s4", unread=True)],
        removed_session_ids=["claude:s3"],
    )
    assert ack.stored == 1
    assert ack.removed == 1
    snapshot = await service.snapshot_response(user_id)
    assert [e.session.id for e in snapshot.sessions] == ["claude:s4"]
    assert snapshot.sessions[0].session.unread is True


async def test_a_device_may_only_report_its_own_inventory(app, http_client) -> None:
    _, hdr = await _register_user(http_client, "inv-forbidden@example.test")
    device = await _register_device(http_client, hdr, name="Studio Mac")
    service = app.state.session_inventory_service
    with pytest.raises(ForbiddenError):
        await service.report_from_device(
            authenticated_device_id="someone-else",
            device_id=device["id"],
            mode="replace",
            sessions=[],
        )


async def test_an_offline_device_keeps_its_rows_in_the_inventory(app, http_client) -> None:
    _, hdr = await _register_user(http_client, "inv-offline@example.test")
    user_id = await _user_id(http_client, hdr)
    device = await _register_device(http_client, hdr, name="Studio Mac")
    await _mark_online(app, device["id"])
    service = app.state.session_inventory_service
    await service.report_from_device(
        authenticated_device_id=device["id"],
        device_id=device["id"],
        mode="replace",
        sessions=[_item("claude:keep")],
    )
    assert (await service.snapshot_response(user_id)).sessions[0].connector_status == "online"

    # Presence expires: the row is still there, now marked offline.
    await app.state.redis_store.clear_presence(device["id"], stream_id="stream-1")
    snapshot = await service.snapshot_response(user_id)
    assert [e.session.id for e in snapshot.sessions] == ["claude:keep"]
    assert snapshot.sessions[0].connector_status == "offline"


async def test_only_the_owner_and_guests_of_a_device_see_its_rows(app, http_client) -> None:
    _, owner_hdr = await _register_user(http_client, "inv-a@example.test")
    _, other_hdr = await _register_user(http_client, "inv-b@example.test")
    owner_id = await _user_id(http_client, owner_hdr)
    other_id = await _user_id(http_client, other_hdr)
    device = await _register_device(http_client, owner_hdr, name="Studio Mac")
    service = app.state.session_inventory_service
    await service.report_from_device(
        authenticated_device_id=device["id"],
        device_id=device["id"],
        mode="replace",
        sessions=[_item("claude:private")],
    )
    assert [e.session.id for e in (await service.snapshot_response(owner_id)).sessions] == ["claude:private"]
    assert (await service.snapshot_response(other_id)).sessions == []


async def test_fanout_digest_backfills_the_index(app, http_client) -> None:
    _, hdr = await _register_user(http_client, "inv-digest@example.test")
    user_id = await _user_id(http_client, hdr)
    device = await _register_device(http_client, hdr, name="Studio Mac")
    service = app.state.session_inventory_service
    await service.ingest_digest(
        device["id"],
        SessionListPayload(
            sessions=[
                SessionSummary(
                    id="claude:from-digest",
                    title="Digest title",
                    agent="claude",
                    device_id=device["id"],
                    cwd="/tmp/work",
                    state="waiting",
                    unread=True,
                    updated_at="2026-12-16T01:00:00.000Z",
                )
            ],
            projects=["/tmp/work"],
        ),
    )
    snapshot = await service.snapshot_response(user_id)
    assert [(e.session.id, e.session.state, e.session.unread) for e in snapshot.sessions] == [
        ("claude:from-digest", "waiting", True)
    ]


async def test_watch_streams_a_snapshot_then_upsert_and_delete(app, http_client) -> None:
    _, hdr = await _register_user(http_client, "inv-watch@example.test")
    user_id = await _user_id(http_client, hdr)
    device = await _register_device(http_client, hdr, name="Studio Mac")
    service = app.state.session_inventory_service
    await service.report_from_device(
        authenticated_device_id=device["id"],
        device_id=device["id"],
        mode="replace",
        sessions=[_item("claude:s1")],
    )

    events: asyncio.Queue = asyncio.Queue()

    async def consume() -> None:
        async with contextlib_aclosing(service.watch(user_id)) as stream:
            async for event in stream:
                await events.put(event)

    task = asyncio.create_task(consume())
    try:
        first = await asyncio.wait_for(events.get(), timeout=2)
        assert first.type == "snapshot"
        assert [e.session.id for e in (first.sessions or [])] == ["claude:s1"]
        await service.report_from_device(
            authenticated_device_id=device["id"],
            device_id=device["id"],
            mode="upsert",
            sessions=[_item("claude:s2")],
            removed_session_ids=["claude:s1"],
        )
        rest = [await asyncio.wait_for(events.get(), timeout=2) for _ in range(2)]
    finally:
        task.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await task
    kinds = [e.type for e in rest]
    assert "upsert" in kinds and "delete" in kinds
    upsert = next(e for e in rest if e.type == "upsert")
    assert upsert.entry is not None and upsert.entry.session.id == "claude:s2"
    delete_event = next(e for e in rest if e.type == "delete")
    assert delete_event.device_id == device["id"]
    assert delete_event.session_id == "claude:s1"


class contextlib_aclosing:
    """Tiny local copy of contextlib.aclosing so the test needs no import dance."""

    def __init__(self, thing) -> None:
        self._thing = thing

    async def __aenter__(self):
        return self._thing

    async def __aexit__(self, *exc) -> None:
        aclose = getattr(self._thing, "aclose", None)
        if aclose is not None:
            await aclose()
