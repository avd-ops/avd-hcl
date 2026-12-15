"""Fail-closed outbound payload redaction and allowlist validation."""

from __future__ import annotations

import re
from urllib.parse import parse_qs, urlparse

REDACTED_FIELD = "redacted-field"
MAX_ACK_URL_LENGTH = 512

INCIDENT_REF_RE = re.compile(r"^[a-f0-9-]{16,64}$")
SEVERITY_RE = re.compile(r"^Sev[0-4]$")
MONITOR_CONDITIONS = frozenset({"Fired", "Resolved"})
ISO_UTC_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z$")
SAFE_TEXT_RE = re.compile(r"^[A-Za-z0-9 .:-]{1,256}$")

# Fail-closed leakage detectors for free-form text fields.
UUID_RE = re.compile(
    r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}",
    re.IGNORECASE,
)
ARM_PATH_RE = re.compile(
    r"/(?:subscriptions|providers|resourcegroups)/",
    re.IGNORECASE,
)
ALERT_CONTEXT_RE = re.compile(r"alertcontext", re.IGNORECASE)
URL_SCHEME_RE = re.compile(r"https?://", re.IGNORECASE)
DOMAIN_LIKE_RE = re.compile(r"\b[A-Za-z0-9-]+\.[A-Za-z]{2,}\b")
IPV4_RE = re.compile(r"\b(?:\d{1,3}\.){3}\d{1,3}\b")
IPV6_RE = re.compile(
    r"(?:(?:[0-9a-fA-F]{1,4}:){2,7}[0-9a-fA-F]{1,4}|(?:[0-9a-fA-F]{1,4}:)*::(?:[0-9a-fA-F]{1,4}:)*[0-9a-fA-F]{0,4})"
)
DOUBLE_COLON_RE = re.compile(r"::")
AT_MENTION_RE = re.compile(r"@[A-Za-z0-9_.-]+")


def contains_control_char(value: str) -> bool:
    return any(ord(ch) < 32 or ord(ch) == 127 for ch in value)


def contains_forbidden_pattern(value: str) -> bool:
    if contains_control_char(value):
        return True
    for pattern in (
        UUID_RE,
        ARM_PATH_RE,
        ALERT_CONTEXT_RE,
        URL_SCHEME_RE,
        DOMAIN_LIKE_RE,
        IPV4_RE,
        IPV6_RE,
        DOUBLE_COLON_RE,
        AT_MENTION_RE,
    ):
        if pattern.search(value):
            return True
    return False


def sanitize_text_field(value: object) -> str:
    """Allowlist safe ASCII summary strings; fail closed to redacted-field."""
    if not isinstance(value, str):
        return REDACTED_FIELD
    candidate = value.strip()
    if not candidate or contains_forbidden_pattern(candidate):
        return REDACTED_FIELD
    if not SAFE_TEXT_RE.fullmatch(candidate):
        return REDACTED_FIELD
    return candidate


def sanitize_enum(value: object, pattern: re.Pattern[str] | frozenset[str]) -> str:
    if not isinstance(value, str):
        return REDACTED_FIELD
    candidate = value.strip()
    if contains_forbidden_pattern(candidate):
        return REDACTED_FIELD
    if isinstance(pattern, frozenset):
        return candidate if candidate in pattern else REDACTED_FIELD
    return candidate if pattern.fullmatch(candidate) else REDACTED_FIELD


def validate_ack_url(ack_url: object, expected_prefix: str) -> str:
    """Ensure ackUrl is <= 512 chars and strictly matches the pinned ack host prefix."""
    if not isinstance(ack_url, str) or not expected_prefix:
        raise ValueError("Invalid ackUrl or missing expected prefix.")
    if len(ack_url) > MAX_ACK_URL_LENGTH or contains_control_char(ack_url):
        raise ValueError("ackUrl exceeds 512 chars or contains control characters.")
    if not ack_url.startswith(expected_prefix):
        raise ValueError("ackUrl prefix mismatch.")
    parsed = urlparse(ack_url)
    expected = urlparse(expected_prefix)
    if (
        parsed.scheme != "https"
        or parsed.netloc != expected.netloc
        or parsed.path != expected.path
        or parsed.fragment
    ):
        raise ValueError("ackUrl failed strict origin/path validation.")
    query = parse_qs(parsed.query, strict_parsing=True)
    required_keys = {"dedupKey", "instanceId", "kid", "exp", "nonce", "sig"}
    if set(query.keys()) != required_keys:
        raise ValueError("ackUrl query parameter set mismatch.")
    return ack_url


def build_redacted_outbound_payload(
    *,
    incident_ref: object,
    severity: object,
    monitor_condition: object,
    fired_at_utc: object,
    rule_label: object,
    resource_alias: object,
    ack_url: object,
    expected_ack_prefix: str,
) -> dict[str, str]:
    """Build a strictly sanitized, fail-closed outbound notification payload."""
    validated_ack_url = validate_ack_url(ack_url, expected_ack_prefix)
    return {
        "incidentRef": sanitize_enum(incident_ref, INCIDENT_REF_RE),
        "severity": sanitize_enum(severity, SEVERITY_RE),
        "monitorCondition": sanitize_enum(monitor_condition, MONITOR_CONDITIONS),
        "firedAtUtc": sanitize_enum(fired_at_utc, ISO_UTC_RE),
        "ruleLabel": sanitize_text_field(rule_label),
        "resourceAlias": sanitize_text_field(resource_alias),
        "ackUrl": validated_ack_url,
    }


def extract_resource_alias(target_id: str) -> str:
    """Extract only the final safe leaf resource name, never full ARM paths or sub IDs."""
    if not isinstance(target_id, str) or not target_id.strip():
        return REDACTED_FIELD
    leaf = target_id.rstrip("/").rsplit("/", 1)[-1]
    return sanitize_text_field(leaf)
