"""Proving Check 1a: lifecycle, ETag fault-injection, AckNonces, and Azurite emulator tests."""

from __future__ import annotations

import json
import os
import uuid
from concurrent.futures import ThreadPoolExecutor

import pytest

from paging_core.ack_handlers import AckService
from paging_core.intake_handlers import IncidentLockManager, IntakeConfig, compute_dedup_key
from paging_core.storage import (
    AzureQueueStore,
    AzureTableStore,
    InMemoryQueueStore,
    InMemoryTableStore,
)
from tests.conftest import (
    ACK_BASE_URL,
    CANARY_RULE_ID,
    TEST_SUB_ID,
    RecordingChannelSender,
    RecordingDurableClient,
    RsaTestIssuer,
    make_ack_easy_auth_cfg,
    make_common_alert_body,
    make_easy_auth_headers,
    make_intake_entra_cfg,
    make_secret_store,
)


class Clock:
    def __init__(self, initial: int = 1_765_825_200) -> None:
        self.now = initial

    def __call__(self) -> int:
        return self.now


def _build_env(clock: Clock | None = None):
    clk = clock or Clock()
    locks = InMemoryTableStore()
    tombstones = InMemoryTableStore()
    nonces = InMemoryTableStore()
    schedule = InMemoryTableStore()
    overrides = InMemoryTableStore()
    ack_queue = InMemoryQueueStore()
    durable = RecordingDurableClient()
    sender = RecordingChannelSender()
    secrets = make_secret_store()
    issuer = RsaTestIssuer()

    schedule.upsert_no_etag({"PartitionKey": "schedule", "RowKey": "primary", "recipient": "alice"})
    schedule.upsert_no_etag({"PartitionKey": "schedule", "RowKey": "secondary", "recipient": "bob"})

    mgr = IncidentLockManager(
        incident_locks=locks,
        resolved_tombstones=tombstones,
        ack_nonces=nonces,
        on_call_schedule=schedule,
        on_call_overrides=overrides,
        durable_client=durable,
        secret_store=secrets,
        channel_sender=sender,
        now_fn=clk,
        sleep_fn=lambda _s: None,
    )
    ack_svc = AckService(
        easy_auth_config=make_ack_easy_auth_cfg(),
        secret_store=secrets,
        incident_locks=locks,
        ack_nonces=nonces,
        ack_events_queue=ack_queue,
        now_fn=clk,
        sleep_fn=lambda _s: None,
    )
    cfg = IntakeConfig(
        entra_config=make_intake_entra_cfg(issuer),
        allowed_subscription_ids=frozenset({TEST_SUB_ID}),
        canary_alert_rule_id=CANARY_RULE_ID,
        ack_base_url=ACK_BASE_URL,
    )
    return mgr, ack_svc, cfg, issuer, locks, tombstones, nonces, ack_queue, durable, sender, clk


def test_canary_archives_directly_without_durable_or_primary_page() -> None:
    mgr, _, cfg, issuer, locks, _, _, _, durable, sender, _ = _build_env()
    token = issuer.issue_token()
    body = make_common_alert_body(alert_rule="alert-avd-paging-canary", rule_id=CANARY_RULE_ID)
    res = mgr.handle_alert_http(body, {"Authorization": f"Bearer {token}"}, cfg)
    assert res.status_code == 200
    assert res.body["status"] == "canary_archived"
    assert len(locks.list_entities("active")) == 0
    history = locks.list_entities("history")
    assert len(history) == 1
    assert history[0]["RowKey"].startswith(f"{res.body['dedupKey']}_")
    assert len(durable.instances) == 0
    assert len(sender.sent) == 0


def test_412_retry_exhaustion_returns_429_and_start_new_failure_retains_active() -> None:
    mgr, _, cfg, issuer, locks, _, _, _, durable, _, _ = _build_env()
    token = issuer.issue_token()
    body = make_common_alert_body()

    # 1. Durable start_new fails -> active lock retained + HTTP 429 Retry-After: 5
    durable.fail_start_new_remaining = 1
    r1 = mgr.handle_alert_http(body, {"Authorization": f"Bearer {token}"}, cfg)
    assert r1.status_code == 429
    assert r1.headers == {"Retry-After": "5"}
    active = locks.list_entities("active")
    assert len(active) == 1
    first_instance = active[0]["instanceId"]

    # 2. Retry inside 5m startup grace recovers by starting the retained instanceId idempotently
    r2 = mgr.handle_alert_http(body, {"Authorization": f"Bearer {token}"}, cfg)
    assert r2.status_code == 202
    assert r2.body["instanceId"] == first_instance
    assert durable.get_status(first_instance) == "Running"

    # 3. 3 consecutive 412 conflicts exhaust retries -> HTTP 429
    locks.inject_412_remaining = 3
    r3 = mgr.handle_alert_http(body, {"Authorization": f"Bearer {token}"}, cfg)
    assert r3.status_code == 429
    assert r3.headers == {"Retry-After": "5"}


