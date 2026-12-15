"""Intake HTTP, Durable activity, and ack-events / poison consumer handlers."""

from __future__ import annotations

import hashlib
import json
import logging
import time
import uuid
from collections.abc import Callable
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from typing import Any, Protocol

from paging_core.auth import (
    AuthError,
    EntraCallerConfig,
    PayloadValidationError,
    parse_common_alert_schema,
    validate_aad_bearer_token,
)
from paging_core.channels import ChannelSender
from paging_core.crypto import DEDUP_KEY_RE, INSTANCE_ID_RE, SecretVersionStore, build_ack_url
from paging_core.redaction import (
    build_redacted_outbound_payload,
    extract_resource_alias,
)
from paging_core.storage import (
    ConflictError,
    ContentionExhaustedError,
    NotFoundError,
    PreconditionFailedError,
    TableStore,
    retry_etag_loop,
)

LEASE_FIVE_MINUTES = 300
LEASE_TEN_MINUTES = 600
EXPIRES_TWENTY_HOURS = 20 * 3600
EXPIRES_FOURTEEN_HOURS = 14 * 3600
TOMBSTONE_TTL_SECONDS = 300

logger = logging.getLogger(__name__)


class DurableClientProtocol(Protocol):
    def start_new(
        self, orchestrator_name: str, instance_id: str, client_input: dict[str, Any]
    ) -> None: ...

    def get_status(self, instance_id: str) -> str: ...

    def raise_event(self, instance_id: str, event_name: str, event_data: Any = None) -> None: ...

    def terminate(self, instance_id: str, reason: str) -> None: ...


class InstanceAlreadyExistsError(Exception):
    """Raised or mapped when Durable start_new sees an existing instance ID."""


@dataclass(frozen=True)
class HttpResult:
    status_code: int
    body: dict[str, Any]
    headers: dict[str, str] | None = None


@dataclass(frozen=True)
class IntakeConfig:
    entra_config: EntraCallerConfig
    allowed_subscription_ids: frozenset[str]
    canary_alert_rule_id: str
    ack_base_url: str


def compute_dedup_key(alert_rule: str, alert_target_ids: list[str]) -> str:
    canonical = json.dumps([alert_rule, sorted(alert_target_ids)], separators=(",", ":"))
    return hashlib.sha256(canonical.encode("utf-8")).hexdigest()


def generate_instance_id(dedup_key: str, now_ms: int | None = None) -> str:
    ts_ms = int(time.time() * 1000) if now_ms is None else now_ms
    return f"{dedup_key[:16]}-{ts_ms:013d}-{uuid.uuid4().hex}"


def _parse_iso_epoch(iso_str: str, fallback: int) -> int:
    if not iso_str:
        return fallback
    try:
        dt = datetime.fromisoformat(iso_str)
        return int(dt.timestamp())
    except ValueError:
        return fallback


def _extract_alert_rule_id(payload: dict[str, Any]) -> str:
    data = payload.get("data") or {}
    essentials = data.get("essentials") or {}
    ctx = data.get("alertContext") or {}
    custom = data.get("customProperties") or {}
    for candidate in (
        essentials.get("alertRuleId"),
        ctx.get("alertRuleId"),
        custom.get("canaryRuleId"),
    ):
        if isinstance(candidate, str) and candidate.strip():
            return candidate.strip()
    return ""


