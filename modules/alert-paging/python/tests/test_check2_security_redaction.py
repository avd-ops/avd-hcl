"""Proving Check 2: negative auth, CSRF/HMAC rotation, Easy Auth, and fail-closed redaction."""

from __future__ import annotations

import re
from urllib.parse import urlencode

import pytest

from paging_core.ack_handlers import STRICT_CSP, AckService
from paging_core.crypto import KeyVaultSecretStore, build_ack_url
from paging_core.intake_handlers import IncidentLockManager, IntakeConfig, compute_dedup_key
from paging_core.redaction import REDACTED_FIELD, build_redacted_outbound_payload
from paging_core.storage import InMemoryQueueStore, InMemoryTableStore
from tests.conftest import (
    ACK_BASE_URL,
    CANARY_RULE_ID,
    CSRF_KID_OLD,
    HMAC_KID_OLD,
    OTHER_SUB_ID,
    RESPONDER_GROUP_ID,
    RESPONDER_OID,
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


def _setup_intake():
    locks = InMemoryTableStore()
    tombstones = InMemoryTableStore()
    nonces = InMemoryTableStore()
    schedule = InMemoryTableStore()
    overrides = InMemoryTableStore()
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
        now_fn=lambda: 1_765_825_200,
        sleep_fn=lambda _s: None,
    )
    cfg = IntakeConfig(
        entra_config=make_intake_entra_cfg(issuer),
        allowed_subscription_ids=frozenset({TEST_SUB_ID}),
        canary_alert_rule_id=CANARY_RULE_ID,
        ack_base_url=ACK_BASE_URL,
    )
    return mgr, cfg, issuer, locks


def test_intake_rejects_unpinned_jwts_forged_appid_and_bad_target_ids() -> None:
    mgr, cfg, issuer, _ = _setup_intake()
    valid_body = make_common_alert_body()

    # Missing bearer -> 401
    assert mgr.handle_alert_http(valid_body, {}, cfg).status_code == 401

    # Wrong audience (guard token replayed to intake) -> 401
    bad_aud = issuer.issue_token(aud="api://func-paging-guard")
    assert (
        mgr.handle_alert_http(valid_body, {"Authorization": f"Bearer {bad_aud}"}, cfg).status_code
        == 401
    )

    # Wrong tenant issuer -> 401
    bad_iss = issuer.issue_token(
        iss="https://login.microsoftonline.com/00000000-0000-0000-0000-000000000088/v2.0"
    )
    assert (
        mgr.handle_alert_http(valid_body, {"Authorization": f"Bearer {bad_iss}"}, cfg).status_code
        == 401
    )

    # Forged / unallowlisted appid -> 403
    bad_app = issuer.issue_token(appid="00000000-0000-0000-0000-000000000077")
    assert (
        mgr.handle_alert_http(valid_body, {"Authorization": f"Bearer {bad_app}"}, cfg).status_code
        == 403
    )

    good_tok = issuer.issue_token()

    # Oversized > 64 KB -> 413
    huge = b"{" + b" " * 65537 + b"}"
    assert (
        mgr.handle_alert_http(huge, {"Authorization": f"Bearer {good_tok}"}, cfg).status_code == 413
    )

    # Empty alertTargetIDs -> 403
    empty_targets = make_common_alert_body(target_ids=[])
    assert (
        mgr.handle_alert_http(
            empty_targets, {"Authorization": f"Bearer {good_tok}"}, cfg
        ).status_code
        == 403
    )

    # Unonboarded subscription -> 403
    unonboarded = make_common_alert_body(sub_id=OTHER_SUB_ID)
    assert (
        mgr.handle_alert_http(unonboarded, {"Authorization": f"Bearer {good_tok}"}, cfg).status_code
        == 403
    )

    # Mixed subscriptions in alertTargetIDs -> 403
    mixed = make_common_alert_body(
        target_ids=[
            f"/subscriptions/{TEST_SUB_ID}/resourceGroups/rg-1/providers/Microsoft.Compute/virtualMachines/vm1",
            f"/subscriptions/{OTHER_SUB_ID}/resourceGroups/rg-2/providers/Microsoft.Compute/virtualMachines/vm2",
        ]
    )
    assert (
        mgr.handle_alert_http(mixed, {"Authorization": f"Bearer {good_tok}"}, cfg).status_code
        == 403
    )

    # Spoofed canary without pinned rule resource ID -> 403
    spoof_canary = make_common_alert_body(alert_rule="paging-canary", rule_id=None)
    assert (
        mgr.handle_alert_http(
            spoof_canary, {"Authorization": f"Bearer {good_tok}"}, cfg
        ).status_code
        == 403
    )


