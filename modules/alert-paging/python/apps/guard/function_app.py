"""Flex Consumption func-paging-guard (HTTP-only $2.00/mo budget-stop circuit breaker)."""

from __future__ import annotations

import json

import azure.functions as func

from paging_core.guard_handlers import handle_budget_stop
from paging_core.runtime import build_guard_dependencies

app = func.FunctionApp(http_auth_level=func.AuthLevel.ANONYMOUS)


@app.route(route="budget-stop", methods=["POST"])
def budget_stop_endpoint(req: func.HttpRequest) -> func.HttpResponse:
    cfg, breaker_tbl, arm_client = build_guard_dependencies()
    res = handle_budget_stop(
        raw_body=req.get_body(),
        headers=dict(req.headers),
        cfg=cfg,
        circuit_breaker_table=breaker_tbl,
        arm_client=arm_client,
    )
    return func.HttpResponse(
        body=json.dumps(res.body),
        status_code=res.status_code,
        mimetype="application/json",
        headers=res.headers,
    )
