"""Tests for func-paging-guard circuit breaker and strictly OSS JSON-only senders."""

from __future__ import annotations

import json

import httpx

from paging_core.auth import EntraCallerConfig
from paging_core.channels import HttpxOssChannelSender, OssChannelConfig
from paging_core.guard_handlers import GuardConfig, handle_budget_stop
from paging_core.storage import InMemoryTableStore
from tests.conftest import (
    ACK_BASE_URL,
    MONITOR_APP_ID,
    TEST_SUB_ID,
    TEST_TENANT_ID,
    RsaTestIssuer,
    make_common_alert_body,
)


class FakeGuardArmClient:
    def __init__(self, *, fail_ack_stop: bool = False) -> None:
        self.rules: dict[str, bool] = {}
        self.action_rules: dict[str, bool] = {}
        self.stopped_sites: list[str] = []
        self.fail_ack_stop = fail_ack_stop

    def get_rule_enabled(self, resource_id: str) -> bool:
        return self.rules.get(resource_id, True)

    def set_rule_enabled(self, resource_id: str, enabled: bool) -> None:
        self.rules[resource_id] = enabled

    def set_action_rule_enabled(self, resource_id: str, enabled: bool) -> None:
        self.action_rules[resource_id] = enabled

    def stop_site(self, site_resource_id: str) -> None:
        if self.fail_ack_stop and site_resource_id.endswith("-ack"):
            raise RuntimeError("Injected ack stop failure")
        self.stopped_sites.append(site_resource_id)