def test_ack_negative_auth_csrf_kid_allowlist_and_dual_version_rotation() -> None:
    now = 1_765_825_200
    locks = InMemoryTableStore()
    nonces = InMemoryTableStore()
    ack_q = InMemoryQueueStore()
    base_secrets = make_secret_store()

    # Spy SecretClient proving KeyVaultSecretStore checks regex + allowlist BEFORE calling KV SDK.
    kv_sdk_calls: list[tuple[str, str]] = []

    class _FakeKvSecret:
        def __init__(self, value: str) -> None:
            self.value = value

    class _SpyKvClient:
        def get_secret(self, name: str, version: str = "") -> _FakeKvSecret:
            kv_sdk_calls.append((name, version))
            return _FakeKvSecret(base_secrets.get_secret_version(name, version).decode("utf-8"))

    secrets = KeyVaultSecretStore(
        vault_url="https://kv-test.vault.azure.net/",
        allowlisted_versions={
            "ack-hmac": set(base_secrets._allowlist["ack-hmac"]),
            "ack-csrf": set(base_secrets._allowlist["ack-csrf"]),
        },
        current_versions=dict(base_secrets._current),
        client=_SpyKvClient(),
    )

    ack_svc = AckService(
        easy_auth_config=make_ack_easy_auth_cfg(),
        secret_store=secrets,
        incident_locks=locks,
        ack_nonces=nonces,
        ack_events_queue=ack_q,
        now_fn=lambda: now,
        sleep_fn=lambda _s: None,
    )

    dedup = compute_dedup_key(
        "rule-a",
        [f"/subscriptions/{TEST_SUB_ID}/resourceGroups/rg/providers/Microsoft.Web/sites/s1"],
    )
    inst = f"{dedup[:16]}-1765825200000-{'a' * 32}"
    locks.create_entity(
        {"PartitionKey": "active", "RowKey": dedup, "instanceId": inst, "state": "open"}
    )

    # Issue ackUrl using PREVIOUS rotated HMAC kid (dual-version >= 24h rotation grace)
    ack_url = build_ack_url(
        ack_base_url=ACK_BASE_URL,
        store=secrets,
        dedup_key=dedup,
        instance_id=inst,
        exp=now + 3600,
        nonce="1" * 32,
        kid=HMAC_KID_OLD,
    )
    qparams = dict(kv.split("=", 1) for kv in ack_url.split("?", 1)[1].split("&"))

    # Cross-tenant user rejected (403); missing group/role rejected (403)
    assert (
        ack_svc.handle_get(
            qparams,
            make_easy_auth_headers(
                tid="00000000-0000-0000-0000-000000000088", groups=[RESPONDER_GROUP_ID]
            ),
        ).status_code
        == 403
    )
    assert ack_svc.handle_get(qparams, make_easy_auth_headers()).status_code == 403

    # Authorized group responder succeeds on GET with strict CSP + X-Frame-Options
    get_res = ack_svc.handle_get(qparams, make_easy_auth_headers(groups=[RESPONDER_GROUP_ID]))
    assert get_res.status_code == 200
    assert get_res.headers["Content-Security-Policy"] == STRICT_CSP
    assert get_res.headers["X-Frame-Options"] == "DENY"
    assert "HttpOnly; SameSite=Lax; Secure" in get_res.headers["Set-Cookie"]

    csrf_kid = re.search(r"name='csrfKid' value='([^']+)'", get_res.body).group(1)
    csrf_exp = re.search(r"name='csrfExp' value='([^']+)'", get_res.body).group(1)
    csrf_tok = re.search(r"name='csrfToken' value='([^']+)'", get_res.body).group(1)
    cookie_hdr = get_res.headers["Set-Cookie"].split(";", 1)[0]

    # Non-32-hex csrfKid and unallowlisted 32-hex csrfKid fail BEFORE any KV SDK call
    kv_sdk_calls.clear()
    bad_kid_form = urlencode(
        {**qparams, "csrfKid": "../ack-hmac", "csrfExp": csrf_exp, "csrfToken": csrf_tok}
    ).encode()
    assert (
        ack_svc.handle_post(
            bad_kid_form, make_easy_auth_headers(groups=[RESPONDER_GROUP_ID], cookie=cookie_hdr)
        ).status_code
        == 403
    )
    unallowlisted_kid_form = urlencode(
        {**qparams, "csrfKid": "e" * 32, "csrfExp": csrf_exp, "csrfToken": csrf_tok}
    ).encode()
    assert (
        ack_svc.handle_post(
            unallowlisted_kid_form,
            make_easy_auth_headers(groups=[RESPONDER_GROUP_ID], cookie=cookie_hdr),
        ).status_code
        == 403
    )
    assert kv_sdk_calls == []

    # Expired csrfExp rejected (403)
    expired_csrf = urlencode(
        {**qparams, "csrfKid": csrf_kid, "csrfExp": str(now - 1), "csrfToken": csrf_tok}
    ).encode()
    assert (
        ack_svc.handle_post(
            expired_csrf, make_easy_auth_headers(groups=[RESPONDER_GROUP_ID], cookie=cookie_hdr)
        ).status_code
        == 403
    )

    # Different Entra oid rejected (CSRF oid binding) -> 403
    valid_form = urlencode(
        {**qparams, "csrfKid": csrf_kid, "csrfExp": csrf_exp, "csrfToken": csrf_tok}
    ).encode()
    assert (
        ack_svc.handle_post(
            valid_form,
            make_easy_auth_headers(
                oid="00000000-0000-0000-0000-000000000077",
                groups=[RESPONDER_GROUP_ID],
                cookie=cookie_hdr,
            ),
        ).status_code
        == 403
    )

    # Rotate ack-csrf current version while old csrfKid remains in allowlist -> existing GET form still works!
    secrets._current["ack-csrf"] = CSRF_KID_OLD  # type: ignore[attr-defined]
    post_ok = ack_svc.handle_post(
        valid_form,
        make_easy_auth_headers(oid=RESPONDER_OID, groups=[RESPONDER_GROUP_ID], cookie=cookie_hdr),
    )
    assert post_ok.status_code == 202

    # Replay same nonce -> 409
    replay = ack_svc.handle_post(
        valid_form,
        make_easy_auth_headers(oid=RESPONDER_OID, groups=[RESPONDER_GROUP_ID], cookie=cookie_hdr),
    )
    assert replay.status_code == 409