def test_409_then_404_concurrent_delete_retries_cleanly() -> None:
    mgr, _, cfg, issuer, locks, _, _, _, _, _, _ = _build_env()
    token = issuer.issue_token()
    locks.inject_409_then_delete_next = True
    res = mgr.handle_alert_http(make_common_alert_body(), {"Authorization": f"Bearer {token}"}, cfg)
    assert res.status_code == 202
    assert len(locks.list_entities("active")) == 1


def test_post_insert_tombstone_recheck_and_newer_resolved_guard() -> None:
    clk = Clock(1_797_361_200)
    mgr, _, cfg, issuer, locks, tombstones, _, _, durable, _, _ = _build_env(clk)
    token = issuer.issue_token()

    # Inject a concurrent Resolved arriving right before Fired finishes tombstones check
    fired_body = make_common_alert_body(fired_iso="2026-12-15T19:00:00Z")
    dedup = compute_dedup_key(
        "avd-hostpool-unhealthy",
        [
            f"/subscriptions/{TEST_SUB_ID}/resourceGroups/rg-avd/providers/Microsoft.DesktopVirtualization/hostPools/vdpool-01"
        ],
    )

    # First insert a newer tombstone (19:05:00Z) and test that an older Resolved (19:01:00Z) does NOT overwrite it.
    r_new = mgr.handle_alert_http(
        make_common_alert_body(condition="Resolved", fired_iso="2026-12-15T19:05:00Z"),
        {"Authorization": f"Bearer {token}"},
        cfg,
    )
    assert r_new.status_code == 200
    r_old = mgr.handle_alert_http(
        make_common_alert_body(condition="Resolved", fired_iso="2026-12-15T19:01:00Z"),
        {"Authorization": f"Bearer {token}"},
        cfg,
    )
    assert r_old.status_code == 200
    tomb = tombstones.get_entity("tombstone", dedup)
    assert tomb["resolvedAtEpoch"] > 1_797_361_200

    # Firing with firedDateTime <= tombstone is suppressed and archived directly to history.
    r_fire = mgr.handle_alert_http(fired_body, {"Authorization": f"Bearer {token}"}, cfg)
    assert r_fire.status_code == 200
    assert len(locks.list_entities("active")) == 0
    assert len(locks.list_entities("history")) == 1
    assert len(durable.instances) == 0

    # Inject a concurrent tombstone BETWEEN create_entity and post-insert re-check -> suppressed_post_insert
    clk.now += 500
    fired_body_2 = make_common_alert_body(fired_iso="2026-12-15T19:10:00Z")
    injected_once = False

    def _inject_race(pk: str, rk: str) -> None:
        nonlocal injected_once
        if (
            not injected_once
            and pk == "tombstone"
            and rk == dedup
            and len(locks.list_entities("active")) == 1
        ):
            injected_once = True
            tombstones.upsert_no_etag(
                {
                    "PartitionKey": "tombstone",
                    "RowKey": dedup,
                    "resolvedAtEpoch": clk.now + 300,
                    "expiresAtUtc": clk.now + 600,
                }
            )

    tombstones.on_before_read = _inject_race
    r_post = mgr.handle_alert_http(fired_body_2, {"Authorization": f"Bearer {token}"}, cfg)
    tombstones.on_before_read = None
    assert r_post.status_code == 200
    assert r_post.body["status"] == "suppressed_post_insert"
    assert len(locks.list_entities("active")) == 0


