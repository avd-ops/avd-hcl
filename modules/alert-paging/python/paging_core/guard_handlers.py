"""HTTP-only $2.00/mo budget-stop circuit-breaker handler for func-paging-guard."""

from __future__ import annotations

import logging
import time
from collections.abc import Callable
from dataclasses import dataclass
from typing import Any, Protocol

import httpx

from paging_core.auth import (
    AuthError,
    EntraCallerConfig,
    PayloadValidationError,
    parse_budget_stop_payload,
    validate_aad_bearer_token,
)
from paging_core.intake_handlers import HttpResult
from paging_core.storage import NotFoundError, TableStore

logger = logging.getLogger(__name__)


class GuardArmClient(Protocol):
    def get_rule_enabled(self, resource_id: str) -> bool: ...

    def set_rule_enabled(self, resource_id: str, enabled: bool) -> None: ...

    def set_action_rule_enabled(self, resource_id: str, enabled: bool) -> None: ...

    def stop_site(self, site_resource_id: str) -> None: ...


class AzureRestGuardClient:
    """Minimal ARM REST client using DefaultAzureCredential for budget-stop enforcement."""

    def __init__(self, *, credential: Any = None, http_client: httpx.Client | None = None) -> None:
        if credential is None:
            from azure.identity import DefaultAzureCredential

            credential = DefaultAzureCredential()
        self._cred = credential
        self._http = http_client or httpx.Client(timeout=10.0)

    def _headers(self) -> dict[str, str]:
        token = self._cred.get_token("https://management.azure.com/.default").token
        return {
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
        }

    def _api_version(self, resource_id: str) -> str:
        lower = resource_id.lower()
        if "/metricalerts/" in lower:
            return "2018-03-01"
        if "/activitylogalerts/" in lower:
            return "2020-10-01"
        if "/actionrules/" in lower:
            return "2021-08-08"
        if "/providers/microsoft.web/sites/" in lower:
            return "2023-12-01"
        raise ValueError(f"Unsupported ARM resource type: {resource_id}")

    def get_rule_enabled(self, resource_id: str) -> bool:
        api = self._api_version(resource_id)
        resp = self._http.get(
            f"https://management.azure.com{resource_id}?api-version={api}",
            headers=self._headers(),
        )
        resp.raise_for_status()
        body = resp.json()
        return bool((body.get("properties") or {}).get("enabled", True))

    def set_rule_enabled(self, resource_id: str, enabled: bool) -> None:
        api = self._api_version(resource_id)
        url = f"https://management.azure.com{resource_id}?api-version={api}"
        get_resp = self._http.get(url, headers=self._headers())
        get_resp.raise_for_status()
        body = get_resp.json()
        body.setdefault("properties", {})["enabled"] = enabled
        put_resp = self._http.put(url, headers=self._headers(), json=body)
        put_resp.raise_for_status()

    def set_action_rule_enabled(self, resource_id: str, enabled: bool) -> None:
        self.set_rule_enabled(resource_id, enabled)

    def stop_site(self, site_resource_id: str) -> None:
        api = self._api_version(site_resource_id)
        resp = self._http.post(
            f"https://management.azure.com{site_resource_id}/stop?api-version={api}",
            headers=self._headers(),
        )
        resp.raise_for_status()


@dataclass(frozen=True)
class GuardConfig:
    entra_config: EntraCallerConfig
    paging_subscription_id: str
    paging_resource_group: str
    intake_site_id: str
    ack_site_id: str
    paging_health_rule_ids: tuple[str, ...]
    apr_budget_halt_ids: tuple[str, ...]
    apr_budget_halt_fallback_ids: tuple[str, ...]
    staging_resource_group: str = ""
    allowed_workload_subscription_ids: frozenset[str] = frozenset()


