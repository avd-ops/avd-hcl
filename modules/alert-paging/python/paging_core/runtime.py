"""Environment-driven factory helpers with worker-scope client caching."""

from __future__ import annotations

import json
import os
from functools import lru_cache
from typing import Any

import httpx

from paging_core.auth import EasyAuthConfig, EntraCallerConfig
from paging_core.channels import HttpxOssChannelSender, OssChannelConfig
from paging_core.crypto import KeyVaultSecretStore, SecretVersionStore
from paging_core.guard_handlers import AzureRestGuardClient, GuardConfig
from paging_core.intake_handlers import (
    DurableClientProtocol,
    IncidentLockManager,
    InstanceAlreadyExistsError,
    IntakeConfig,
)
from paging_core.storage import AzureQueueStore, AzureTableStore


def _csv_set(env_name: str) -> frozenset[str]:
    raw = os.environ.get(env_name, "")
    return frozenset(part.strip() for part in raw.split(",") if part.strip())


def _csv_tuple(env_name: str) -> tuple[str, ...]:
    raw = os.environ.get(env_name, "")
    return tuple(part.strip() for part in raw.split(",") if part.strip())


@lru_cache(maxsize=1)
def _default_credential() -> Any:
    from azure.identity import DefaultAzureCredential

    return DefaultAzureCredential()


@lru_cache(maxsize=2)
def _shared_http_client(timeout_seconds: float = 10.0) -> httpx.Client:
    return httpx.Client(timeout=timeout_seconds)


@lru_cache(maxsize=16)
def _cached_table_store(table_name: str, endpoint: str) -> AzureTableStore:
    return AzureTableStore(
        table_name=table_name, endpoint=endpoint, credential=_default_credential()
    )


@lru_cache(maxsize=8)
def _cached_queue_store(queue_name: str, endpoint: str) -> AzureQueueStore:
    return AzureQueueStore(
        queue_name=queue_name, endpoint=endpoint, credential=_default_credential()
    )


@lru_cache(maxsize=4)
def build_key_vault_store(secret_names: tuple[str, ...]) -> SecretVersionStore:
    vault_url = os.environ["KEY_VAULT_URI"]
    allowlisted: dict[str, set[str]] = {}
    current: dict[str, str] = {}
    for name in secret_names:
        env_prefix = name.upper().replace("-", "_")
        cur = os.environ.get(f"{env_prefix}_CURRENT_VERSION", "").strip()
        allowed = set(_csv_set(f"{env_prefix}_ALLOWED_VERSIONS"))
        if cur:
            current[name] = cur
            allowed.add(cur)
        allowlisted[name] = allowed
    from azure.keyvault.secrets import SecretClient

    kv_client = SecretClient(vault_url=vault_url, credential=_default_credential())
    return KeyVaultSecretStore(
        vault_url=vault_url,
        allowlisted_versions=allowlisted,
        current_versions=current,
        client=kv_client,
    )


@lru_cache(maxsize=2)
def build_channel_sender(secret_store: SecretVersionStore) -> HttpxOssChannelSender:
    channel_type = os.environ.get("CHAT_CHANNEL_TYPE", "none").strip().lower()
    if channel_type == "none":
        return HttpxOssChannelSender(
            OssChannelConfig(channel_type="none"),
            client=_shared_http_client(5.0),
        )

    secret_name = "webhook-ntfy" if channel_type == "ntfy" else "webhook-chat"
    ver = secret_store.current_version(secret_name)
    raw = secret_store.get_secret_version(secret_name, ver).decode("utf-8")
    data = json.loads(raw)
    cfg = OssChannelConfig(
        channel_type=channel_type,
        endpoint_url=str(data.get("endpoint_url", "")),
        bearer_token=str(data.get("bearer_token", "")),
        room_or_topic=str(data.get("room_or_topic", "")),
        zulip_email=str(data.get("zulip_email", "")),
        zulip_stream=str(data.get("zulip_stream", "alerts")),
    )
    return HttpxOssChannelSender(cfg, client=_shared_http_client(5.0))


class AzureDurableClientAdapter:
    """Sync adapter wrapping azure.durable_functions.DurableOrchestrationClient."""

    def __init__(self, client: Any) -> None:
        self._client = client

    def start_new(
        self, orchestrator_name: str, instance_id: str, client_input: dict[str, Any]
    ) -> None:
        import asyncio

        try:
            asyncio.run(self._client.start_new(orchestrator_name, instance_id, client_input))
        except Exception as exc:
            if "already exists" in str(exc).lower() or "409" in str(exc):
                raise InstanceAlreadyExistsError(str(exc)) from exc
            raise

    def get_status(self, instance_id: str) -> str:
        import asyncio

        status = asyncio.run(self._client.get_status(instance_id))
        if not status or not getattr(status, "runtime_status", None):
            return "NotFound"
        return str(status.runtime_status.name)

    def raise_event(self, instance_id: str, event_name: str, event_data: Any = None) -> None:
        import asyncio

        asyncio.run(self._client.raise_event(instance_id, event_name, event_data))

    def terminate(self, instance_id: str, reason: str) -> None:
        import asyncio

        asyncio.run(self._client.terminate(instance_id, reason))