def test_resolved_http_fallback_and_stale_lock_rotation() -> None:
    clk = Clock(1_797_361_200)
    mgr, _, cfg, issuer, locks, tombstones, _, _, durable, _, _ = _build_env(clk)
    token = issuer.issue_token()

    r1 = mgr.handle_alert_http(make_common_alert_body(), {"Authorization": f"Bearer {token}"}, cfg)
    assert r1.status_code == 202
    inst1 = r1.body["instanceId"]
    dedup = r1.body["dedupKey"]

    # If raise_event fails 3 times on Resolved, HTTP archives active so "resolving" never strands.
    durable.raise_event_fail_remaining = 3
    r_res = mgr.handle_alert_http(
        make_common_alert_body(condition="Resolved", fired_iso="2026-12-15T19:05:00Z"),
        {"Authorization": f"Bearer {token}"},
        cfg,
    )
    assert r_res.status_code == 202
    assert len(locks.list_entities("active")) == 0
    assert len(locks.list_entities("history")) == 1
    assert tombstones.get_entity("tombstone", dedup)["resolvedAtEpoch"] > 0

    # New incident after tombstone expiry (5m+) gets unique <dedupKey>_<instanceId>
    clk.now += 400
    r2 = mgr.handle_alert_http(
        make_common_alert_body(fired_iso="2026-12-15T19:08:00Z"),
        {"Authorization": f"Bearer {token}"},
        cfg,
    )
    assert r2.status_code == 202
    inst2 = r2.body["instanceId"]
    assert inst2 != inst1

    # Expire lease + mark Durable Failed + inject stale ackedByOid -> rotation must replace row cleanly!
    cur = locks.get_entity("active", dedup)
    locks.update_entity(
        {"PartitionKey": "active", "RowKey": dedup, "ackedByOid": "stale-oid"}, cur["_etag"]
    )
    clk.now += 700
    durable.instances[inst2]["status"] = "Failed"
    r3 = mgr.handle_alert_http(
        make_common_alert_body(fired_iso="2026-12-15T19:20:00Z"),
        {"Authorization": f"Bearer {token}"},
        cfg,
    )
    assert r3.status_code == 202
    assert r3.body["status"] == "accepted_rotated"
    assert r3.body["instanceId"] != inst2
    assert "ackedByOid" not in locks.get_entity("active", dedup)
    assert len(locks.list_entities("history")) == 2


