from __future__ import annotations

import asyncio
import hashlib
import secrets
import time
from collections.abc import Awaitable, Callable
from typing import Any

from afield_control.core.errors import ForbiddenError, NotFoundError, ValidationError
from afield_control.core.models import (
    AndroidPushRoute,
    IosPushRoute,
    MobilePushPlatform,
    PushEventType,
    PushNotificationAck,
    PushNotificationRecord,
    PushNotificationRequest,
    PushNotificationsResponse,
    PutLiveActivityTokenRequest,
    PutMobilePushTokenRequest,
    PutWebPushSubscriptionRequest,
)
from afield_control.core.push import (
    DEFAULT_NORMAL_SUMMARIES,
    DEFAULT_NORMAL_TITLES,
    ENCRYPTED_PUSH_TITLE,
    GENERIC_ENCRYPTED_ALERTS,
    resolve_device_color_id,
    validate_mobile_push_token,
    validate_web_push_subscription,
)
from afield_control.core.utc import utc_now_iso
from afield_control.infra.db.repositories import ControlRepository
from afield_control.infra.redis_store import RedisControlStore

PUSH_NOTIFICATIONS_MAX_WAIT_SECONDS = 25
PUSH_NOTIFICATIONS_POLL_INTERVAL_SECONDS = 0.45
PUSH_NOTIFICATIONS_KNOWN_LIMIT = 128


def parse_known_notification_ids(raw: str | None) -> set[str]:
    """Parse the comma-separated ``known`` query value (empty entries ignored, capped like legacy)."""
    if not raw:
        return set()
    known: set[str] = set()
    for part in raw.split(","):
        cleaned = part.strip()
        if not cleaned:
            continue
        known.add(cleaned)
        if len(known) >= PUSH_NOTIFICATIONS_KNOWN_LIMIT:
            break
    return known


def _has_unseen_notification(records: list[dict[str, Any]], known: set[str]) -> bool:
    return any(str(record.get("id") or "") not in known for record in records)


