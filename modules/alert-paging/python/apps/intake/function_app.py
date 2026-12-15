"""Flex Consumption func-paging-intake (HTTP intake, Durable orchestrator, ack-events, poison)."""

from __future__ import annotations

import json
import os
from typing import Any

import azure.durable_functions as df
import azure.functions as func

from paging_core.intake_handlers import run_escalation_orchestration
from paging_core.runtime import (
    AzureDurableClientAdapter,
    build_intake_config,
    build_lock_manager,
)

app = df.DFApp(http_auth_level=func.AuthLevel.ANONYMOUS)


class _NoopDurable:
    def start_new(
        self, orchestrator_name: str, instance_id: str, client_input: dict[str, Any]
    ) -> None:
        raise NotImplementedError

    def get_status(self, instance_id: str) -> str:
        return "NotFound"

    def raise_event(self, instance_id: str, event_name: str, event_data: Any = None) -> None:
        raise NotImplementedError

    def terminate(self, instance_id: str, reason: str) -> None:
        return


@app.route(route="alerts", methods=["POST"])
@app.durable_client_input(client_name="client")
def alerts_intake(
    req: func.HttpRequest, client: df.DurableOrchestrationClient
) -> func.HttpResponse:
    cfg = build_intake_config()
    mgr = build_lock_manager(AzureDurableClientAdapter(client))
    res = mgr.handle_alert_http(req.get_body(), dict(req.headers), cfg)
    return func.HttpResponse(
        body=json.dumps(res.body),
        status_code=res.status_code,
        mimetype="application/json",
        headers=res.headers,
    )


@app.orchestration_trigger(context_name="context")
def alert_escalation_orchestrator(context: df.DurableOrchestrationContext):
    return (yield from run_escalation_orchestration(context))


@app.activity_trigger(input_name="params")
def check_active_lock_activity(params: dict[str, Any]) -> dict[str, Any]:
    mgr = build_lock_manager(_NoopDurable())
    return mgr.check_active_lock(str(params["dedupKey"]), str(params["instanceId"]))


@app.activity_trigger(input_name="params")
def send_page_activity(params: dict[str, Any]) -> dict[str, str]:
    mgr = build_lock_manager(_NoopDurable())
    mgr.send_page(params["input"], str(params["tier"]), os.environ["ACK_BASE_URL"])
    return {"status": "sent"}


@app.activity_trigger(input_name="params")
def mark_escalated_max_activity(params: dict[str, Any]) -> str:
    mgr = build_lock_manager(_NoopDurable())
    return mgr.mark_escalated_max(str(params["dedupKey"]), str(params["instanceId"]))


@app.activity_trigger(input_name="params")
def archive_and_clear_lock_activity(params: dict[str, Any]) -> str:
    mgr = build_lock_manager(_NoopDurable())
    return mgr.archive_and_clear_lock(
        dedup_key=str(params["dedupKey"]),
        expected_instance_id=str(params["instanceId"]),
        reason=str(params["reason"]),
        caller_stage=str(params.get("callerStage", "normal")),
    )


@app.queue_trigger(arg_name="msg", queue_name="ack-events", connection="AzureWebJobsStorage")
@app.durable_client_input(client_name="client")
def ack_events_consumer(msg: func.QueueMessage, client: df.DurableOrchestrationClient) -> None:
    mgr = build_lock_manager(AzureDurableClientAdapter(client))
    payload = json.loads(msg.get_body().decode("utf-8"))
    mgr.handle_ack_event(payload)


@app.queue_trigger(arg_name="msg", queue_name="ack-events-poison", connection="AzureWebJobsStorage")
@app.durable_client_input(client_name="client")
def ack_events_poison_consumer(
    msg: func.QueueMessage, client: df.DurableOrchestrationClient
) -> None:
    mgr = build_lock_manager(AzureDurableClientAdapter(client))
    try:
        payload = json.loads(msg.get_body().decode("utf-8"))
        if not isinstance(payload, dict):
            payload = {"dedupKey": "malformed", "instanceId": "malformed"}
    except (UnicodeDecodeError, json.JSONDecodeError):
        payload = {"dedupKey": "malformed", "instanceId": "malformed"}
    mgr.handle_ack_poison_event(payload, os.environ["ACK_BASE_URL"])