def test_ack_commit_before_raise_event_16h_acked_guard_and_poison_recovery() -> None:
    clk = Clock(1_797_361_200)
    mgr, ack_svc, cfg, issuer, locks, _, nonces, ack_queue, durable, sender, _ = _build_env(clk)
    token = issuer.issue_token()

    r1 = mgr.handle_alert_http(make_common_alert_body(), {"Authorization": f"Bearer {token}"}, cfg)
    assert r1.status_code == 202
    dedup = r1.body["dedupKey"]
    inst = r1.body["instanceId"]

    # Send Primary page to mint signed ackUrl (exp = createdAt + 18h)
    redacted = mgr.send_page(
        {
            "dedupKey": dedup,
            "instanceId": inst,
            "createdAtUtc": clk.now,
            "ackExpEpoch": clk.now + (18 * 3600),
            "severity": "Sev1",
            "monitorCondition": "Fired",
            "firedAtUtc": "2026-12-15T19:00:00Z",
            "ruleLabel": "avd-hostpool-unhealthy",
            "resourceAlias": "vdpool-01",
        },
        "primary",
        ACK_BASE_URL,
    )
    ack_query = redacted["ackUrl"].split("?", 1)[1]
    qparams = dict(kv.split("=", 1) for kv in ack_query.split("&"))
    assert int(qparams["exp"]) == clk.now + (18 * 3600)

    # GET /api/ack is strictly read-only
    easy_headers = make_easy_auth_headers(roles=["Paging.Responder"])
    get_res = ack_svc.handle_get(qparams, easy_headers)
    assert get_res.status_code == 200
    assert len(nonces.list_entities("nonce")) == 0
    assert locks.get_entity("active", dedup)["state"] == "open"

    # Extract CSRF fields + cookie
    import re
    from urllib.parse import urlencode

    csrf_kid = re.search(r"name='csrfKid' value='([^']+)'", get_res.body).group(1)
    csrf_exp = re.search(r"name='csrfExp' value='([^']+)'", get_res.body).group(1)
    csrf_tok = re.search(r"name='csrfToken' value='([^']+)'", get_res.body).group(1)
    cookie_hdr = get_res.headers["Set-Cookie"].split(";", 1)[0]

    form_bytes = urlencode(
        {
            **qparams,
            "csrfKid": csrf_kid,
            "csrfExp": csrf_exp,
            "csrfToken": csrf_tok,
        }
    ).encode("utf-8")

    # Queue failure rolls back pending nonce so responder can retry!
    ack_queue.fail_next_send = True
    post_fail = ack_svc.handle_post(
        form_bytes,
        make_easy_auth_headers(roles=["Paging.Responder"], cookie=cookie_hdr),
    )
    assert post_fail.status_code == 503
    assert len(nonces.list_entities("nonce")) == 0

    # Successful POST inserts pending nonce & enqueues ack-events
    post_ok = ack_svc.handle_post(
        form_bytes,
        make_easy_auth_headers(roles=["Paging.Responder"], cookie=cookie_hdr),
    )
    assert post_ok.status_code == 202
    assert nonces.get_entity("nonce", qparams["nonce"])["status"] == "pending"
    assert len(ack_queue.messages) == 1

    # Simulate crash AFTER IncidentLocks state="acked" commit BEFORE raise_event("Ack"):
    durable.raise_event_fail_remaining = 1
    with pytest.raises(RuntimeError):
        mgr.handle_ack_event(ack_queue.messages[0])
    assert locks.get_entity("active", dedup)["state"] == "acked"
    assert nonces.get_entity("nonce", qparams["nonce"])["status"] == "pending"

    # 16h timer seeing state == "acked" must NOT delete active lock!
    timer_out = mgr.archive_and_clear_lock(
        dedup_key=dedup,
        expected_instance_id=inst,
        reason="max_16h_timeout",
        caller_stage="timer_16h",
    )
    assert timer_out == "acked"
    assert locks.get_entity("active", dedup)["state"] == "acked"

    # ack-events-poison re-drives raise_event("Ack") and marks nonce consumed!
    poison_out = mgr.handle_ack_poison_event(ack_queue.messages[0], ACK_BASE_URL)
    assert poison_out == "recovered"
    assert nonces.get_entity("nonce", qparams["nonce"])["status"] == "consumed"
    assert any(evt[0] == inst and evt[1] == "Ack" for evt in durable.events)

    # Unrecoverable poison message (including dead orchestration raise_event failure) writes PartitionKey="poison" + alert
    bad_msg = {
        "dedupKey": "f" * 64,
        "instanceId": f"{'f' * 16}-1765825200000-{'f' * 32}",
        "nonce": "e" * 32,
    }
    poison_arch = mgr.handle_ack_poison_event(bad_msg, ACK_BASE_URL)
    assert poison_arch == "archived_poison"
    assert len(locks.list_entities("poison")) == 1
    assert any(s["tier"] == "poison" for s in sender.sent)

    # Dead orchestration raise_event error on an acked lock still falls through to PartitionKey="poison"
    locks.create_entity(
        {
            "PartitionKey": "active",
            "RowKey": "d" * 64,
            "instanceId": f"{'d' * 16}-1765825200000-{'d' * 32}",
            "state": "acked",
        }
    )
    nonces.create_entity({"PartitionKey": "nonce", "RowKey": "c" * 32, "status": "pending"})
    durable.raise_event_fail_remaining = 1
    dead_arch = mgr.handle_ack_poison_event(
        {
            "dedupKey": "d" * 64,
            "instanceId": f"{'d' * 16}-1765825200000-{'d' * 32}",
            "nonce": "c" * 32,
        },
        ACK_BASE_URL,
    )
    assert dead_arch == "archived_poison"
    assert len(locks.list_entities("poison")) == 2
    # Non-hex malformed poison message still archives cleanly without ValueError
    malformed_arch = mgr.handle_ack_poison_event(
        {"dedupKey": "Z" * 64, "instanceId": "X" * 63, "nonce": "n"}, ACK_BASE_URL
    )
    assert malformed_arch == "archived_poison"
    assert len(locks.list_entities("poison")) == 3


def test_10_concurrent_fired_ack_resolved_race() -> None:
    mgr, _, cfg, issuer, _locks, _, _, _, _, _, _ = _build_env()
    token = issuer.issue_token()
    bodies = [
        make_common_alert_body(
            alert_rule=f"rule-{i % 3}",
            condition="Resolved" if i % 4 == 3 else "Fired",
            fired_iso="2026-12-15T19:00:00Z",
        )
        for i in range(10)
    ]

    def _send(b: bytes) -> int:
        return mgr.handle_alert_http(b, {"Authorization": f"Bearer {token}"}, cfg).status_code

    with ThreadPoolExecutor(max_workers=5) as pool:
        codes = list(pool.map(_send, bodies))

    assert all(code in (200, 202, 429) for code in codes)


