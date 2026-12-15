"""Two-step Ack handlers (GET /api/ack read-only HTML + POST /api/ack nonce/queue commit)."""

from __future__ import annotations

import html
import time
from collections.abc import Callable
from dataclasses import dataclass
from http.cookies import CookieError, SimpleCookie
from urllib.parse import parse_qs

from paging_core.auth import AuthError, EasyAuthConfig, validate_easy_auth_responder
from paging_core.crypto import (
    SecretAccessError,
    SecretVersionStore,
    sign_csrf_token,
    verify_ack_params,
    verify_csrf_token,
)
from paging_core.storage import (
    ConflictError,
    ContentionExhaustedError,
    NotFoundError,
    PreconditionFailedError,
    QueueStore,
    TableStore,
    retry_etag_loop,
)

CSRF_COOKIE_NAME = "paging_ack_csrf"
PENDING_NONCE_LEASE_SECONDS = 60
STRICT_CSP = "default-src 'none'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'"


@dataclass(frozen=True)
class AckResponse:
    status_code: int
    body: str
    content_type: str = "text/plain; charset=utf-8"
    headers: dict[str, str] | None = None


def _security_headers(extra: dict[str, str] | None = None) -> dict[str, str]:
    base = {
        "Content-Security-Policy": STRICT_CSP,
        "X-Frame-Options": "DENY",
        "X-Content-Type-Options": "nosniff",
        "Referrer-Policy": "no-referrer",
        "Cache-Control": "no-store",
    }
    if extra:
        base.update(extra)
    return base


def _parse_cookie(headers: dict[str, str], name: str) -> str:
    lowered = {k.lower(): v for k, v in headers.items()}
    raw = lowered.get("cookie", "")
    if not raw:
        return ""
    cookie = SimpleCookie()
    try:
        cookie.load(raw)
    except CookieError:
        return ""
    morsel = cookie.get(name)
    return morsel.value if morsel else ""