def test_guard_rejects_intake_aud_and_workload_alerts_and_stops_fail_closed() -> None:
    issuer = RsaTestIssuer()
    breaker_tbl = InMemoryTableStore()
    intake_site = f"/subscriptions/{TEST_SUB_ID}/resourceGroups/rg-paging/providers/Microsoft.Web/sites/func-paging-intake"
    ack_site = f"/subscriptions/{TEST_SUB_ID}/resourceGroups/rg-paging/providers/Microsoft.Web/sites/func-paging-ack"
    health_rules = (
        f"/subscriptions/{TEST_SUB_ID}/resourceGroups/rg-paging/providers/Microsoft.Insights/metricAlerts/alert-avd-intake-http5xx",
        f"/subscriptions/{TEST_SUB_ID}/resourceGroups/rg-paging/providers/Microsoft.Insights/metricAlerts/alert-avd-guard-job-failure",
    )
    apr_halt = f"/subscriptions/{TEST_SUB_ID}/resourceGroups/rg-paging/providers/Microsoft.AlertsManagement/actionRules/apr-budget-halt"
    apr_fb = f"/subscriptions/{TEST_SUB_ID}/resourceGroups/rg-paging/providers/Microsoft.AlertsManagement/actionRules/apr-budget-halt-fallback"

    cfg = GuardConfig(
        entra_config=EntraCallerConfig(
            tenant_id=TEST_TENANT_ID,
            expected_audience="api://func-paging-guard",
            allowed_app_ids=frozenset({MONITOR_APP_ID}),
            signing_key_resolver=issuer.resolver,
        ),
        paging_subscription_id=TEST_SUB_ID,
        paging_resource_group="rg-paging",
        intake_site_id=intake_site,
        ack_site_id=ack_site,
        paging_health_rule_ids=health_rules,
        apr_budget_halt_ids=(apr_halt,),
        apr_budget_halt_fallback_ids=(apr_fb,),
        allowed_workload_subscription_ids=frozenset({"00000000-0000-0000-0000-000000000055"}),
    )

    # Common Alert Schema budget payload (alertTargetIDs: null, nested AlertData)
    cas_budget_body = json.dumps(
        {
            "schemaId": "azureMonitorCommonAlertSchema",
            "data": {
                "essentials": {"alertTargetIDs": None},
                "alertContext": {
                    "AlertData": {
                        "Scope": f"/subscriptions/{TEST_SUB_ID}/resourceGroups/rg-paging",
                        "BudgetName": "budget-avd-paging-stop",
                    }
                },
            },
        }
    ).encode("utf-8")

    # Prefix-only RG impersonation (rg-paging-other) rejected with 403
    spoof_rg_body = json.dumps(
        {
            "schemaId": "azureMonitorCommonAlertSchema",
            "data": {
                "essentials": {"alertTargetIDs": None},
                "alertContext": {
                    "AlertData": {
                        "Scope": f"/subscriptions/{TEST_SUB_ID}/resourceGroups/rg-paging-other",
                        "BudgetName": "budget-avd-paging-stop",
                    }
                },
            },
        }
    ).encode("utf-8")

    # Onboarded workload subscription budget accepted
    wl_budget_body = json.dumps(
        {
            "schemaId": "azureMonitorCommonAlertSchema",
            "data": {
                "essentials": {"alertTargetIDs": None},
                "alertContext": {
                    "AlertData": {
                        "Scope": "/subscriptions/00000000-0000-0000-0000-000000000055",
                        "BudgetName": "budget-avd-wl-01",
                    }
                },
            },
        }
    ).encode("utf-8")

    # Token minted for intake aud rejected with 401
    intake_tok = issuer.issue_token(aud="api://func-paging-intake")
    arm = FakeGuardArmClient()
    assert (
        handle_budget_stop(
            raw_body=cas_budget_body,
            headers={"Authorization": f"Bearer {intake_tok}"},
            cfg=cfg,
            circuit_breaker_table=breaker_tbl,
            arm_client=arm,
        ).status_code
        == 401
    )

    # Workload alert payload (non-null alertTargetIDs) and prefix-spoofed RG rejected with 403
    guard_tok = issuer.issue_token(aud="api://func-paging-guard")
    assert (
        handle_budget_stop(
            raw_body=make_common_alert_body(),
            headers={"Authorization": f"Bearer {guard_tok}"},
            cfg=cfg,
            circuit_breaker_table=breaker_tbl,
            arm_client=arm,
        ).status_code
        == 403
    )
    assert (
        handle_budget_stop(
            raw_body=spoof_rg_body,
            headers={"Authorization": f"Bearer {guard_tok}"},
            cfg=cfg,
            circuit_breaker_table=breaker_tbl,
            arm_client=arm,
        ).status_code
        == 403
    )

    # Valid workload subscription budget accepted
    assert (
        handle_budget_stop(
            raw_body=wl_budget_body,
            headers={"Authorization": f"Bearer {guard_tok}"},
            cfg=cfg,
            circuit_breaker_table=breaker_tbl,
            arm_client=FakeGuardArmClient(),
        ).status_code
        == 200
    )

    # Partial halt then retry against persistent ARM state must preserve priorEnabled=True!
    persistent_arm = FakeGuardArmClient(fail_ack_stop=True)
    res_partial = handle_budget_stop(
        raw_body=cas_budget_body,
        headers={"Authorization": f"Bearer {guard_tok}"},
        cfg=cfg,
        circuit_breaker_table=breaker_tbl,
        arm_client=persistent_arm,
        now_fn=lambda: 1_765_825_200,
    )
    assert res_partial.status_code == 500
    assert persistent_arm.rules[health_rules[0]] is False
    assert breaker_tbl.get_entity("health_rule", "rule_00")["priorEnabled"] is True

    # Retry succeeds and MUST preserve priorEnabled=True instead of overwriting with False!
    persistent_arm.fail_ack_stop = False
    res_retry = handle_budget_stop(
        raw_body=cas_budget_body,
        headers={"Authorization": f"Bearer {guard_tok}"},
        cfg=cfg,
        circuit_breaker_table=breaker_tbl,
        arm_client=persistent_arm,
        now_fn=lambda: 1_765_825_250,
    )
    assert res_retry.status_code == 200
    assert health_rules[1] not in persistent_arm.rules
    assert persistent_arm.action_rules[apr_halt] is True
    assert persistent_arm.action_rules[apr_fb] is True
    assert breaker_tbl.get_entity("health_rule", "rule_00")["priorEnabled"] is True
    assert breaker_tbl.get_entity("breaker", "state")["tripped"] is True
    assert breaker_tbl.get_entity("breaker", "state")["ackStopped"] is True


