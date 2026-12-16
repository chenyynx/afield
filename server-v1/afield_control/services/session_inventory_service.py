"""Control-plane session metadata index (the dashboard list's single source).

The cloud stores session *metadata* only — never message content. Connectors
report their session list, and the fanout fallback backfills the index for
connectors that do not report yet. Reads return the whole workspace's rows with
each device's live presence, so an offline device keeps its rows and simply
reads as offline (the upstream server inventory behaves the same way).
"""

from __future__ import annotations

import contextlib
from collections.abc import AsyncIterator
from typing import Any

from afield_control.core.errors import ForbiddenError
from afield_control.core.models import (
    SessionInventoryConnectorStatus,
    SessionInventoryEntry,
    SessionInventoryReportAck,
    SessionInventoryReportItem,
    SessionInventoryResponse,
    SessionListPayload,
    SessionState,
    SessionSummary,
    WatchSessionInventoryEvent,
)
from afield_control.core.utc import utc_now_iso
from afield_control.infra.db.repositories import ControlRepository, SessionIndexRow
from afield_control.infra.redis_store import RedisControlStore

#: Upper bound of rows kept per device; the index is a list, not an archive.
MAX_INDEX_ROWS_PER_DEVICE = 2000

_VALID_STATES: frozenset[str] = frozenset({"idle", "running", "error", "disconnected", "waiting"})


def normalize_session_state(raw: str | None) -> SessionState:
    """Map an adapter status string onto the control plane's SessionState."""
    state = (raw or "idle").strip().lower()
    if state in ("active", "streaming", "busy"):
        return "running"
    if state in ("waiting_interaction", "waiting_approval", "paused"):
        return "waiting"
    if state in _VALID_STATES:
        return state  # type: ignore[return-value]
    return "idle"