class AckService:
    """Stateless CSRF + single-use AckNonces + ack-events enqueue coordinator."""

    def __init__(
        self,
        *,
        easy_auth_config: EasyAuthConfig,
        secret_store: SecretVersionStore,
        incident_locks: TableStore,
        ack_nonces: TableStore,
        ack_events_queue: QueueStore,
        now_fn: Callable[[], int] = lambda: int(time.time()),
        sleep_fn: Callable[[float], None] = time.sleep,
    ) -> None:
        self.easy_auth_config = easy_auth_config
        self.secret_store = secret_store
        self.incident_locks = incident_locks
        self.ack_nonces = ack_nonces
        self.ack_events_queue = ack_events_queue
        self.now_fn = now_fn
        self.sleep_fn = sleep_fn

    def handle_get(self, query_params: dict[str, str], headers: dict[str, str]) -> AckResponse:
        """Strictly read-only GET /api/ack: verifies HMAC + exp and emits CSRF-bound form."""
        try:
            principal = validate_easy_auth_responder(headers, self.easy_auth_config)
        except AuthError as exc:
            return AckResponse(exc.status_code, exc.message, headers=_security_headers())

        dedup_key = query_params.get("dedupKey", "")
        instance_id = query_params.get("instanceId", "")
        kid = query_params.get("kid", "")
        exp = query_params.get("exp", "")
        nonce = query_params.get("nonce", "")
        sig = query_params.get("sig", "")
        now = self.now_fn()

        try:
            exp_int = verify_ack_params(
                store=self.secret_store,
                dedup_key=dedup_key,
                instance_id=instance_id,
                kid=kid,
                exp=exp,
                nonce=nonce,
                sig=sig,
                now_epoch=now,
            )
            csrf_kid, csrf_exp_str, _, csrf_sig = sign_csrf_token(
                store=self.secret_store,
                oid=principal["oid"],
                instance_id=instance_id,
                ack_exp=exp_int,
                now_epoch=now,
            )
        except (ValueError, SecretAccessError) as exc:
            return AckResponse(
                400, f"Invalid acknowledgment link: {exc}", headers=_security_headers()
            )

        body = (
            "<!DOCTYPE html><html lang='en'><head><meta charset='utf-8'>"
            "<title>Acknowledge Alert</title></head><body>"
            "<h1>Confirm Alert Acknowledgment</h1>"
            f"<p>Incident: <code>{html.escape(instance_id)}</code></p>"
            "<form method='post' action='/api/ack'>"
            f"<input type='hidden' name='dedupKey' value='{html.escape(dedup_key)}'>"
            f"<input type='hidden' name='instanceId' value='{html.escape(instance_id)}'>"
            f"<input type='hidden' name='kid' value='{html.escape(kid)}'>"
            f"<input type='hidden' name='exp' value='{html.escape(exp)}'>"
            f"<input type='hidden' name='nonce' value='{html.escape(nonce)}'>"
            f"<input type='hidden' name='sig' value='{html.escape(sig)}'>"
            f"<input type='hidden' name='csrfKid' value='{html.escape(csrf_kid)}'>"
            f"<input type='hidden' name='csrfExp' value='{html.escape(csrf_exp_str)}'>"
            f"<input type='hidden' name='csrfToken' value='{html.escape(csrf_sig)}'>"
            "<button type='submit'>Acknowledge Incident</button>"
            "</form></body></html>"
        )
        cookie_val = f"{CSRF_COOKIE_NAME}={csrf_sig}; HttpOnly; SameSite=Lax; Secure; Path=/api/ack; Max-Age=3600"
        return AckResponse(
            200,
            body,
            content_type="text/html; charset=utf-8",
            headers=_security_headers({"Set-Cookie": cookie_val}),
        )

    def handle_post(self, raw_body: bytes, headers: dict[str, str]) -> AckResponse:
        """Verify CSRF + ackUrl + IncidentLocks active row, claim AckNonces, enqueue ack-events."""
        try:
            principal = validate_easy_auth_responder(headers, self.easy_auth_config)
        except AuthError as exc:
            return AckResponse(exc.status_code, exc.message, headers=_security_headers())

        try:
            form = parse_qs(raw_body.decode("utf-8"), strict_parsing=True)
        except (UnicodeDecodeError, ValueError):
            return AckResponse(400, "Malformed form body.", headers=_security_headers())

        def _f(key: str) -> str:
            vals = form.get(key)
            return vals[0] if vals else ""

        dedup_key = _f("dedupKey")
        instance_id = _f("instanceId")
        kid = _f("kid")
        exp = _f("exp")
        nonce = _f("nonce")
        sig = _f("sig")
        csrf_kid = _f("csrfKid")
        csrf_exp = _f("csrfExp")
        csrf_token = _f("csrfToken")
        cookie_token = _parse_cookie(headers, CSRF_COOKIE_NAME)
        now = self.now_fn()

        try:
            verify_csrf_token(
                store=self.secret_store,
                csrf_kid=csrf_kid,
                csrf_exp=csrf_exp,
                csrf_token=csrf_token,
                cookie_token=cookie_token,
                oid=principal["oid"],
                instance_id=instance_id,
                now_epoch=now,
            )
            verify_ack_params(
                store=self.secret_store,
                dedup_key=dedup_key,
                instance_id=instance_id,
                kid=kid,
                exp=exp,
                nonce=nonce,
                sig=sig,
                now_epoch=now,
            )
        except (ValueError, SecretAccessError) as exc:
            return AckResponse(
                403, f"Acknowledgment token validation failed: {exc}", headers=_security_headers()
            )

        try:
            lock = self.incident_locks.get_entity("active", dedup_key)
        except NotFoundError:
            return AckResponse(409, "Incident is no longer active.", headers=_security_headers())

        if lock.get("instanceId") != instance_id or lock.get("state") not in (
            "open",
            "escalated_max",
        ):
            return AckResponse(
                409, "Incident state does not permit acknowledgment.", headers=_security_headers()
            )

        try:
            claim_etag = self._claim_pending_nonce(nonce=nonce, now=now)
        except ConflictError:
            return AckResponse(
                409, "Acknowledgment nonce already used or pending.", headers=_security_headers()
            )
        except ContentionExhaustedError:
            return AckResponse(
                429,
                "Nonce contention retries exhausted.",
                headers=_security_headers({"Retry-After": "5"}),
            )

        event_payload = {
            "dedupKey": dedup_key,
            "instanceId": instance_id,
            "nonce": nonce,
            "ackedByOid": principal["oid"],
            "ackedAtUtc": now,
        }
        try:
            self.ack_events_queue.send_message(event_payload)
        except Exception:  # noqa: BLE001 - rollback pending nonce on any queue SDK/transport failure
            self._rollback_pending_nonce(nonce=nonce, expected_etag=claim_etag)
            return AckResponse(
                503, "Failed to enqueue acknowledgment event.", headers=_security_headers()
            )

        return AckResponse(
            202,
            "Acknowledgment queued.",
            headers=_security_headers(),
        )

    def _claim_pending_nonce(self, *, nonce: str, now: int) -> str:
        pending_until = now + PENDING_NONCE_LEASE_SECONDS
        new_row = {
            "PartitionKey": "nonce",
            "RowKey": nonce,
            "status": "pending",
            "pendingUntilUtc": pending_until,
        }

        def _attempt() -> str:
            try:
                return self.ack_nonces.create_entity(new_row)
            except ConflictError:
                try:
                    existing = self.ack_nonces.get_entity("nonce", nonce)
                except NotFoundError as exc:
                    raise PreconditionFailedError("Concurrent nonce disappearance") from exc

                if existing.get("status") == "consumed":
                    raise ConflictError("Nonce already consumed")
                if now <= int(existing.get("pendingUntilUtc", 0)):
                    raise ConflictError("Nonce lease still active")

                return self.ack_nonces.update_entity(
                    {
                        "PartitionKey": "nonce",
                        "RowKey": nonce,
                        "status": "pending",
                        "pendingUntilUtc": pending_until,
                    },
                    existing["_etag"],
                )

        return retry_etag_loop(_attempt, sleep_fn=self.sleep_fn)

    def _rollback_pending_nonce(self, *, nonce: str, expected_etag: str) -> None:
        try:
            self.ack_nonces.delete_entity("nonce", nonce, expected_etag)
        except (NotFoundError, PreconditionFailedError):
            pass
