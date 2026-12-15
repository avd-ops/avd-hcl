"""Flex Consumption func-paging-ack (GET /api/ack read-only + POST /api/ack)."""

from __future__ import annotations

import azure.functions as func

from paging_core.ack_handlers import AckService
from paging_core.runtime import build_ack_dependencies

app = func.FunctionApp(http_auth_level=func.AuthLevel.ANONYMOUS)


@app.route(route="ack", methods=["GET", "POST"])
def ack_endpoint(req: func.HttpRequest) -> func.HttpResponse:
    easy_cfg, secrets, locks_tbl, nonces_tbl, ack_queue = build_ack_dependencies()
    service = AckService(
        easy_auth_config=easy_cfg,
        secret_store=secrets,
        incident_locks=locks_tbl,
        ack_nonces=nonces_tbl,
        ack_events_queue=ack_queue,
    )
    headers = dict(req.headers)
    if req.method == "GET":
        res = service.handle_get(dict(req.params), headers)
    else:
        res = service.handle_post(req.get_body(), headers)
    return func.HttpResponse(
        body=res.body,
        status_code=res.status_code,
        mimetype=res.content_type.split(";")[0],
        headers=res.headers,
    )