class SessionInventoryService:
    def __init__(self, *, repo: ControlRepository, redis_store: RedisControlStore) -> None:
        self._repo = repo
        self._redis = redis_store

    # ------------------------------------------------------------------
    # Reads
    # ------------------------------------------------------------------

    async def snapshot(self, user_id: str) -> list[SessionInventoryEntry]:
        device_ids = await self._accessible_device_ids(user_id)
        rows = await self._repo.list_session_index(device_ids)
        presences = await self._redis.get_presences(device_ids)
        return [self._entry(row, "online" if row.device_id in presences else "offline") for row in rows]

    async def snapshot_response(self, user_id: str) -> SessionInventoryResponse:
        return SessionInventoryResponse(sessions=await self.snapshot(user_id), served_at=utc_now_iso())

    async def watch(self, user_id: str) -> AsyncIterator[WatchSessionInventoryEvent]:
        entries = await self.snapshot(user_id)
        yield WatchSessionInventoryEvent(type="snapshot", sessions=entries)
        async with contextlib.aclosing(self._redis.subscribe_session_inventory_events(user_id)) as stream:
            async for event in stream:
                yield event

    # ------------------------------------------------------------------
    # Writes
    # ------------------------------------------------------------------

    async def report_from_device(
        self,
        *,
        authenticated_device_id: str,
        device_id: str,
        mode: str,
        sessions: list[SessionInventoryReportItem],
        removed_session_ids: list[str] | None = None,
    ) -> SessionInventoryReportAck:
        if device_id != authenticated_device_id:
            raise ForbiddenError("a device may only report its own session inventory")
        return await self._apply(
            device_id=device_id,
            items=list(sessions),
            removed_ids=list(removed_session_ids or []),
            replace=mode == "replace",
        )

    async def ingest_digest(self, device_id: str, payload: SessionListPayload) -> SessionInventoryReportAck:
        """Backfill the index from a fanout read (connectors that do not report)."""
        items = [
            SessionInventoryReportItem(
                id=s.id,
                title=s.title,
                agent=s.agent,
                cwd=s.cwd,
                status=s.state,
                unread=s.unread,
                pinned=s.pinned,
                archived=s.archived,
                hidden=s.hidden,
                updated_at=s.updated_at,
            )
            for s in payload.sessions[:MAX_INDEX_ROWS_PER_DEVICE]
        ]
        return await self._apply(device_id=device_id, items=items, removed_ids=[], replace=True)

    async def _apply(
        self,
        *,
        device_id: str,
        items: list[SessionInventoryReportItem],
        removed_ids: list[str],
        replace: bool,
    ) -> SessionInventoryReportAck:
        rows = [self._row(item, device_id) for item in items][:MAX_INDEX_ROWS_PER_DEVICE]
        stored, removed = await self._repo.replace_device_session_index(
            device_id=device_id,
            sessions=rows,
            removed_session_ids=removed_ids,
            replace=replace,
        )
        await self._publish(device_id=device_id, rows=rows, removed_ids=removed)
        return SessionInventoryReportAck(stored=stored, removed=len(removed))

    # ------------------------------------------------------------------
    # Helpers
    # ------------------------------------------------------------------

    async def _accessible_device_ids(self, user_id: str) -> list[str]:
        owned = await self._repo.list_devices_for_user(user_id)
        ids = [d.id for d in owned]
        for shared in await self._repo.list_active_shared_devices_for_user(user_id):
            if shared.device.id not in ids:
                ids.append(shared.device.id)
        return ids

    @staticmethod
    def _row(item: SessionInventoryReportItem, device_id: str) -> dict[str, Any]:
        return {
            "session_id": item.id,
            "title": item.title,
            "agent": item.agent or "agent",
            "cwd": item.cwd,
            "state": normalize_session_state(item.status),
            "unread": item.unread,
            "pinned": item.pinned,
            "archived": item.archived,
            "hidden": item.hidden,
            "sort_key": item.sort_key,
            "source_updated_at": item.updated_at,
        }

    @staticmethod
    def _entry(row: SessionIndexRow, connector_status: SessionInventoryConnectorStatus) -> SessionInventoryEntry:
        state = normalize_session_state(row.state)
        return SessionInventoryEntry(
            device_id=row.device_id,
            connector_status=connector_status,
            session=SessionSummary(
                id=row.session_id,
                title=row.title or row.session_id,
                agent=row.agent or "agent",
                device_id=row.device_id,
                cwd=row.cwd,
                state=state,
                unread=row.unread,
                pinned=row.pinned,
                archived=row.archived,
                hidden=row.hidden,
                updated_at=row.source_updated_at or row.observed_at,
            ),
        )

    async def _publish(
        self,
        *,
        device_id: str,
        rows: list[dict[str, Any]],
        removed_ids: list[str],
    ) -> None:
        owner_ids: list[str] = []
        device = await self._repo.get_device(device_id)
        if device is not None:
            owner_ids.append(device.user_id)
        for guest in await self._repo.list_active_guest_user_ids_for_device(device_id):
            if guest not in owner_ids:
                owner_ids.append(guest)
        if not owner_ids:
            return
        events: list[WatchSessionInventoryEvent] = []
        for row in rows:
            entry = SessionInventoryEntry(
                device_id=device_id,
                connector_status="online",
                session=SessionSummary(
                    id=row["session_id"],
                    title=row["title"] or row["session_id"],
                    agent=row["agent"] or "agent",
                    device_id=device_id,
                    cwd=row["cwd"],
                    state=normalize_session_state(row["state"]),
                    unread=row["unread"],
                    pinned=row["pinned"],
                    archived=row["archived"],
                    hidden=row["hidden"],
                    updated_at=row["source_updated_at"] or utc_now_iso(),
                ),
            )
            events.append(WatchSessionInventoryEvent(type="upsert", entry=entry))
        for sid in removed_ids:
            events.append(WatchSessionInventoryEvent(type="delete", device_id=device_id, session_id=sid))
        for user_id in owner_ids:
            for event in events:
                await self._redis.publish_session_inventory_event(user_id, event)