class PushService:
    """Enqueues push notifications into Redis retry queue and manages Web Push subscriptions.

    Hard privacy invariant: encrypted devices NEVER include conversation titles,
    message bodies, or session IDs in push payloads — only a content-free alert.
    """

    def __init__(
        self,
        *,
        repo: ControlRepository,
        redis_store: RedisControlStore,
        vapid_public_key: str | None = None,
        ios_route: IosPushRoute = "disabled",
        android_route: AndroidPushRoute = "disabled",
        apns_live_activity_enabled: bool = False,
        dedup_window_seconds: int = 5,
    ) -> None:
        self._repo = repo
        self._redis = redis_store
        self._vapid_public_key = vapid_public_key
        self._ios_route: IosPushRoute = ios_route
        self._android_route: AndroidPushRoute = android_route
        self._apns_live_activity_enabled = apns_live_activity_enabled
        self._dedup_window_seconds = max(0, dedup_window_seconds)

    @property
    def vapid_public_key(self) -> str | None:
        return self._vapid_public_key

    @property
    def ios_route(self) -> IosPushRoute:
        return self._ios_route

    @property
    def android_route(self) -> AndroidPushRoute:
        return self._android_route

    @property
    def apns_live_activity_enabled(self) -> bool:
        return self._apns_live_activity_enabled

    async def register_web_push_subscription(
        self,
        *,
        user_id: str,
        req: PutWebPushSubscriptionRequest,
    ) -> str:
        cleaned_client_id = req.client_id.strip()
        if not cleaned_client_id:
            raise ValidationError("client_id must be non-empty")
        try:
            validated = validate_web_push_subscription(
                endpoint=req.subscription.endpoint,
                p256dh=req.subscription.keys.p256dh,
                auth=req.subscription.keys.auth,
            )
        except ValueError as exc:
            raise ValidationError(str(exc), code="invalid_web_push_subscription") from None

        existing = await self._repo.get_client(cleaned_client_id)
        if existing is not None and existing.user_id != user_id:
            raise ForbiddenError("client_id belongs to another account")

        await self._repo.upsert_client(
            client_id=cleaned_client_id,
            user_id=user_id,
            platform="web",
            label=(req.label or "").strip(),
            push_token=validated.to_storage_json(),
            update_push_token=True,
        )
        return cleaned_client_id

    async def unregister_web_push_subscription(
        self,
        *,
        user_id: str,
        client_id: str,
    ) -> bool:
        cleaned_client_id = client_id.strip()
        if not cleaned_client_id:
            raise ValidationError("client_id must be non-empty")
        existing = await self._repo.get_client(cleaned_client_id)
        if existing is not None and existing.user_id != user_id:
            raise ForbiddenError("client_id belongs to another account")
        return await self._repo.clear_client_push_token_for_user(
            user_id=user_id,
            client_id=cleaned_client_id,
        )

    async def register_mobile_push_token(
        self,
        *,
        user_id: str,
        req: PutMobilePushTokenRequest,
    ) -> tuple[str, MobilePushPlatform]:
        cleaned_client_id = req.client_id.strip()
        if not cleaned_client_id:
            raise ValidationError("client_id must be non-empty")
        try:
            cleaned_token = validate_mobile_push_token(req.push_token)
        except ValueError as exc:
            raise ValidationError(str(exc), code="invalid_push_token") from None

        existing = await self._repo.get_client(cleaned_client_id)
        if existing is not None and existing.user_id != user_id:
            raise ForbiddenError("client_id belongs to another account")

        await self._repo.upsert_client(
            client_id=cleaned_client_id,
            user_id=user_id,
            platform=req.platform,
            label=(req.label or "").strip(),
            push_token=cleaned_token,
            update_push_token=True,
        )
        return cleaned_client_id, req.platform

    async def unregister_mobile_push_token(
        self,
        *,
        user_id: str,
        client_id: str,
    ) -> bool:
        cleaned_client_id = client_id.strip()
        if not cleaned_client_id:
            raise ValidationError("client_id must be non-empty")
        existing = await self._repo.get_client(cleaned_client_id)
        if existing is not None and existing.user_id != user_id:
            raise ForbiddenError("client_id belongs to another account")
        return await self._repo.clear_client_push_token_for_user(
            user_id=user_id,
            client_id=cleaned_client_id,
        )

    async def register_live_activity_token(
        self,
        *,
        user_id: str,
        req: PutLiveActivityTokenRequest,
    ) -> int:
        cleaned_activity_id = req.activity_id.strip()
        cleaned_client_id = req.client_id.strip()
        cleaned_device_id = req.device_id.strip()
        if not cleaned_activity_id or not cleaned_client_id or not cleaned_device_id:
            raise ValidationError("activity_id, client_id, and device_id must be non-empty")
        try:
            cleaned_token = validate_mobile_push_token(req.push_token)
        except ValueError as exc:
            raise ValidationError(str(exc), code="invalid_push_token") from None

        device = await self._repo.get_device(cleaned_device_id)
        if device is None or device.user_id != user_id:
            raise NotFoundError(f"device {cleaned_device_id} not found")

        presence = await self._redis.get_presence(device.id)
        effective_mode = presence.mode_hint if presence is not None else device.mode_hint
        is_encrypted = bool(req.encrypted) or (effective_mode == "encrypted")

        # Strict E2EE redline: encrypted devices never persist session_id, title, agent, or todo metadata in Redis.
        record = {
            "user_id": user_id,
            "client_id": cleaned_client_id,
            "activity_id": cleaned_activity_id,
            "push_token": cleaned_token,
            "device_id": device.id,
            "session_id": None if is_encrypted else ((req.session_id or "").strip() or None),
            "encrypted": is_encrypted,
            "device_name": device.name or (req.device_name or "").strip(),
            "device_color": device.color or (req.device_color or "").strip() or None,
            "title": None if is_encrypted else ((req.title or "").strip() or None),
            "agent_id": None if is_encrypted else ((req.agent_id or "").strip() or None),
            "agent_name": None if is_encrypted else ((req.agent_name or "").strip() or None),
            "started_at_epoch": float(req.started_at_epoch or 0.0),
            "todo_done": 0 if is_encrypted else int(req.todo_done or 0),
            "todo_total": 0 if is_encrypted else int(req.todo_total or 0),
            "apns_environment": req.apns_environment,
            "updated_at": utc_now_iso(),
        }
        return await self._redis.upsert_live_activity(
            user_id=user_id,
            activity_id=cleaned_activity_id,
            record=record,
        )

    async def unregister_live_activity_token(
        self,
        *,
        user_id: str,
        activity_id: str,
    ) -> bool:
        cleaned = activity_id.strip()
        if not cleaned:
            raise ValidationError("activity_id must be non-empty")
        return await self._redis.delete_live_activity(user_id=user_id, activity_id=cleaned)

    async def notify_from_device(
        self,
        *,
        authenticated_device_id: str,
        req: PushNotificationRequest,
    ) -> PushNotificationAck:
        if req.device_id != authenticated_device_id:
            raise ForbiddenError("push device_id does not match authenticated device")
        device = await self._repo.get_device(authenticated_device_id)
        if device is None:
            raise NotFoundError(f"device {authenticated_device_id} not found")

        presence = await self._redis.get_presence(device.id)
        effective_mode = presence.mode_hint if presence is not None else device.mode_hint
        is_encrypted = effective_mode == "encrypted"

        device_color = resolve_device_color_id(device.id, device.color)
        if is_encrypted:
            # Strictly strip all content, agent, and session identifiers for encrypted devices.
            title = ENCRYPTED_PUSH_TITLE
            body: str | None = GENERIC_ENCRYPTED_ALERTS[req.event_type]
            session_id: str | None = None
            agent_id: str | None = None
            content_stripped = True
        else:
            title = (req.title or "").strip() or DEFAULT_NORMAL_TITLES[req.event_type]
            body = (req.body or "").strip() or None
            session_id = req.session_id
            agent_id = (req.agent_id or "").strip() or None
            content_stripped = False

        if self._dedup_window_seconds > 0:
            dedup_parts = (
                f"{device.user_id}:{device.id}:{req.event_type}"
                if is_encrypted
                else f"{device.user_id}:{device.id}:{req.event_type}:{session_id or ''}:{title}:{body or ''}"
            )
            dedup_key = hashlib.sha256(dedup_parts.encode("utf-8")).hexdigest()[:24]
            claimed = await self._redis.claim_push_dedup(
                dedup_key,
                ttl_seconds=self._dedup_window_seconds,
            )
            if not claimed:
                return PushNotificationAck(queued=0, content_stripped=content_stripped)

        # Recent local-notification projection: written even with no push
        # tokens, Live Activities or configured iOS route, so foreground /
        # background long-poll clients always have a source. One record per
        # deduplicated event; encrypted devices stay content-free.
        await self._record_recent_notification(
            user_id=device.user_id,
            device_id=device.id,
            event_type=req.event_type,
            title=title,
            body=body,
            session_id=session_id,
            agent_id=agent_id,
            encrypted=is_encrypted,
        )

        clients = await self._repo.list_push_clients_for_user(device.user_id)
        queued = 0
        for client in clients:
            if not client.push_token:
                continue
            job = {
                "job_id": f"push_{secrets.token_hex(10)}",
                "client_id": client.id,
                "platform": client.platform,
                "push_token": client.push_token,
                "device_id": device.id,
                "event_type": req.event_type,
                "encrypted_device": is_encrypted,
                "title": title,
                "body": body,
                "session_id": session_id,
                "agent_id": agent_id,
                "device_color": device_color,
                "attempt": 0,
                "created_at": utc_now_iso(),
            }
            await self._redis.enqueue_push_job(job)
            queued += 1

        live_activities = await self._redis.list_live_activities(
            user_id=device.user_id,
            device_id=device.id,
            session_id=None if is_encrypted else session_id,
        )
        for la in live_activities:
            la_token = str(la.get("push_token") or "").strip()
            if not la_token:
                continue
            la_encrypted = is_encrypted or bool(la.get("encrypted"))
            la_job = {
                "job_id": f"push_la_{secrets.token_hex(10)}",
                "client_id": str(la.get("client_id") or ""),
                "platform": "ios_live_activity",
                "push_token": la_token,
                "device_id": device.id,
                "event_type": req.event_type,
                "encrypted_device": la_encrypted,
                "title": ENCRYPTED_PUSH_TITLE if la_encrypted else title,
                "body": GENERIC_ENCRYPTED_ALERTS[req.event_type] if la_encrypted else body,
                "session_id": None if la_encrypted else session_id,
                "live_activity": {
                    "user_id": device.user_id,
                    "activity_id": str(la.get("activity_id") or ""),
                    "device_name": str(device.name or la.get("device_name") or ""),
                    "encrypted": la_encrypted,
                    "title": None if la_encrypted else la.get("title"),
                    "started_at_epoch": float(la.get("started_at_epoch") or 0.0),
                    "todo_done": 0 if la_encrypted else int(la.get("todo_done") or 0),
                    "todo_total": 0 if la_encrypted else int(la.get("todo_total") or 0),
                    "apns_environment": str(la.get("apns_environment") or "production"),
                },
                "attempt": 0,
                "created_at": utc_now_iso(),
            }
            await self._redis.enqueue_push_job(la_job)
            queued += 1

        return PushNotificationAck(queued=queued, content_stripped=content_stripped)

    async def _record_recent_notification(
        self,
        *,
        user_id: str,
        device_id: str,
        event_type: PushEventType,
        title: str,
        body: str | None,
        session_id: str | None,
        agent_id: str | None,
        encrypted: bool,
    ) -> None:
        record: dict[str, Any] = {
            "id": f"push:{event_type}:{secrets.token_hex(8)}",
            "type": event_type,
            "device_id": device_id,
            "encrypted": encrypted,
            "title": title,
            "preview": body,
            "summary": (
                GENERIC_ENCRYPTED_ALERTS[event_type] if encrypted else DEFAULT_NORMAL_SUMMARIES[event_type]
            ),
            "created_at": utc_now_iso(),
        }
        if not encrypted:
            if session_id:
                record["session_id"] = session_id
            if agent_id:
                record["agent_id"] = agent_id
        await self._redis.record_recent_push_notification(user_id=user_id, record=record)

    async def recent_notifications(
        self,
        *,
        user_id: str,
        wait_seconds: int = 0,
        known_raw: str | None = None,
        is_disconnected: Callable[[], Awaitable[bool]] | None = None,
    ) -> PushNotificationsResponse:
        """Return the newest-first recent notification projection, optionally long-polling.

        If the projection holds any id outside ``known_raw`` the response is
        immediate. Otherwise the call holds up to ``wait_seconds`` (clamped to
        0..25), re-reading Redis every ~0.45 s and returning early as soon as a
        new record appears; on timeout it returns the full current projection.
        ``is_disconnected`` is an optional async predicate (the HTTP route
        passes FastAPI's ``Request.is_disconnected``) checked around each poll
        so an abandoned client does not keep the hold alive.
        """
        hold = max(0, min(int(wait_seconds), PUSH_NOTIFICATIONS_MAX_WAIT_SECONDS))
        known = parse_known_notification_ids(known_raw)
        notifications = await self._redis.list_recent_push_notifications(user_id=user_id)
        if hold > 0 and not _has_unseen_notification(notifications, known):
            deadline = time.monotonic() + hold
            while True:
                if is_disconnected is not None and await is_disconnected():
                    break
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    break
                await asyncio.sleep(min(PUSH_NOTIFICATIONS_POLL_INTERVAL_SECONDS, remaining))
                if is_disconnected is not None and await is_disconnected():
                    break
                notifications = await self._redis.list_recent_push_notifications(user_id=user_id)
                if _has_unseen_notification(notifications, known):
                    break
        return PushNotificationsResponse(
            notifications=[PushNotificationRecord.model_validate(item) for item in notifications],
            server_time=utc_now_iso(),
        )