def test_runtime_builders_wire_env_settings(monkeypatch) -> None:
    from paging_core import runtime

    for fn in (
        runtime.build_intake_config,
        runtime.build_ack_dependencies,
        runtime.build_guard_dependencies,
        runtime.build_key_vault_store,
    ):
        fn.cache_clear()

    monkeypatch.setenv("ENTRA_TENANT_ID", TEST_TENANT_ID)
    monkeypatch.setenv("ALLOWED_MONITOR_APP_IDS", MONITOR_APP_ID)
    monkeypatch.setenv("ALLOWED_SUBSCRIPTION_IDS", TEST_SUB_ID)
    monkeypatch.setenv(
        "CANARY_ALERT_RULE_ID",
        "/subscriptions/00000000-0000-0000-0000-000000000010/resourceGroups/rg/providers/Microsoft.Insights/metricAlerts/canary",
    )
    monkeypatch.setenv("ACK_BASE_URL", ACK_BASE_URL)
    monkeypatch.setenv("KEY_VAULT_URI", "https://kv-test.vault.azure.net/")
    monkeypatch.setenv("ACK_HMAC_CURRENT_VERSION", "a" * 32)
    monkeypatch.setenv("ACK_CSRF_CURRENT_VERSION", "b" * 32)
    monkeypatch.setenv("HUB_TABLE_ENDPOINT", "https://sthub.table.core.windows.net/")
    monkeypatch.setenv("HUB_QUEUE_ENDPOINT", "https://sthub.queue.core.windows.net/")
    monkeypatch.setenv("ACK_TABLE_ENDPOINT", "https://stack.table.core.windows.net/")
    monkeypatch.setenv("OPS_TABLE_ENDPOINT", "https://stops.table.core.windows.net/")
    monkeypatch.setenv("PAGING_SUBSCRIPTION_ID", TEST_SUB_ID)
    monkeypatch.setenv("PAGING_RESOURCE_GROUP", "rg-paging")
    monkeypatch.setenv(
        "INTAKE_SITE_ID",
        "/subscriptions/00000000-0000-0000-0000-000000000010/resourceGroups/rg-paging/providers/Microsoft.Web/sites/intake",
    )
    monkeypatch.setenv(
        "ACK_SITE_ID",
        "/subscriptions/00000000-0000-0000-0000-000000000010/resourceGroups/rg-paging/providers/Microsoft.Web/sites/ack",
    )
    monkeypatch.setenv(
        "PAGING_HEALTH_RULE_IDS",
        "/subscriptions/00000000-0000-0000-0000-000000000010/resourceGroups/rg-paging/providers/Microsoft.Insights/metricAlerts/r1",
    )
    monkeypatch.setenv(
        "APR_BUDGET_HALT_IDS",
        "/subscriptions/00000000-0000-0000-0000-000000000010/resourceGroups/rg-paging/providers/Microsoft.AlertsManagement/actionRules/apr-budget-halt",
    )
    monkeypatch.setenv(
        "APR_BUDGET_HALT_FALLBACK_IDS",
        "/subscriptions/00000000-0000-0000-0000-000000000010/resourceGroups/rg-paging/providers/Microsoft.AlertsManagement/actionRules/apr-budget-halt-fallback",
    )
    monkeypatch.setenv("ALLOWED_WORKLOAD_SUBSCRIPTION_IDS", "00000000-0000-0000-0000-000000000055")

    class _FakeCred:
        def get_token(self, *_args, **_kwargs):
            return None

    monkeypatch.setattr(runtime, "_default_credential", lambda: _FakeCred())
    intake_cfg = runtime.build_intake_config()
    assert intake_cfg.entra_config.expected_audience == "api://func-paging-intake"
    guard_cfg, _, _ = runtime.build_guard_dependencies()
    assert guard_cfg.entra_config.expected_audience == "api://func-paging-guard"
    assert "00000000-0000-0000-0000-000000000055" in guard_cfg.allowed_workload_subscription_ids
    easy_cfg, kv_store, _, _, _ = runtime.build_ack_dependencies()
    assert easy_cfg.tenant_id == TEST_TENANT_ID
    assert kv_store.current_version("ack-hmac") == "a" * 32
    assert kv_store.current_version("ack-csrf") == "b" * 32


def test_oss_channel_senders_json_body_only_and_no_matrix_html() -> None:
    captured: list[httpx.Request] = []

    def _handler(request: httpx.Request) -> httpx.Response:
        captured.append(request)
        return httpx.Response(200, json={"ok": True})

    transport = httpx.MockTransport(_handler)
    client = httpx.Client(transport=transport)
    payload = {
        "incidentRef": f"{'a' * 16}-1765825200000-{'b' * 32}",
        "severity": "Sev1",
        "monitorCondition": "Fired",
        "firedAtUtc": "2026-12-15T19:00:00Z",
        "ruleLabel": "avd-hostpool-unhealthy",
        "resourceAlias": "vdpool-01",
        "ackUrl": f"{ACK_BASE_URL}/api/ack?dedupKey={'a' * 64}",
    }

    # ntfy uses JSON body + Bearer header
    HttpxOssChannelSender(
        OssChannelConfig(
            channel_type="ntfy",
            endpoint_url="https://ntfy.example.com",
            bearer_token="tk_secret",
            room_or_topic="avd-alerts",
        ),
        client=client,
    ).send(recipient="alice", payload=payload, tier="primary")
    ntfy_req = captured[-1]
    assert ntfy_req.headers["Authorization"] == "Bearer tk_secret"
    ntfy_json = json.loads(ntfy_req.content.decode())
    assert ntfy_json["topic"] == "avd-alerts"
    assert "click" in ntfy_json

    # Matrix sends plain m.text with zero formatted_body
    HttpxOssChannelSender(
        OssChannelConfig(
            channel_type="matrix",
            endpoint_url="https://matrix.example.com",
            bearer_token="mx_secret",
            room_or_topic="!room:example.com",
        ),
        client=client,
    ).send(recipient="bob", payload=payload, tier="secondary")
    mx_json = json.loads(captured[-1].content.decode())
    assert mx_json["msgtype"] == "m.text"
    assert "formatted_body" not in mx_json
