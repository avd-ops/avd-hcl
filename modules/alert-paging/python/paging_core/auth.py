"""Entra UseAadAuth JWT verification, Easy Auth responder checks, and alert payload validation."""

from __future__ import annotations

import base64
import json
import re
from collections.abc import Callable
from dataclasses import dataclass
from functools import lru_cache

import jwt

MAX_ALERT_BODY_BYTES = 65536
SUBSCRIPTION_PATH_RE = re.compile(
    r"^/subscriptions/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})(?:/|$)",
    re.IGNORECASE,
)


class AuthError(Exception):
    """Authentication or authorization error mapped directly to HTTP 401 or 403."""

    def __init__(self, status_code: int, message: str) -> None:
        super().__init__(message)
        self.status_code = status_code
        self.message = message


class PayloadValidationError(Exception):
    """Payload syntax/schema/scope violation mapped to HTTP 400, 403, or 413."""

    def __init__(self, status_code: int, message: str) -> None:
        super().__init__(message)
        self.status_code = status_code
        self.message = message


@dataclass(frozen=True)
class EntraCallerConfig:
    tenant_id: str
    expected_audience: str
    allowed_app_ids: frozenset[str]
    jwks_client: object | None = None
    signing_key_resolver: Callable[[str], object] | None = None


def _extract_bearer_token(headers: dict[str, str]) -> str:
    lowered = {k.lower(): v for k, v in headers.items()}
    raw = lowered.get("authorization", "")
    parts = raw.split(" ", 1)
    if len(parts) != 2 or parts[0].lower() != "bearer" or not parts[1].strip():
        raise AuthError(401, "Missing or malformed Authorization bearer token.")
    return parts[1].strip()


@lru_cache(maxsize=8)
def _cached_jwks_client(jwks_uri: str) -> jwt.PyJWKClient:
    return jwt.PyJWKClient(jwks_uri)


def validate_aad_bearer_token(headers: dict[str, str], cfg: EntraCallerConfig) -> dict:
    """Validate Entra JWT iss, tid, aud, signature, and allowlisted appid/azp/oid."""
    token = _extract_bearer_token(headers)
    try:
        if cfg.signing_key_resolver is not None:
            signing_key = cfg.signing_key_resolver(token)
        elif cfg.jwks_client is not None:
            signing_key = cfg.jwks_client.get_signing_key_from_jwt(token).key
        else:
            jwks_uri = f"https://login.microsoftonline.com/{cfg.tenant_id}/discovery/v2.0/keys"
            signing_key = _cached_jwks_client(jwks_uri).get_signing_key_from_jwt(token).key

        claims = jwt.decode(
            token,
            signing_key,
            algorithms=["RS256"],
            audience=cfg.expected_audience,
            options={"require": ["exp", "iat", "iss", "aud"]},
        )
    except jwt.PyJWTError as exc:
        raise AuthError(401, f"Entra bearer token rejected: {exc}") from exc

    allowed_issuers = {
        f"https://login.microsoftonline.com/{cfg.tenant_id}/v2.0",
        f"https://sts.windows.net/{cfg.tenant_id}/",
    }
    if claims.get("iss") not in allowed_issuers:
        raise AuthError(401, "Token issuer does not match pinned tenant.")
    if claims.get("tid") != cfg.tenant_id:
        raise AuthError(401, "Token tid claim does not match pinned tenant.")

    caller_ids = {str(claims.get(k, "")).lower() for k in ("appid", "azp", "oid") if claims.get(k)}
    allowed = {a.lower() for a in cfg.allowed_app_ids if a}
    if not allowed or not caller_ids.intersection(allowed):
        raise AuthError(403, "Caller appid/oid is not on the allowlist.")
    return claims


@dataclass(frozen=True)
class EasyAuthConfig:
    tenant_id: str
    allowed_group_ids: frozenset[str] = frozenset()
    allowed_identity_ids: frozenset[str] = frozenset()
    required_role: str = "Paging.Responder"


