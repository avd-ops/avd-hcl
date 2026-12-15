"""Shared RSA JWT helpers and fixtures for Proving Check 1a and Check 2 tests."""

from __future__ import annotations

import base64
import json
import time
from typing import Any

import jwt
from cryptography.hazmat.primitives.asymmetric import rsa

from paging_core.auth import EasyAuthConfig, EntraCallerConfig
from paging_core.channels import ChannelSender
from paging_core.crypto import StaticSecretStore
from paging_core.intake_handlers import InstanceAlreadyExistsError

TEST_TENANT_ID = "00000000-0000-0000-0000-000000000001"
TEST_SUB_ID = "00000000-0000-0000-0000-000000000010"
OTHER_SUB_ID = "00000000-0000-0000-0000-000000000099"
MONITOR_APP_ID = "00000000-0000-0000-0000-000000000020"
RESPONDER_OID = "00000000-0000-0000-0000-000000000030"
RESPONDER_GROUP_ID = "00000000-0000-0000-0000-000000000040"
CANARY_RULE_ID = (
    f"/subscriptions/{TEST_SUB_ID}/resourceGroups/rg-paging/providers/"
    "Microsoft.Insights/metricAlerts/alert-avd-paging-canary"
)
ACK_BASE_URL = "https://func-avd-paging-ack-test.azurewebsites.net"

HMAC_KID_OLD = "a" * 32
HMAC_KID_NEW = "b" * 32
CSRF_KID_OLD = "c" * 32
CSRF_KID_NEW = "d" * 32


class RsaTestIssuer:
    def __init__(self) -> None:
        self.private_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        self.public_key = self.private_key.public_key()

    def issue_token(
        self,
        *,
        aud: str = "api://func-paging-intake",
        iss: str = f"https://login.microsoftonline.com/{TEST_TENANT_ID}/v2.0",
        tid: str = TEST_TENANT_ID,
        appid: str = MONITOR_APP_ID,
        exp_offset: int = 3600,
    ) -> str:
        now = int(time.time())
        claims = {
            "aud": aud,
            "iss": iss,
            "tid": tid,
            "appid": appid,
            "iat": now,
            "exp": now + exp_offset,
        }
        return jwt.encode(claims, self.private_key, algorithm="RS256", headers={"kid": "test-1"})

    def resolver(self, _token: str) -> Any:
        return self.public_key


def make_secret_store() -> StaticSecretStore:
    return StaticSecretStore(
        secrets={
            ("ack-hmac", HMAC_KID_OLD): b"old-hmac-secret-material-32bytes!",
            ("ack-hmac", HMAC_KID_NEW): b"new-hmac-secret-material-32bytes!",
            ("ack-csrf", CSRF_KID_OLD): b"old-csrf-secret-material-32bytes!",
            ("ack-csrf", CSRF_KID_NEW): b"new-csrf-secret-material-32bytes!",
        },
        current_versions={"ack-hmac": HMAC_KID_NEW, "ack-csrf": CSRF_KID_NEW},
        allowlisted_versions={
            "ack-hmac": {HMAC_KID_OLD, HMAC_KID_NEW},
            "ack-csrf": {CSRF_KID_OLD, CSRF_KID_NEW},
        },
    )


class RecordingDurableClient:
    def __init__(self) -> None:
        self.instances: dict[str, dict[str, Any]] = {}
        self.events: list[tuple[str, str, Any]] = []
        self.terminated: list[tuple[str, str]] = []
        self.fail_start_new_remaining = 0
        self.raise_event_fail_remaining = 0

    def start_new(
        self, orchestrator_name: str, instance_id: str, client_input: dict[str, Any]
    ) -> None:
        if self.fail_start_new_remaining > 0:
            self.fail_start_new_remaining -= 1
            raise RuntimeError("Injected Durable start_new outage")
        if instance_id in self.instances:
            raise InstanceAlreadyExistsError(instance_id)
        self.instances[instance_id] = {
            "orchestrator": orchestrator_name,
            "input": client_input,
            "status": "Running",
        }

    def get_status(self, instance_id: str) -> str:
        inst = self.instances.get(instance_id)
        return str(inst["status"]) if inst else "NotFound"

    def raise_event(self, instance_id: str, event_name: str, event_data: Any = None) -> None:
        if self.raise_event_fail_remaining > 0:
            self.raise_event_fail_remaining -= 1
            raise RuntimeError("Injected Durable raise_event failure")
        self.events.append((instance_id, event_name, event_data))

    def terminate(self, instance_id: str, reason: str) -> None:
        self.terminated.append((instance_id, reason))
        if instance_id in self.instances:
            self.instances[instance_id]["status"] = "Terminated"


