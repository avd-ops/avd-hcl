"""Strictly OSS private authenticated notification channel senders."""

from __future__ import annotations

import json
import uuid
from dataclasses import dataclass
from typing import Protocol

import httpx


class ChannelDeliveryError(RuntimeError):
    """Raised when an outbound OSS channel rejects or fails delivery."""


class ChannelSender(Protocol):
    def send(
        self,
        *,
        recipient: str,
        payload: dict[str, str],
        tier: str,
    ) -> None: ...


def format_plain_alert_text(payload: dict[str, str], recipient: str, tier: str) -> str:
    return (
        f"[{tier.upper()}] {payload['severity']} {payload['monitorCondition']} | "
        f"rule={payload['ruleLabel']} | resource={payload['resourceAlias']} | "
        f"ref={payload['incidentRef']} | at={payload['firedAtUtc']} | "
        f"oncall={recipient} | ack={payload['ackUrl']}"
    )


@dataclass
class OssChannelConfig:
    channel_type: str  # mattermost | matrix | zulip | ntfy | none
    endpoint_url: str = ""
    bearer_token: str = ""
    room_or_topic: str = ""
    zulip_email: str = ""
    zulip_stream: str = "alerts"


class HttpxOssChannelSender:
    """Delivers redacted JSON-only alerts to private authenticated OSS endpoints."""

    def __init__(
        self,
        config: OssChannelConfig,
        *,
        client: httpx.Client | None = None,
        timeout_seconds: float = 5.0,
    ) -> None:
        self._cfg = config
        self._client = client or httpx.Client(timeout=timeout_seconds)

    def send(
        self,
        *,
        recipient: str,
        payload: dict[str, str],
        tier: str,
    ) -> None:
        ctype = self._cfg.channel_type.lower()
        if ctype == "none":
            return

        text = format_plain_alert_text(payload, recipient, tier)

        if ctype == "ntfy":
            # Self-hosted ntfy: strictly JSON-body publishing + bearer auth (never public/unauthenticated).
            if (
                not self._cfg.bearer_token
                or not self._cfg.endpoint_url
                or not self._cfg.room_or_topic
            ):
                raise ChannelDeliveryError(
                    "ntfy requires endpoint_url, room_or_topic, and bearer_token."
                )
            body = {
                "topic": self._cfg.room_or_topic,
                "title": f"[{payload['severity']}] {payload['ruleLabel']}",
                "message": text,
                "priority": 5 if payload["severity"] in ("Sev0", "Sev1") else 4,
                "click": payload["ackUrl"],
                "tags": [
                    "rotating_light"
                    if payload["monitorCondition"] == "Fired"
                    else "white_check_mark"
                ],
            }
            resp = self._client.post(
                self._cfg.endpoint_url.rstrip("/"),
                headers={
                    "Authorization": f"Bearer {self._cfg.bearer_token}",
                    "Content-Type": "application/json",
                },
                content=json.dumps(body, separators=(",", ":")),
            )
            _raise_for_status(resp, "ntfy")
            return

        if ctype == "matrix":
            # Matrix Client-Server API: plain m.text only (formatted_body HTML explicitly disabled).
            if (
                not self._cfg.bearer_token
                or not self._cfg.endpoint_url
                or not self._cfg.room_or_topic
            ):
                raise ChannelDeliveryError(
                    "matrix requires endpoint_url, room_or_topic, and bearer_token."
                )
            txn_id = uuid.uuid4().hex
            url = (
                f"{self._cfg.endpoint_url.rstrip('/')}/_matrix/client/v3/rooms/"
                f"{self._cfg.room_or_topic}/send/m.room.message/{txn_id}"
            )
            body = {
                "msgtype": "m.text",
                "body": text,
            }
            resp = self._client.put(
                url,
                headers={
                    "Authorization": f"Bearer {self._cfg.bearer_token}",
                    "Content-Type": "application/json",
                },
                content=json.dumps(body, separators=(",", ":")),
            )
            _raise_for_status(resp, "matrix")
            return

        if ctype == "mattermost":
            if not self._cfg.endpoint_url:
                raise ChannelDeliveryError("mattermost requires endpoint_url.")
            headers = {"Content-Type": "application/json"}
            if self._cfg.bearer_token:
                headers["Authorization"] = f"Bearer {self._cfg.bearer_token}"
            body = {
                "username": "avd-paging",
                "text": text,
            }
            resp = self._client.post(
                self._cfg.endpoint_url,
                headers=headers,
                content=json.dumps(body, separators=(",", ":")),
            )
            _raise_for_status(resp, "mattermost")
            return

        if ctype == "zulip":
            if (
                not self._cfg.endpoint_url
                or not self._cfg.zulip_email
                or not self._cfg.bearer_token
            ):
                raise ChannelDeliveryError(
                    "zulip requires endpoint_url, zulip_email, and bearer_token."
                )
            resp = self._client.post(
                f"{self._cfg.endpoint_url.rstrip('/')}/api/v1/messages",
                auth=(self._cfg.zulip_email, self._cfg.bearer_token),
                data={
                    "type": "stream",
                    "to": self._cfg.zulip_stream,
                    "topic": f"incident-{payload['incidentRef'][:16]}",
                    "content": text,
                },
            )
            _raise_for_status(resp, "zulip")
            return

        raise ChannelDeliveryError(f"Unsupported OSS channel_type: {self._cfg.channel_type}")


def _raise_for_status(resp: httpx.Response, channel: str) -> None:
    if resp.status_code >= 400:
        raise ChannelDeliveryError(f"{channel} returned HTTP {resp.status_code}")