class IncidentLockManager:
    """Single-writer IncidentLocks and ResolvedTombstones coordinator."""

    def __init__(
        self,
        *,
        incident_locks: TableStore,
        resolved_tombstones: TableStore,
        ack_nonces: TableStore,
        on_call_schedule: TableStore,
        on_call_overrides: TableStore,
        durable_client: DurableClientProtocol,
        secret_store: SecretVersionStore,
        channel_sender: ChannelSender | Callable[[], ChannelSender],
        now_fn: Callable[[], int] = lambda: int(time.time()),
        sleep_fn: Callable[[float], None] = time.sleep,
    ) -> None:
        self.incident_locks = incident_locks
        self.resolved_tombstones = resolved_tombstones
        self.ack_nonces = ack_nonces
        self.on_call_schedule = on_call_schedule
        self.on_call_overrides = on_call_overrides
        self.durable = durable_client
        self.secret_store = secret_store
        self._channel_sender = channel_sender
        self.now_fn = now_fn
        self.sleep_fn = sleep_fn

    def _get_sender(self) -> ChannelSender:
        if callable(self._channel_sender) and not hasattr(self._channel_sender, "send"):
            self._channel_sender = self._channel_sender()
        return self._channel_sender  # type: ignore[return-value]

    def _upsert_tombstone_newer(self, dedup_key: str, resolved_epoch: int, now: int) -> None:
        """Upsert ResolvedTombstones keeping only newer resolvedDateTime via ETag guard."""
        expires = now + TOMBSTONE_TTL_SECONDS

        def _attempt() -> None:
            try:
                existing = self.resolved_tombstones.get_entity("tombstone", dedup_key)
            except NotFoundError:
                try:
                    self.resolved_tombstones.create_entity(
                        {
                            "PartitionKey": "tombstone",
                            "RowKey": dedup_key,
                            "resolvedAtEpoch": resolved_epoch,
                            "expiresAtUtc": expires,
                        }
                    )
                    return
                except ConflictError as exc:
                    raise PreconditionFailedError("Concurrent tombstone insert") from exc

            prev_resolved = int(existing.get("resolvedAtEpoch", 0))
            if resolved_epoch < prev_resolved and int(existing.get("expiresAtUtc", 0)) >= now:
                return
            self.resolved_tombstones.update_entity(
                {
                    "PartitionKey": "tombstone",
                    "RowKey": dedup_key,
                    "resolvedAtEpoch": max(resolved_epoch, prev_resolved),
                    "expiresAtUtc": expires,
                },
                existing["_etag"],
            )

        retry_etag_loop(_attempt, sleep_fn=self.sleep_fn)

    def _tombstone_blocks_fire(self, dedup_key: str, fired_epoch: int, now: int) -> int | None:
        try:
            row = self.resolved_tombstones.get_entity("tombstone", dedup_key)
        except NotFoundError:
            return None
        expires = int(row.get("expiresAtUtc", 0))
        resolved_epoch = int(row.get("resolvedAtEpoch", 0))
        if now <= expires and resolved_epoch >= fired_epoch:
            return resolved_epoch
        return None

    def _write_history(
        self,
        *,
        dedup_key: str,
        instance_id: str,
        reason: str,
        lock: dict[str, Any] | None = None,
        extra: dict[str, Any] | None = None,
    ) -> None:
        now = self.now_fn()
        row = {
            "PartitionKey": "history",
            "RowKey": f"{dedup_key}_{instance_id}",
            "dedupKey": dedup_key,
            "instanceId": instance_id,
            "reason": reason,
            "archivedAtUtc": now,
        }
        if lock:
            row["previousState"] = lock.get("state", "")
            row["createdAtUtc"] = lock.get("createdAtUtc", now)
        if extra:
            row.update(extra)
        self.incident_locks.upsert_no_etag(row)

    def archive_or_rotate_lock(
        self,
        *,
        dedup_key: str,
        expected_instance_id: str | None = None,
        reason: str,
        resolved_epoch: int | None = None,
        write_tombstone: bool = False,
        rotate_to_lock: dict[str, Any] | None = None,
    ) -> dict[str, Any] | None:
        """HTTP-callable helper: writes history first, optional tombstone, then ETag-deletes/swaps active."""

        def _attempt() -> dict[str, Any] | None:
            now = self.now_fn()
            try:
                lock = self.incident_locks.get_entity("active", dedup_key)
            except NotFoundError:
                return None
            if expected_instance_id and lock.get("instanceId") != expected_instance_id:
                return None

            self._write_history(
                dedup_key=dedup_key,
                instance_id=str(lock["instanceId"]),
                reason=reason,
                lock=lock,
            )

            eff_resolved = resolved_epoch
            if write_tombstone or lock.get("state") == "resolving":
                ts = eff_resolved or int(lock.get("resolvedAtEpoch", now))
                self._upsert_tombstone_newer(dedup_key, ts, now)

            if rotate_to_lock is not None:
                self.incident_locks.replace_entity(rotate_to_lock, lock["_etag"])
                return self.incident_locks.get_entity("active", dedup_key)

            self.incident_locks.delete_entity("active", dedup_key, lock["_etag"])
            return None

        return retry_etag_loop(_attempt, sleep_fn=self.sleep_fn)

    def _start_durable_idempotent(
        self, instance_id: str, orchestrator_input: dict[str, Any]
    ) -> None:
        try:
            self.durable.start_new("alert_escalation_orchestrator", instance_id, orchestrator_input)
        except InstanceAlreadyExistsError:
            return

    def _terminate_best_effort(self, instance_id: str, reason: str) -> None:
        try:
            self.durable.terminate(instance_id, reason)
        except Exception:  # noqa: BLE001 - best-effort termination during stale-lock rotation
            return

    def handle_alert_http(
        self,
        raw_body: bytes,
        headers: dict[str, str],
        cfg: IntakeConfig,
    ) -> HttpResult:
        try:
            validate_aad_bearer_token(headers, cfg.entra_config)
            payload = parse_common_alert_schema(raw_body, cfg.allowed_subscription_ids)
        except AuthError as exc:
            return HttpResult(exc.status_code, {"error": exc.message})
        except PayloadValidationError as exc:
            return HttpResult(exc.status_code, {"error": exc.message})

        essentials = payload["data"]["essentials"]
        alert_rule = essentials["alertRule"]
        alert_targets = essentials["alertTargetIDs"]
        dedup_key = compute_dedup_key(alert_rule, alert_targets)
        now = self.now_fn()

        # Dedicated canary archival without paging Primary or Durable orchestration.
        rule_id = _extract_alert_rule_id(payload)
        is_canary_rule = bool(
            cfg.canary_alert_rule_id and rule_id.lower() == cfg.canary_alert_rule_id.lower()
        )
        is_canary_name = alert_rule == "paging-canary" or (
            bool(cfg.canary_alert_rule_id)
            and cfg.canary_alert_rule_id.lower().endswith(f"/{alert_rule.lower()}")
        )
        if is_canary_rule or is_canary_name:
            if not is_canary_rule:
                return HttpResult(403, {"error": "Canary alertRuleId does not match pinned rule."})
            canary_instance = generate_instance_id(dedup_key, now * 1000)
            self._write_history(
                dedup_key=dedup_key,
                instance_id=canary_instance,
                reason="canary",
                extra={"alertRule": alert_rule},
            )
            return HttpResult(200, {"status": "canary_archived", "dedupKey": dedup_key})

        condition = essentials["monitorCondition"]
        fired_epoch = _parse_iso_epoch(essentials["firedDateTime"], now)

        try:
            if condition == "Resolved":
                resolved_epoch = _parse_iso_epoch(
                    str(essentials.get("resolvedDateTime") or essentials["firedDateTime"]),
                    now,
                )
                return self._handle_resolved(
                    dedup_key=dedup_key,
                    resolved_epoch=resolved_epoch,
                    now=now,
                )
            return self._handle_fired(
                dedup_key=dedup_key,
                fired_epoch=fired_epoch,
                payload=payload,
                now=now,
            )
        except ContentionExhaustedError:
            return HttpResult(
                429,
                {"error": "ETag contention retries exhausted."},
                headers={"Retry-After": "5"},
            )

    def _handle_fired(
        self,
        *,
        dedup_key: str,
        fired_epoch: int,
        payload: dict[str, Any],
        now: int,
    ) -> HttpResult:
        essentials = payload["data"]["essentials"]
        alert_id = essentials["alertId"]

        if self._tombstone_blocks_fire(dedup_key, fired_epoch, now) is not None:
            suppressed_id = generate_instance_id(dedup_key, now * 1000)
            self._write_history(
                dedup_key=dedup_key,
                instance_id=suppressed_id,
                reason="tombstone_suppressed",
            )
            return HttpResult(200, {"status": "suppressed_by_tombstone", "dedupKey": dedup_key})

        for _attempt in range(2):
            new_instance_id = generate_instance_id(dedup_key, now * 1000)
            new_lock = {
                "PartitionKey": "active",
                "RowKey": dedup_key,
                "state": "open",
                "instanceId": new_instance_id,
                "firstFiredEpoch": fired_epoch,
                "lastAlertId": alert_id,
                "createdAtUtc": now,
                "stateLeaseUntilUtc": now + LEASE_FIVE_MINUTES,
                "expiresAtUtc": now + EXPIRES_TWENTY_HOURS,
                "orchestrationStarted": False,
                "retriggerCount": 0,
            }
            try:
                etag = self.incident_locks.create_entity(new_lock)
                # Immediate post-insert tombstone re-check against concurrent Resolved race.
                resolved_ts = self._tombstone_blocks_fire(dedup_key, fired_epoch, now)
                if resolved_ts is not None:
                    self.archive_or_rotate_lock(
                        dedup_key=dedup_key,
                        expected_instance_id=new_instance_id,
                        reason="post_insert_tombstone",
                        resolved_epoch=resolved_ts,
                        write_tombstone=True,
                    )
                    return HttpResult(
                        200, {"status": "suppressed_post_insert", "dedupKey": dedup_key}
                    )

                orch_input = self._build_orchestrator_input(
                    dedup_key, new_instance_id, now, payload
                )
                try:
                    self._start_durable_idempotent(new_instance_id, orch_input)
                except Exception:  # noqa: BLE001 - retain active lock and emit 429 on any start_new outage
                    return HttpResult(
                        429,
                        {"error": "Durable start_new failed; active lock retained for retry."},
                        headers={"Retry-After": "5"},
                    )

                self._mark_started_and_refresh_lease(
                    dedup_key, new_instance_id, etag, now + LEASE_TEN_MINUTES
                )
                return HttpResult(
                    202,
                    {"status": "accepted", "dedupKey": dedup_key, "instanceId": new_instance_id},
                )
            except ConflictError:
                try:
                    existing = self.incident_locks.get_entity("active", dedup_key)
                except NotFoundError:
                    continue

                if existing.get("state") == "resolving" and now <= int(
                    existing.get("stateLeaseUntilUtc", 0)
                ):
                    return HttpResult(202, {"status": "resolving_noop", "dedupKey": dedup_key})

                runtime_status = self.durable.get_status(str(existing["instanceId"]))
                lease_expired = now > int(existing.get("stateLeaseUntilUtc", 0))
                should_rotate = lease_expired and (
                    now > int(existing.get("expiresAtUtc", 0))
                    or existing.get("state") == "resolving"
                    or runtime_status in ("Failed", "Terminated", "Completed", "NotFound")
                )

                if should_rotate:
                    old_instance = str(existing["instanceId"])
                    self._terminate_best_effort(old_instance, "stale_lock_rotated")
                    rotated = self.archive_or_rotate_lock(
                        dedup_key=dedup_key,
                        expected_instance_id=old_instance,
                        reason="rotated_stale_lock",
                        write_tombstone=(existing.get("state") == "resolving"),
                        rotate_to_lock=new_lock,
                    )
                    if rotated is None:
                        continue
                    resolved_ts = self._tombstone_blocks_fire(dedup_key, fired_epoch, now)
                    if resolved_ts is not None:
                        self.archive_or_rotate_lock(
                            dedup_key=dedup_key,
                            expected_instance_id=new_instance_id,
                            reason="post_rotate_tombstone",
                            resolved_epoch=resolved_ts,
                            write_tombstone=True,
                        )
                        return HttpResult(
                            200, {"status": "suppressed_post_rotate", "dedupKey": dedup_key}
                        )
                    orch_input = self._build_orchestrator_input(
                        dedup_key, new_instance_id, now, payload
                    )
                    try:
                        self._start_durable_idempotent(new_instance_id, orch_input)
                    except Exception:  # noqa: BLE001 - retain rotated lock and emit 429 on start_new outage
                        return HttpResult(
                            429,
                            {"error": "Durable start_new failed after lock rotation."},
                            headers={"Retry-After": "5"},
                        )
                    self._mark_started_and_refresh_lease(
                        dedup_key, new_instance_id, rotated["_etag"], now + LEASE_TEN_MINUTES
                    )
                    return HttpResult(
                        202,
                        {
                            "status": "accepted_rotated",
                            "dedupKey": dedup_key,
                            "instanceId": new_instance_id,
                        },
                    )

                # Active lock within lease/startup grace: avoid restarting while Durable is still Pending.
                existing_id = str(existing["instanceId"])
                if runtime_status == "NotFound" and not bool(
                    existing.get("orchestrationStarted", False)
                ):
                    orch_input = self._build_orchestrator_input(
                        dedup_key, existing_id, int(existing.get("createdAtUtc", now)), payload
                    )
                    try:
                        self._start_durable_idempotent(existing_id, orch_input)
                    except Exception:  # noqa: BLE001 - retain active lock and emit 429 on recovery failure
                        return HttpResult(
                            429,
                            {"error": "Durable recovery start_new failed."},
                            headers={"Retry-After": "5"},
                        )

                def _bump_retrigger(target_id: str = existing_id) -> None:
                    cur = self.incident_locks.get_entity("active", dedup_key)
                    if cur.get("instanceId") != target_id:
                        return
                    self.incident_locks.update_entity(
                        {
                            "PartitionKey": "active",
                            "RowKey": dedup_key,
                            "lastAlertId": alert_id,
                            "orchestrationStarted": True,
                            "retriggerCount": int(cur.get("retriggerCount", 0)) + 1,
                        },
                        cur["_etag"],
                    )

                retry_etag_loop(_bump_retrigger, sleep_fn=self.sleep_fn)
                return HttpResult(
                    202,
                    {"status": "deduplicated", "dedupKey": dedup_key, "instanceId": existing_id},
                )

        raise ContentionExhaustedError("409->404 retry exhausted.")

    def _mark_started_and_refresh_lease(
        self, dedup_key: str, instance_id: str, initial_etag: str, new_lease: int
    ) -> None:
        first_try = True
        patch = {
            "PartitionKey": "active",
            "RowKey": dedup_key,
            "orchestrationStarted": True,
            "stateLeaseUntilUtc": new_lease,
        }

        def _update() -> None:
            nonlocal first_try
            if first_try:
                first_try = False
                try:
                    self.incident_locks.update_entity(patch, initial_etag)
                    return
                except NotFoundError:
                    return
            try:
                cur = self.incident_locks.get_entity("active", dedup_key)
            except NotFoundError:
                return
            if cur.get("instanceId") != instance_id:
                return
            self.incident_locks.update_entity(patch, cur["_etag"])

        retry_etag_loop(_update, sleep_fn=self.sleep_fn)

    def _handle_resolved(
        self,
        *,
        dedup_key: str,
        resolved_epoch: int,
        now: int,
    ) -> HttpResult:
        try:
            lock = self.incident_locks.get_entity("active", dedup_key)
        except NotFoundError:
            self._upsert_tombstone_newer(dedup_key, resolved_epoch, now)
            return HttpResult(200, {"status": "tombstoned_missing_active", "dedupKey": dedup_key})

        if resolved_epoch < int(lock.get("firstFiredEpoch", 0)):
            return HttpResult(200, {"status": "stale_resolved_noop", "dedupKey": dedup_key})

        target_instance_id = str(lock["instanceId"])

        def _mark_resolving() -> dict[str, Any] | None:
            try:
                cur = self.incident_locks.get_entity("active", dedup_key)
            except NotFoundError:
                return None
            if cur.get("instanceId") != target_instance_id:
                return None
            self.incident_locks.update_entity(
                {
                    "PartitionKey": "active",
                    "RowKey": dedup_key,
                    "state": "resolving",
                    "resolvedAtEpoch": resolved_epoch,
                    "stateLeaseUntilUtc": now + LEASE_FIVE_MINUTES,
                },
                cur["_etag"],
            )
            return cur

        marked = retry_etag_loop(_mark_resolving, sleep_fn=self.sleep_fn)
        if marked is None:
            self._upsert_tombstone_newer(dedup_key, resolved_epoch, now)
            return HttpResult(200, {"status": "tombstoned_concurrent", "dedupKey": dedup_key})

        raised = False
        status = self.durable.get_status(target_instance_id)
        if status in ("Running", "Pending"):
            for attempt in range(3):
                try:
                    self.durable.raise_event(
                        target_instance_id,
                        "Resolved",
                        {"resolvedAtEpoch": resolved_epoch},
                    )
                    raised = True
                    break
                except Exception:  # noqa: BLE001 - retry raise_event up to 3 times before HTTP fallback
                    if attempt < 2:
                        self.sleep_fn(0.05)

        if not raised:
            # Never strand active in resolving when orchestration is not Running/Pending or raise_event fails.
            self.archive_or_rotate_lock(
                dedup_key=dedup_key,
                expected_instance_id=target_instance_id,
                reason="resolved_http_fallback",
                resolved_epoch=resolved_epoch,
                write_tombstone=True,
            )

        return HttpResult(
            202, {"status": "resolving", "dedupKey": dedup_key, "instanceId": target_instance_id}
        )

    def _build_orchestrator_input(
        self,
        dedup_key: str,
        instance_id: str,
        created_at: int,
        payload: dict[str, Any],
    ) -> dict[str, Any]:
        essentials = payload["data"]["essentials"]
        targets = essentials["alertTargetIDs"]
        return {
            "dedupKey": dedup_key,
            "instanceId": instance_id,
            "createdAtUtc": created_at,
            "ackExpEpoch": created_at + (18 * 3600),
            "severity": essentials["severity"],
            "monitorCondition": essentials["monitorCondition"],
            "firedAtUtc": essentials["firedDateTime"],
            "ruleLabel": essentials["alertRule"],
            "resourceAlias": extract_resource_alias(targets[0]),
        }

    # -----------------------------------------------------------------------------------------
    # Durable Activities

    def check_active_lock(self, dedup_key: str, expected_instance_id: str) -> dict[str, Any]:
        try:
            lock = self.incident_locks.get_entity("active", dedup_key)
        except NotFoundError:
            return {"status": "missing"}
        if lock.get("instanceId") != expected_instance_id:
            return {"status": "mismatch"}
        return {"status": "ok", "state": lock.get("state", "open")}

    def archive_and_clear_lock(
        self,
        *,
        dedup_key: str,
        expected_instance_id: str,
        reason: str,
        caller_stage: str = "normal",
    ) -> str:
        """Durable activity: commits history first, respects state == acked on 16h timer."""

        def _attempt() -> str:
            now = self.now_fn()
            try:
                lock = self.incident_locks.get_entity("active", dedup_key)
            except NotFoundError:
                return "missing"
            if lock.get("instanceId") != expected_instance_id:
                return "mismatch"
            if caller_stage == "timer_16h" and lock.get("state") == "acked":
                return "acked"

            self._write_history(
                dedup_key=dedup_key,
                instance_id=expected_instance_id,
                reason=reason,
                lock=lock,
            )
            if lock.get("state") == "resolving":
                self._upsert_tombstone_newer(
                    dedup_key,
                    int(lock.get("resolvedAtEpoch", now)),
                    now,
                )
            self.incident_locks.delete_entity("active", dedup_key, lock["_etag"])
            return "archived"

        return retry_etag_loop(_attempt, sleep_fn=self.sleep_fn)

    def mark_escalated_max(self, dedup_key: str, expected_instance_id: str) -> str:
        def _attempt() -> str:
            try:
                lock = self.incident_locks.get_entity("active", dedup_key)
            except NotFoundError:
                return "missing"
            if lock.get("instanceId") != expected_instance_id:
                return "mismatch"
            if lock.get("state") in ("acked", "resolving"):
                return str(lock["state"])
            created_at = int(lock.get("createdAtUtc", self.now_fn()))
            self.incident_locks.update_entity(
                {
                    "PartitionKey": "active",
                    "RowKey": dedup_key,
                    "state": "escalated_max",
                    "expiresAtUtc": created_at + EXPIRES_TWENTY_HOURS,
                },
                lock["_etag"],
            )
            return "escalated_max"

        return retry_etag_loop(_attempt, sleep_fn=self.sleep_fn)

    def resolve_oncall_recipient(self, tier: str) -> str:
        """Read OnCallOverrides first, then OnCallSchedule from stpagingops."""
        try:
            ovr = self.on_call_overrides.get_entity("override", tier)
            if int(ovr.get("expiresAtUtc", 0)) > self.now_fn() and ovr.get("recipient"):
                return str(ovr["recipient"])
        except NotFoundError:
            pass
        try:
            sched = self.on_call_schedule.get_entity("schedule", tier)
            if sched.get("recipient"):
                return str(sched["recipient"])
        except NotFoundError:
            pass
        return f"oncall-{tier}"

    def send_page(self, orch_input: dict[str, Any], tier: str, ack_base_url: str) -> dict[str, str]:
        recipient = self.resolve_oncall_recipient(tier)
        ack_url = build_ack_url(
            ack_base_url=ack_base_url,
            store=self.secret_store,
            dedup_key=orch_input["dedupKey"],
            instance_id=orch_input["instanceId"],
            exp=int(orch_input["ackExpEpoch"]),
            nonce=uuid.uuid4().hex,
        )
        redacted = build_redacted_outbound_payload(
            incident_ref=orch_input["instanceId"],
            severity=orch_input["severity"],
            monitor_condition=orch_input["monitorCondition"],
            fired_at_utc=orch_input["firedAtUtc"],
            rule_label=orch_input["ruleLabel"],
            resource_alias=orch_input["resourceAlias"],
            ack_url=ack_url,
            expected_ack_prefix=f"{ack_base_url.rstrip('/')}/api/ack?",
        )
        self._get_sender().send(recipient=recipient, payload=redacted, tier=tier)
        return redacted

    # -----------------------------------------------------------------------------------------
    # ack-events and ack-events-poison Queue Consumers

    def handle_ack_event(self, message: dict[str, Any]) -> str:
        """Commit state='acked' BEFORE raise_event('Ack'), then mark AckNonces consumed."""
        dedup_key = str(message["dedupKey"])
        instance_id = str(message["instanceId"])
        nonce = str(message["nonce"])
        acked_by = str(message["ackedByOid"])
        acked_at = int(message["ackedAtUtc"])

        def _commit_ack() -> str:
            now = self.now_fn()
            try:
                lock = self.incident_locks.get_entity("active", dedup_key)
            except NotFoundError:
                return "stale_missing"
            if lock.get("instanceId") != instance_id:
                return "stale_mismatch"

            state = lock.get("state")
            if state in ("open", "escalated_max"):
                self.incident_locks.update_entity(
                    {
                        "PartitionKey": "active",
                        "RowKey": dedup_key,
                        "state": "acked",
                        "ackedByOid": acked_by,
                        "ackedAtUtc": acked_at,
                        "expiresAtUtc": now + EXPIRES_FOURTEEN_HOURS,
                    },
                    lock["_etag"],
                )
                return "committed"
            if state == "acked":
                return "already_acked"
            return "stale_state"

        outcome = retry_etag_loop(_commit_ack, sleep_fn=self.sleep_fn)
        if outcome in ("stale_missing", "stale_mismatch", "stale_state"):
            return outcome

        if outcome == "already_acked":
            try:
                nonce_row = self.ack_nonces.get_entity("nonce", nonce)
                if nonce_row.get("status") == "consumed":
                    return "already_consumed"
            except NotFoundError:
                return "stale_missing_nonce"

        self.durable.raise_event(
            instance_id,
            "Ack",
            {"ackedByOid": acked_by, "ackedAtUtc": acked_at},
        )
        self._mark_nonce_consumed(nonce)
        return "acked"

    def _mark_nonce_consumed(self, nonce: str) -> None:
        def _update() -> None:
            try:
                row = self.ack_nonces.get_entity("nonce", nonce)
            except NotFoundError:
                return
            if row.get("status") == "consumed":
                return
            self.ack_nonces.update_entity(
                {"PartitionKey": "nonce", "RowKey": nonce, "status": "consumed"},
                row["_etag"],
            )

        retry_etag_loop(_update, sleep_fn=self.sleep_fn)

    def handle_ack_poison_event(self, message: dict[str, Any], ack_base_url: str) -> str:
        """Re-drive Ack if state=='acked' & nonce != consumed; else record poison row + alert."""
        dedup_key = str(message.get("dedupKey", "unknown"))
        instance_id = str(message.get("instanceId", "unknown"))
        nonce = str(message.get("nonce", ""))

        try:
            lock = self.incident_locks.get_entity("active", dedup_key)
        except NotFoundError:
            lock = None

        if lock and lock.get("instanceId") == instance_id and lock.get("state") == "acked":
            try:
                nonce_row = self.ack_nonces.get_entity("nonce", nonce)
            except NotFoundError:
                nonce_row = None
            if nonce_row and nonce_row.get("status") != "consumed":
                try:
                    self.durable.raise_event(
                        instance_id,
                        "Ack",
                        {"ackedByOid": message.get("ackedByOid", ""), "recoveredFromPoison": True},
                    )
                    self._mark_nonce_consumed(nonce)
                    return "recovered"
                except Exception as exc:  # noqa: BLE001 - fall through to PartitionKey=poison archival when orchestration is dead
                    logger.warning(
                        "Ack re-drive failed for %s; archiving poison row: %s", instance_id, exc
                    )

        now = self.now_fn()
        self.incident_locks.upsert_no_etag(
            {
                "PartitionKey": "poison",
                "RowKey": f"{dedup_key}_{instance_id}",
                "dedupKey": dedup_key,
                "instanceId": instance_id,
                "nonce": nonce,
                "recordedAtUtc": now,
            }
        )
        safe_dedup = dedup_key if DEDUP_KEY_RE.fullmatch(dedup_key) else "0" * 64
        safe_inst = (
            instance_id
            if INSTANCE_ID_RE.fullmatch(instance_id)
            else f"{'0' * 16}-{now * 1000:013d}-{'0' * 32}"
        )
        ack_url = build_ack_url(
            ack_base_url=ack_base_url,
            store=self.secret_store,
            dedup_key=safe_dedup,
            instance_id=safe_inst,
            exp=now + 3600,
            nonce=uuid.uuid4().hex,
        )
        redacted = build_redacted_outbound_payload(
            incident_ref=safe_inst,
            severity="Sev1",
            monitor_condition="Fired",
            fired_at_utc=datetime.fromtimestamp(now, tz=UTC).strftime("%Y-%m-%dT%H:%M:%SZ"),
            rule_label="ack-events-poison",
            resource_alias="func-paging-intake",
            ack_url=ack_url,
            expected_ack_prefix=f"{ack_base_url.rstrip('/')}/api/ack?",
        )
        self._get_sender().send(recipient="operator", payload=redacted, tier="poison")
        return "archived_poison"