def test_outbound_redaction_fails_closed_on_all_leak_vectors() -> None:
    secrets = make_secret_store()
    ack_url = build_ack_url(
        ack_base_url=ACK_BASE_URL,
        store=secrets,
        dedup_key="a" * 64,
        instance_id=f"{'a' * 16}-1765825200000-{'b' * 32}",
        exp=1_765_828_800,
        nonce="c" * 32,
    )
    prefix = f"{ACK_BASE_URL}/api/ack?"

    unsafe_inputs = [
        f"rule-{TEST_SUB_ID}",
        "/subscriptions/00000000-0000-0000-0000-000000000010/resourceGroups/rg",
        "bad\nline",
        "bad\rline",
        "bad\x00null",
        "ping @everyone now",
        "ping @channel",
        "see https://evil.example/steal",
        "host internal.corp.local",
        "ip 10.20.30.40 failed",
        "ipv6 2001:db8::1 failed",
        "vm-2001:db8::1 failed",
        "leaked alertContext field",
    ]
    for bad in unsafe_inputs:
        out = build_redacted_outbound_payload(
            incident_ref=f"{'a' * 16}-1765825200000-{'b' * 32}",
            severity="Sev1",
            monitor_condition="Fired",
            fired_at_utc="2026-12-15T19:00:00Z",
            rule_label=bad,
            resource_alias=bad,
            ack_url=ack_url,
            expected_ack_prefix=prefix,
        )
        assert out["ruleLabel"] == REDACTED_FIELD, f"Failed to redact: {bad!r}"
        assert out["resourceAlias"] == REDACTED_FIELD, f"Failed to redact: {bad!r}"

    with pytest.raises(ValueError):
        build_redacted_outbound_payload(
            incident_ref=f"{'a' * 16}-1765825200000-{'b' * 32}",
            severity="Sev1",
            monitor_condition="Fired",
            fired_at_utc="2026-12-15T19:00:00Z",
            rule_label="safe-rule",
            resource_alias="vm-01",
            ack_url="https://attacker.example/api/ack?x=1",
            expected_ack_prefix=prefix,
        )