def test_azurite_real_table_and_queue_roundtrip() -> None:
    conn = os.environ.get("AZURITE_CONNECTION_STRING")
    if not conn:
        pytest.skip("AZURITE_CONNECTION_STRING not set")

    suffix = uuid.uuid4().hex[:8]
    locks = AzureTableStore(table_name=f"IncidentLocks{suffix}", connection_string=conn)
    tombstones = AzureTableStore(table_name=f"ResolvedTombstones{suffix}", connection_string=conn)
    nonces = AzureTableStore(table_name=f"AckNonces{suffix}", connection_string=conn)
    schedule = AzureTableStore(table_name=f"OnCallSchedule{suffix}", connection_string=conn)
    overrides = AzureTableStore(table_name=f"OnCallOverrides{suffix}", connection_string=conn)
    ack_q = AzureQueueStore(queue_name=f"ackevents{suffix}", connection_string=conn)

    for tbl in (locks, tombstones, nonces, schedule, overrides):
        tbl.create_table_if_not_exists()
    ack_q.create_queue_if_not_exists()

    clk = Clock()
    durable = RecordingDurableClient()
    sender = RecordingChannelSender()
    secrets = make_secret_store()
    issuer = RsaTestIssuer()
    mgr = IncidentLockManager(
        incident_locks=locks,
        resolved_tombstones=tombstones,
        ack_nonces=nonces,
        on_call_schedule=schedule,
        on_call_overrides=overrides,
        durable_client=durable,
        secret_store=secrets,
        channel_sender=sender,
        now_fn=clk,
        sleep_fn=lambda _s: None,
    )
    ack_svc = AckService(
        easy_auth_config=make_ack_easy_auth_cfg(),
        secret_store=secrets,
        incident_locks=locks,
        ack_nonces=nonces,
        ack_events_queue=ack_q,
        now_fn=clk,
        sleep_fn=lambda _s: None,
    )
    cfg = IntakeConfig(
        entra_config=make_intake_entra_cfg(issuer),
        allowed_subscription_ids=frozenset({TEST_SUB_ID}),
        canary_alert_rule_id=CANARY_RULE_ID,
        ack_base_url=ACK_BASE_URL,
    )

    token = issuer.issue_token()
    res = mgr.handle_alert_http(make_common_alert_body(), {"Authorization": f"Bearer {token}"}, cfg)
    assert res.status_code == 202
    dedup = res.body["dedupKey"]
    inst = res.body["instanceId"]

    redacted = mgr.send_page(
        {
            "dedupKey": dedup,
            "instanceId": inst,
            "createdAtUtc": clk.now,
            "ackExpEpoch": clk.now + (18 * 3600),
            "severity": "Sev1",
            "monitorCondition": "Fired",
            "firedAtUtc": "2026-12-15T19:00:00Z",
            "ruleLabel": "avd-hostpool-unhealthy",
            "resourceAlias": "vdpool-01",
        },
        "primary",
        ACK_BASE_URL,
    )
    qparams = dict(kv.split("=", 1) for kv in redacted["ackUrl"].split("?", 1)[1].split("&"))
    get_res = ack_svc.handle_get(qparams, make_easy_auth_headers(roles=["Paging.Responder"]))
    assert get_res.status_code == 200

    import re
    from urllib.parse import urlencode

    csrf_kid = re.search(r"name='csrfKid' value='([^']+)'", get_res.body).group(1)
    csrf_exp = re.search(r"name='csrfExp' value='([^']+)'", get_res.body).group(1)
    csrf_tok = re.search(r"name='csrfToken' value='([^']+)'", get_res.body).group(1)
    cookie_hdr = get_res.headers["Set-Cookie"].split(";", 1)[0]
    post_res = ack_svc.handle_post(
        urlencode(
            {**qparams, "csrfKid": csrf_kid, "csrfExp": csrf_exp, "csrfToken": csrf_tok}
        ).encode("utf-8"),
        make_easy_auth_headers(roles=["Paging.Responder"], cookie=cookie_hdr),
    )
    assert post_res.status_code == 202

    msgs = ack_q.receive_messages(max_messages=1)
    assert len(msgs) == 1
    out = mgr.handle_ack_event(json.loads(msgs[0].content))
    assert out == "acked"
    assert locks.get_entity("active", dedup)["state"] == "acked"
    assert nonces.get_entity("nonce", qparams["nonce"])["status"] == "consumed"