ESCALATION_BACKOFF_MINUTES = (10, 15, 10, 15, 10, 15)


def _wait_post_ack(context: Any, dedup_key: str, instance_id: str):
    lock_state = yield context.call_activity(
        "check_active_lock_activity",
        {"dedupKey": dedup_key, "instanceId": instance_id},
    )
    if lock_state.get("status") != "ok":
        return "aborted"
    if lock_state.get("state") == "resolving":
        yield context.call_activity(
            "archive_and_clear_lock_activity",
            {"dedupKey": dedup_key, "instanceId": instance_id, "reason": "resolved_post_ack"},
        )
        return "archived"

    resolved_evt = context.wait_for_external_event("Resolved")
    ack_timer = context.create_timer(context.current_utc_datetime + timedelta(hours=12))
    winner = yield context.task_any([resolved_evt, ack_timer])
    if winner == resolved_evt:
        ack_timer.cancel()
        reason = "resolved_post_ack"
    else:
        reason = "ack_12h_timeout"
    yield context.call_activity(
        "archive_and_clear_lock_activity",
        {"dedupKey": dedup_key, "instanceId": instance_id, "reason": reason},
    )
    return reason


def run_escalation_orchestration(context: Any):
    """Durable orchestrator implementing Steps 1-4 (Primary, 6x Secondary backoff, 16h/12h waits)."""
    payload: dict[str, Any] = context.get_input()
    dedup_key = str(payload["dedupKey"])
    instance_id = str(payload["instanceId"])

    # Step 1: check active lock before paging Primary.
    lock_state = yield context.call_activity(
        "check_active_lock_activity",
        {"dedupKey": dedup_key, "instanceId": instance_id},
    )
    if lock_state.get("status") != "ok":
        return "aborted"
    if lock_state.get("state") == "resolving":
        yield context.call_activity(
            "archive_and_clear_lock_activity",
            {"dedupKey": dedup_key, "instanceId": instance_id, "reason": "resolved_step1"},
        )
        return "resolved_step1"
    if lock_state.get("state") == "acked":
        return (yield from _wait_post_ack(context, dedup_key, instance_id))

    # Step 2: page Primary.
    yield context.call_activity("send_page_activity", {"input": payload, "tier": "primary"})

    # Step 3: wait for Ack, Resolved, or 10m timer.
    ack_evt = context.wait_for_external_event("Ack")
    resolved_evt = context.wait_for_external_event("Resolved")
    t_initial = context.create_timer(context.current_utc_datetime + timedelta(minutes=10))
    winner = yield context.task_any([ack_evt, resolved_evt, t_initial])
    if winner == resolved_evt:
        t_initial.cancel()
        yield context.call_activity(
            "archive_and_clear_lock_activity",
            {"dedupKey": dedup_key, "instanceId": instance_id, "reason": "resolved_step3"},
        )
        return "resolved_step3"
    if winner == ack_evt:
        t_initial.cancel()
        return (yield from _wait_post_ack(context, dedup_key, instance_id))

    # Step 4: page Secondary on 10m -> 15m backoff up to 6 cycles.
    for cycle_idx, minutes in enumerate(ESCALATION_BACKOFF_MINUTES):
        lock_state = yield context.call_activity(
            "check_active_lock_activity",
            {"dedupKey": dedup_key, "instanceId": instance_id},
        )
        if lock_state.get("status") != "ok":
            return "aborted"
        if lock_state.get("state") == "resolving":
            yield context.call_activity(
                "archive_and_clear_lock_activity",
                {
                    "dedupKey": dedup_key,
                    "instanceId": instance_id,
                    "reason": f"resolved_cycle_{cycle_idx}",
                },
            )
            return "resolved_step4"
        if lock_state.get("state") == "acked":
            return (yield from _wait_post_ack(context, dedup_key, instance_id))

        yield context.call_activity("send_page_activity", {"input": payload, "tier": "secondary"})
        ack_evt = context.wait_for_external_event("Ack")
        resolved_evt = context.wait_for_external_event("Resolved")
        t_cycle = context.create_timer(context.current_utc_datetime + timedelta(minutes=minutes))
        winner = yield context.task_any([ack_evt, resolved_evt, t_cycle])
        if winner == resolved_evt:
            t_cycle.cancel()
            yield context.call_activity(
                "archive_and_clear_lock_activity",
                {
                    "dedupKey": dedup_key,
                    "instanceId": instance_id,
                    "reason": f"resolved_cycle_{cycle_idx}",
                },
            )
            return "resolved_step4"
        if winner == ack_evt:
            t_cycle.cancel()
            return (yield from _wait_post_ack(context, dedup_key, instance_id))

    # 6 cycles expired unacknowledged: mark escalated_max and wait up to 16h.
    max_state = yield context.call_activity(
        "mark_escalated_max_activity",
        {"dedupKey": dedup_key, "instanceId": instance_id},
    )
    if max_state in ("missing", "mismatch"):
        return "aborted"
    if max_state == "acked":
        return (yield from _wait_post_ack(context, dedup_key, instance_id))
    if max_state == "resolving":
        yield context.call_activity(
            "archive_and_clear_lock_activity",
            {"dedupKey": dedup_key, "instanceId": instance_id, "reason": "resolved_before_max"},
        )
        return "resolved_before_max"

    ack_evt = context.wait_for_external_event("Ack")
    resolved_evt = context.wait_for_external_event("Resolved")
    t_16h = context.create_timer(context.current_utc_datetime + timedelta(hours=16))
    winner = yield context.task_any([ack_evt, resolved_evt, t_16h])
    if winner == resolved_evt:
        t_16h.cancel()
        yield context.call_activity(
            "archive_and_clear_lock_activity",
            {"dedupKey": dedup_key, "instanceId": instance_id, "reason": "resolved_escalated_max"},
        )
        return "resolved_escalated_max"
    if winner == ack_evt:
        t_16h.cancel()
        return (yield from _wait_post_ack(context, dedup_key, instance_id))

    outcome = yield context.call_activity(
        "archive_and_clear_lock_activity",
        {
            "dedupKey": dedup_key,
            "instanceId": instance_id,
            "reason": "max_16h_timeout",
            "callerStage": "timer_16h",
        },
    )
    if outcome == "acked":
        return (yield from _wait_post_ack(context, dedup_key, instance_id))
    return outcome