def handle_budget_stop(
    *,
    raw_body: bytes,
    headers: dict[str, str],
    cfg: GuardConfig,
    circuit_breaker_table: TableStore,
    arm_client: GuardArmClient,
    now_fn: Callable[[], int] = lambda: int(time.time()),
) -> HttpResult:
    """Enforce $2.00/mo circuit breaker: persist & disable health rules, enable APRs, stop intake/ack."""
    try:
        validate_aad_bearer_token(headers, cfg.entra_config)
        payload = parse_budget_stop_payload(
            raw_body,
            paging_subscription_id=cfg.paging_subscription_id,
            paging_resource_group=cfg.paging_resource_group,
            staging_resource_group=cfg.staging_resource_group,
            allowed_workload_subscription_ids=cfg.allowed_workload_subscription_ids,
        )
    except AuthError as exc:
        return HttpResult(exc.status_code, {"error": exc.message})
    except PayloadValidationError as exc:
        return HttpResult(exc.status_code, {"error": exc.message})

    now = now_fn()
    alert_ctx = (
        payload["data"].get("alertContext")
        if isinstance(payload["data"].get("alertContext"), dict)
        else {}
    )
    alert_data = alert_ctx.get("AlertData") if isinstance(alert_ctx.get("AlertData"), dict) else {}
    budget_name = str(
        payload["data"].get("BudgetName")
        or payload["data"].get("budgetName")
        or alert_data.get("BudgetName")
        or ""
    )

    arm_errors: list[str] = []

    # 1. Always preserve existing priorEnabled values in CircuitBreakerState even on retries after partial ARM failures.
    for idx, rule_id in enumerate(cfg.paging_health_rule_ids):
        if "guard-job-failure" in rule_id.lower():
            continue
        row_key = f"rule_{idx:02d}"
        try:
            existing_rule = circuit_breaker_table.get_entity("health_rule", row_key)
            has_existing = (
                existing_rule.get("resourceId") == rule_id and "priorEnabled" in existing_rule
            )
        except NotFoundError:
            has_existing = False

        try:
            if not has_existing:
                prior_enabled = arm_client.get_rule_enabled(rule_id)
                circuit_breaker_table.upsert_no_etag(
                    {
                        "PartitionKey": "health_rule",
                        "RowKey": row_key,
                        "resourceId": rule_id,
                        "priorEnabled": prior_enabled,
                        "trippedAtUtc": now,
                        "budgetName": budget_name,
                    }
                )
            if arm_client.get_rule_enabled(rule_id):
                arm_client.set_rule_enabled(rule_id, False)
        except Exception as exc:  # noqa: BLE001 - fail closed so one bad rule never aborts sites/stop
            logger.warning("Failed disabling health rule %s: %s", rule_id, exc)
            arm_errors.append(f"rule:{rule_id}:{exc}")

    # 2. Enable apr-budget-halt and apr-budget-halt-fallback (continue to sites/stop on error).
    for apr_id in (*cfg.apr_budget_halt_ids, *cfg.apr_budget_halt_fallback_ids):
        try:
            arm_client.set_action_rule_enabled(apr_id, True)
        except Exception as exc:  # noqa: BLE001 - fail closed so one bad APR never aborts sites/stop
            logger.warning("Failed enabling APR %s: %s", apr_id, exc)
            arm_errors.append(f"apr:{apr_id}:{exc}")

    # 3. Stop func-paging-intake first (fail closed); keep intake stopped even if ack stop fails.
    intake_error = ""
    try:
        arm_client.stop_site(cfg.intake_site_id)
    except Exception as exc:  # noqa: BLE001
        intake_error = str(exc)

    ack_error = ""
    try:
        arm_client.stop_site(cfg.ack_site_id)
    except Exception as exc:  # noqa: BLE001 - keep intake stopped fail-closed on any ack stop failure
        ack_error = str(exc)

    circuit_breaker_table.upsert_no_etag(
        {
            "PartitionKey": "breaker",
            "RowKey": "state",
            "tripped": True,
            "trippedAtUtc": now,
            "budgetName": budget_name,
            "intakeStopped": not bool(intake_error),
            "ackStopped": not bool(ack_error),
            "ackError": ack_error,
            "armError": "; ".join(arm_errors),
        }
    )

    if intake_error or ack_error or arm_errors:
        return HttpResult(
            500,
            {
                "status": "partial_halt",
                "intakeStopped": not bool(intake_error),
                "ackStopped": not bool(ack_error),
                "error": intake_error or ack_error or "; ".join(arm_errors),
            },
        )

    return HttpResult(
        200,
        {
            "status": "circuit_breaker_tripped",
            "budgetName": budget_name,
            "intakeStopped": True,
            "ackStopped": True,
        },
    )