def test_orchestrator_steps_3_4_and_16h_acked_transition() -> None:
    """Drive alert_escalation_orchestrator directly across Step 3, Step 4 (6 cycles + 16h->12h), and Resolved."""
    from datetime import UTC, datetime, timedelta

    from paging_core.intake_handlers import run_escalation_orchestration

    class _FakeTask:
        def __init__(self, kind: str, payload=None) -> None:
            self.kind = kind
            self.payload = payload
            self.canceled = False

        def cancel(self) -> None:
            self.canceled = True

    class _FakeContext:
        def __init__(self, inp: dict, scenario: list[str], activity_handlers: dict) -> None:
            self._inp = inp
            self._scenario = list(scenario)
            self._activities = activity_handlers
            self.current_utc_datetime = datetime(2026, 12, 15, 19, 0, tzinfo=UTC)
            self.calls: list[tuple[str, dict]] = []

        def get_input(self) -> dict:
            return self._inp

        def call_activity(self, name: str, params: dict):
            self.calls.append((name, params))
            return ("activity", self._activities[name](params))

        def wait_for_external_event(self, name: str) -> _FakeTask:
            return _FakeTask(name)

        def create_timer(self, fire_at: datetime) -> _FakeTask:
            self.current_utc_datetime = fire_at
            return _FakeTask("timer", fire_at)

        def task_any(self, tasks: list[_FakeTask]):
            win_kind = self._scenario.pop(0)
            chosen = next(t for t in tasks if t.kind == win_kind)
            return ("task_any", chosen)

    def _run_orch(ctx: _FakeContext) -> str:
        gen = run_escalation_orchestration(ctx)
        sent = None
        while True:
            try:
                _tag, val = gen.send(sent)
                sent = val
            except StopIteration as stop:
                return str(stop.value)

    base_input = {
        "dedupKey": "a" * 64,
        "instanceId": f"{'a' * 16}-1765825200000-{'b' * 32}",
        "createdAtUtc": 1_765_825_200,
    }

    # Case A: Resolved in Step 4 cycle 1 archives and exits cleanly
    archived: list[dict] = []
    ctx_a = _FakeContext(
        base_input,
        ["timer", "Resolved"],
        {
            "check_active_lock_activity": lambda _p: {"status": "ok", "state": "open"},
            "send_page_activity": lambda _p: {"status": "sent"},
            "archive_and_clear_lock_activity": lambda p: archived.append(p) or "archived",
        },
    )
    assert _run_orch(ctx_a) == "resolved_step4"
    assert archived[-1]["reason"] == "resolved_cycle_0"

    # Case B: 6 cycles expire -> mark_escalated_max -> 16h timer sees state=='acked' -> 12h post-Ack wait -> Resolved
    archived_b: list[dict] = []
    ctx_b = _FakeContext(
        base_input,
        ["timer", "timer", "timer", "timer", "timer", "timer", "timer", "timer", "Resolved"],
        {
            "check_active_lock_activity": lambda _p: {"status": "ok", "state": "open"},
            "send_page_activity": lambda _p: {"status": "sent"},
            "mark_escalated_max_activity": lambda _p: "escalated_max",
            "archive_and_clear_lock_activity": lambda p: (
                "acked"
                if p.get("callerStage") == "timer_16h"
                else (archived_b.append(p) or "archived")
            ),
        },
    )
    assert _run_orch(ctx_b) == "resolved_post_ack"
    assert any(c[0] == "mark_escalated_max_activity" for c in ctx_b.calls)
    assert archived_b[-1]["reason"] == "resolved_post_ack"
    assert ctx_b.current_utc_datetime >= datetime(2026, 12, 15, 19, 0, tzinfo=UTC) + timedelta(
        hours=28
    )

    # Case C: mark_escalated_max returns "missing" -> abort cleanly without waiting 16h
    ctx_c = _FakeContext(
        base_input,
        ["timer", "timer", "timer", "timer", "timer", "timer", "timer"],
        {
            "check_active_lock_activity": lambda _p: {"status": "ok", "state": "open"},
            "send_page_activity": lambda _p: {"status": "sent"},
            "mark_escalated_max_activity": lambda _p: "missing",
        },
    )
    assert _run_orch(ctx_c) == "aborted"