def validate_easy_auth_responder(
    headers: dict[str, str],
    cfg: EasyAuthConfig,
) -> dict[str, str]:
    """Validate single-tenant Entra Easy Auth principal headers and responder role/group."""
    lowered = {k.lower(): v for k, v in headers.items()}
    raw_principal = lowered.get("x-ms-client-principal")
    if not raw_principal:
        raise AuthError(401, "Missing Easy Auth X-MS-CLIENT-PRINCIPAL header.")
    try:
        decoded = base64.b64decode(raw_principal, validate=True).decode("utf-8")
        principal = json.loads(decoded)
    except (ValueError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise AuthError(401, f"Malformed Easy Auth principal: {exc}") from exc

    if not isinstance(principal, dict):
        raise AuthError(401, "Easy Auth principal must be a JSON object.")

    claims_list = principal.get("claims") or []
    claims_map: dict[str, list[str]] = {}
    for item in claims_list:
        if isinstance(item, dict) and isinstance(item.get("typ"), str):
            claims_map.setdefault(item["typ"], []).append(str(item.get("val", "")))

    tid_vals = (
        claims_map.get("http://schemas.microsoft.com/identity/claims/tenantid")
        or claims_map.get("tid")
        or []
    )
    if cfg.tenant_id not in tid_vals:
        raise AuthError(403, "Cross-tenant Easy Auth principal rejected.")

    oid_vals = (
        claims_map.get("http://schemas.microsoft.com/identity/claims/objectidentifier")
        or claims_map.get("oid")
        or []
    )
    header_oid = lowered.get("x-ms-client-principal-id", "").strip()
    oid = oid_vals[0] if oid_vals else header_oid
    if not oid or (header_oid and oid != header_oid):
        raise AuthError(401, "Missing or mismatched Entra oid claim.")

    roles = set(claims_map.get("roles") or []) | set(
        claims_map.get("http://schemas.microsoft.com/ws/2008/06/identity/claims/role") or []
    )
    groups = set(claims_map.get("groups") or [])

    role_ok = bool(cfg.required_role and cfg.required_role in roles)
    group_ok = bool(cfg.allowed_group_ids and groups.intersection(cfg.allowed_group_ids))
    identity_ok = bool(
        cfg.allowed_identity_ids and oid.lower() in {i.lower() for i in cfg.allowed_identity_ids}
    )

    if not (role_ok or group_ok or identity_ok):
        raise AuthError(
            403, "Authenticated user lacks responder role, group, or identity assignment."
        )

    return {"oid": oid, "tid": cfg.tenant_id}


def parse_common_alert_schema(
    raw_body: bytes,
    allowed_subscription_ids: frozenset[str],
) -> dict:
    """Validate <=64 KB Azure Monitor Common Alert Schema and strict subscription allowlist."""
    if len(raw_body) > MAX_ALERT_BODY_BYTES:
        raise PayloadValidationError(413, "Alert body exceeds 64 KB limit.")
    try:
        payload = json.loads(raw_body.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise PayloadValidationError(400, f"Invalid JSON body: {exc}") from exc

    if not isinstance(payload, dict):
        raise PayloadValidationError(400, "Payload must be a JSON object.")
    if payload.get("schemaId") != "azureMonitorCommonAlertSchema":
        raise PayloadValidationError(400, "schemaId must be azureMonitorCommonAlertSchema.")

    data = payload.get("data")
    if not isinstance(data, dict):
        raise PayloadValidationError(400, "data must be a JSON object.")
    essentials = data.get("essentials")
    if not isinstance(essentials, dict):
        raise PayloadValidationError(400, "data.essentials must be a JSON object.")

    for req_str in ("alertId", "alertRule", "severity", "monitorCondition", "firedDateTime"):
        val = essentials.get(req_str)
        if not isinstance(val, str) or not val.strip():
            raise PayloadValidationError(400, f"essentials.{req_str} must be a non-empty string.")

    if essentials["monitorCondition"] not in ("Fired", "Resolved"):
        raise PayloadValidationError(400, "monitorCondition must be Fired or Resolved.")

    targets = essentials.get("alertTargetIDs")
    if (
        not isinstance(targets, list)
        or not targets
        or not all(isinstance(t, str) and t.strip() for t in targets)
    ):
        raise PayloadValidationError(
            403, "alertTargetIDs must be a non-empty list of ARM resource IDs."
        )

    alert_match = SUBSCRIPTION_PATH_RE.match(essentials["alertId"])
    if not alert_match:
        raise PayloadValidationError(403, "alertId must start with /subscriptions/<uuid>.")
    sub_id = alert_match.group(1).lower()

    allowed = {s.lower() for s in allowed_subscription_ids if s}
    if sub_id not in allowed:
        raise PayloadValidationError(403, "alertId subscription is not onboarded.")

    for target in targets:
        m = SUBSCRIPTION_PATH_RE.match(target)
        if not m or m.group(1).lower() != sub_id:
            raise PayloadValidationError(
                403, "Every alertTargetIDs item must match the onboarded alertId subscription."
            )

    return payload


def parse_budget_stop_payload(
    raw_body: bytes,
    *,
    paging_subscription_id: str,
    paging_resource_group: str,
    staging_resource_group: str = "",
    allowed_workload_subscription_ids: frozenset[str] = frozenset(),
) -> dict:
    """Validate budget-stop webhook payload (Common Alert Schema or native); reject workload alerts with 403."""
    if len(raw_body) > MAX_ALERT_BODY_BYTES:
        raise PayloadValidationError(413, "Budget-stop body exceeds 64 KB limit.")
    try:
        payload = json.loads(raw_body.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise PayloadValidationError(400, f"Invalid JSON body: {exc}") from exc

    if not isinstance(payload, dict):
        raise PayloadValidationError(400, "Payload must be a JSON object.")

    data = payload.get("data")
    if not isinstance(data, dict):
        raise PayloadValidationError(403, "Missing data object in budget notification.")

    essentials = data.get("essentials")
    if isinstance(essentials, dict) and essentials.get("alertTargetIDs") is not None:
        raise PayloadValidationError(
            403, "Workload alertTargetIDs payloads are forbidden on func-paging-guard."
        )

    alert_ctx = data.get("alertContext") if isinstance(data.get("alertContext"), dict) else {}
    alert_data = alert_ctx.get("AlertData") if isinstance(alert_ctx.get("AlertData"), dict) else {}

    def _first_str(*keys: str) -> str:
        for container in (data, alert_data, alert_ctx):
            for k in keys:
                val = container.get(k)
                if isinstance(val, str) and val.strip():
                    return val.strip()
        return ""

    sub_val = _first_str("SubscriptionId", "subscriptionId").lower()
    rg_val = _first_str("ResourceGroup", "resourceGroup").lower()
    budget_name = _first_str("BudgetName", "budgetName")
    scope_lower = _first_str("Scope", "scope").lower()

    allowed_rg_names = {paging_resource_group.lower()}
    if staging_resource_group.strip():
        allowed_rg_names.add(staging_resource_group.strip().lower())

    rg_scope_match = False
    for rg_name in allowed_rg_names:
        rg_prefix = f"/subscriptions/{paging_subscription_id}/resourcegroups/{rg_name}".lower()
        if scope_lower == rg_prefix or scope_lower.startswith(f"{rg_prefix}/"):
            rg_scope_match = True
            break

    paging_sub_rg_match = sub_val == paging_subscription_id.lower() and rg_val in allowed_rg_names

    workload_match = False
    for wl_sub in allowed_workload_subscription_ids:
        wl = wl_sub.strip().lower()
        if not wl:
            continue
        wl_prefix = f"/subscriptions/{wl}"
        if sub_val == wl or scope_lower == wl_prefix or scope_lower.startswith(f"{wl_prefix}/"):
            workload_match = True
            break

    if not (paging_sub_rg_match or rg_scope_match or workload_match) or not budget_name.startswith(
        "budget-"
    ):
        raise PayloadValidationError(
            403,
            "Budget notification scope does not match the pinned paging RG or allowlisted workload subscription.",
        )

    return payload