@lru_cache(maxsize=1)
def build_intake_config() -> IntakeConfig:
    return IntakeConfig(
        entra_config=EntraCallerConfig(
            tenant_id=os.environ["ENTRA_TENANT_ID"],
            expected_audience=os.environ.get("INTAKE_ENTRA_AUDIENCE", "api://func-paging-intake"),
            allowed_app_ids=_csv_set("ALLOWED_MONITOR_APP_IDS"),
        ),
        allowed_subscription_ids=_csv_set("ALLOWED_SUBSCRIPTION_IDS"),
        canary_alert_rule_id=os.environ.get("CANARY_ALERT_RULE_ID", ""),
        ack_base_url=os.environ["ACK_BASE_URL"],
    )


def build_lock_manager(durable_client: DurableClientProtocol) -> IncidentLockManager:
    hub_table = os.environ["HUB_TABLE_ENDPOINT"]
    ack_table = os.environ["ACK_TABLE_ENDPOINT"]
    ops_table = os.environ["OPS_TABLE_ENDPOINT"]
    channel = os.environ.get("CHAT_CHANNEL_TYPE", "none").strip().lower()
    secret_names = ["ack-hmac"]
    if channel == "ntfy":
        secret_names.append("webhook-ntfy")
    elif channel in ("mattermost", "matrix", "zulip"):
        secret_names.append("webhook-chat")
    secrets = build_key_vault_store(tuple(secret_names))
    return IncidentLockManager(
        incident_locks=_cached_table_store("IncidentLocks", hub_table),
        resolved_tombstones=_cached_table_store("ResolvedTombstones", hub_table),
        ack_nonces=_cached_table_store("AckNonces", ack_table),
        on_call_schedule=_cached_table_store("OnCallSchedule", ops_table),
        on_call_overrides=_cached_table_store("OnCallOverrides", ops_table),
        durable_client=durable_client,
        secret_store=secrets,
        # Lazy factory so non-paging HTTP calls never eagerly fetch webhook secrets.
        channel_sender=lambda: build_channel_sender(secrets),
    )


@lru_cache(maxsize=1)
def build_ack_dependencies() -> tuple[
    EasyAuthConfig, SecretVersionStore, AzureTableStore, AzureTableStore, AzureQueueStore
]:
    hub_table = os.environ["HUB_TABLE_ENDPOINT"]
    hub_queue = os.environ["HUB_QUEUE_ENDPOINT"]
    ack_table = os.environ["ACK_TABLE_ENDPOINT"]
    easy_cfg = EasyAuthConfig(
        tenant_id=os.environ["ENTRA_TENANT_ID"],
        allowed_group_ids=_csv_set("ACK_ALLOWED_GROUP_IDS"),
        allowed_identity_ids=_csv_set("ACK_ALLOWED_IDENTITY_IDS"),
    )
    secrets = build_key_vault_store(("ack-hmac", "ack-csrf"))
    return (
        easy_cfg,
        secrets,
        _cached_table_store("IncidentLocks", hub_table),
        _cached_table_store("AckNonces", ack_table),
        _cached_queue_store("ack-events", hub_queue),
    )


@lru_cache(maxsize=1)
def build_guard_dependencies() -> tuple[GuardConfig, AzureTableStore, AzureRestGuardClient]:
    ops_table = os.environ["OPS_TABLE_ENDPOINT"]
    cfg = GuardConfig(
        entra_config=EntraCallerConfig(
            tenant_id=os.environ["ENTRA_TENANT_ID"],
            expected_audience=os.environ.get("GUARD_ENTRA_AUDIENCE", "api://func-paging-guard"),
            allowed_app_ids=_csv_set("ALLOWED_MONITOR_APP_IDS"),
        ),
        paging_subscription_id=os.environ["PAGING_SUBSCRIPTION_ID"],
        paging_resource_group=os.environ["PAGING_RESOURCE_GROUP"],
        staging_resource_group=os.environ.get("STAGING_RESOURCE_GROUP", ""),
        intake_site_id=os.environ["INTAKE_SITE_ID"],
        ack_site_id=os.environ["ACK_SITE_ID"],
        paging_health_rule_ids=_csv_tuple("PAGING_HEALTH_RULE_IDS"),
        apr_budget_halt_ids=_csv_tuple("APR_BUDGET_HALT_IDS"),
        apr_budget_halt_fallback_ids=_csv_tuple("APR_BUDGET_HALT_FALLBACK_IDS"),
        allowed_workload_subscription_ids=_csv_set("ALLOWED_WORKLOAD_SUBSCRIPTION_IDS"),
    )
    return (
        cfg,
        _cached_table_store("CircuitBreakerState", ops_table),
        AzureRestGuardClient(
            credential=_default_credential(), http_client=_shared_http_client(10.0)
        ),
    )