class RecordingChannelSender(ChannelSender):
    def __init__(self) -> None:
        self.sent: list[dict[str, Any]] = []

    def send(self, *, recipient: str, payload: dict[str, str], tier: str) -> None:
        self.sent.append({"recipient": recipient, "payload": payload, "tier": tier})


def make_common_alert_body(
    *,
    sub_id: str = TEST_SUB_ID,
    target_ids: list[str] | None = None,
    alert_rule: str = "avd-hostpool-unhealthy",
    condition: str = "Fired",
    severity: str = "Sev1",
    fired_iso: str = "2026-12-15T19:00:00Z",
    resolved_iso: str | None = None,
    rule_id: str | None = None,
    alert_id: str | None = None,
) -> bytes:
    eff_targets = (
        [
            f"/subscriptions/{sub_id}/resourceGroups/rg-avd/providers/Microsoft.DesktopVirtualization/hostPools/vdpool-01"
        ]
        if target_ids is None
        else target_ids
    )
    essentials: dict[str, Any] = {
        "alertId": alert_id
        or f"/subscriptions/{sub_id}/providers/Microsoft.AlertsManagement/alerts/00000000-0000-0000-0000-000000000011",
        "alertRule": alert_rule,
        "severity": severity,
        "monitorCondition": condition,
        "firedDateTime": fired_iso,
        "alertTargetIDs": eff_targets,
    }
    if resolved_iso:
        essentials["resolvedDateTime"] = resolved_iso
    if rule_id:
        essentials["alertRuleId"] = rule_id
    return json.dumps(
        {
            "schemaId": "azureMonitorCommonAlertSchema",
            "data": {"essentials": essentials, "alertContext": {"secretContext": "never-leak"}},
        }
    ).encode("utf-8")


def make_easy_auth_headers(
    *,
    oid: str = RESPONDER_OID,
    tid: str = TEST_TENANT_ID,
    roles: list[str] | None = None,
    groups: list[str] | None = None,
    cookie: str = "",
) -> dict[str, str]:
    claims: list[dict[str, str]] = [
        {"typ": "http://schemas.microsoft.com/identity/claims/tenantid", "val": tid},
        {"typ": "http://schemas.microsoft.com/identity/claims/objectidentifier", "val": oid},
    ]
    for r in roles or []:
        claims.append({"typ": "roles", "val": r})
    for g in groups or []:
        claims.append({"typ": "groups", "val": g})
    principal_b64 = base64.b64encode(json.dumps({"claims": claims}).encode("utf-8")).decode("ascii")
    headers = {
        "X-MS-CLIENT-PRINCIPAL": principal_b64,
        "X-MS-CLIENT-PRINCIPAL-ID": oid,
    }
    if cookie:
        headers["Cookie"] = cookie
    return headers


def make_intake_entra_cfg(issuer: RsaTestIssuer) -> EntraCallerConfig:
    return EntraCallerConfig(
        tenant_id=TEST_TENANT_ID,
        expected_audience="api://func-paging-intake",
        allowed_app_ids=frozenset({MONITOR_APP_ID}),
        signing_key_resolver=issuer.resolver,
    )


def make_ack_easy_auth_cfg() -> EasyAuthConfig:
    return EasyAuthConfig(
        tenant_id=TEST_TENANT_ID,
        allowed_group_ids=frozenset({RESPONDER_GROUP_ID}),
    )
