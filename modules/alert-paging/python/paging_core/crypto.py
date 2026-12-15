"""HMAC-SHA256 ackUrl signing, stateless CSRF binding, and versioned Key Vault lookup."""

from __future__ import annotations

import base64
import hashlib
import hmac
import re
import time
from typing import Protocol

DEDUP_KEY_RE = re.compile(r"^[0-9a-f]{64}$")
INSTANCE_ID_RE = re.compile(r"^[0-9a-f]{16}-[0-9]{13}-[0-9a-f]{32}$")
KID_RE = re.compile(r"^[0-9a-f]{32}$")
EXP_RE = re.compile(r"^[0-9]{10}$")
NONCE_RE = re.compile(r"^[0-9a-f]{32}$")
SIG_RE = re.compile(r"^[A-Za-z0-9_-]{43,44}$")


class SecretAccessError(ValueError):
    """Raised when a secret version is invalid, unallowlisted, or unavailable."""


class SecretVersionStore(Protocol):
    """Reads exact secret versions without calling secrets/list on hot paths."""

    def get_secret_version(self, secret_name: str, version_id: str) -> bytes: ...

    def current_version(self, secret_name: str) -> str: ...


class StaticSecretStore:
    """In-memory / test secret store supporting >=24h dual-version rotation."""

    def __init__(
        self,
        secrets: dict[tuple[str, str], bytes],
        current_versions: dict[str, str],
        allowlisted_versions: dict[str, set[str]] | None = None,
    ) -> None:
        self._secrets = dict(secrets)
        self._current = dict(current_versions)
        if allowlisted_versions is not None:
            self._allowlist = {k: set(v) for k, v in allowlisted_versions.items()}
        else:
            self._allowlist: dict[str, set[str]] = {}
            for name, ver in self._secrets:
                self._allowlist.setdefault(name, set()).add(ver)

    def current_version(self, secret_name: str) -> str:
        ver = self._current.get(secret_name)
        if not ver or not KID_RE.fullmatch(ver):
            raise SecretAccessError(f"Missing current version for {secret_name}.")
        return ver

    def get_secret_version(self, secret_name: str, version_id: str) -> bytes:
        if not KID_RE.fullmatch(version_id):
            raise SecretAccessError("Version ID must be 32 lowercase hex characters.")
        if version_id not in self._allowlist.get(secret_name, set()):
            raise SecretAccessError(f"Version {version_id} is not allowlisted for {secret_name}.")
        val = self._secrets.get((secret_name, version_id))
        if val is None:
            raise SecretAccessError(f"Secret {secret_name}/{version_id} not found.")
        return val


class KeyVaultSecretStore:
    """Azure Key Vault exact-version reader with cached allowlist (zero secrets/list)."""

    def __init__(
        self,
        *,
        vault_url: str,
        allowlisted_versions: dict[str, set[str]],
        current_versions: dict[str, str],
        client=None,
        cache_ttl_seconds: int = 300,
    ) -> None:
        self._vault_url = vault_url
        self._allowlist = {k: set(v) for k, v in allowlisted_versions.items()}
        self._current = dict(current_versions)
        self._ttl = cache_ttl_seconds
        self._cache: dict[tuple[str, str], tuple[bytes, float]] = {}
        if client is None:
            from azure.identity import DefaultAzureCredential
            from azure.keyvault.secrets import SecretClient

            self._client = SecretClient(
                vault_url=vault_url,
                credential=DefaultAzureCredential(),
            )
        else:
            self._client = client

    def current_version(self, secret_name: str) -> str:
        ver = self._current.get(secret_name)
        if not ver or not KID_RE.fullmatch(ver):
            raise SecretAccessError(f"Missing current version for {secret_name}.")
        return ver

    def get_secret_version(self, secret_name: str, version_id: str) -> bytes:
        if not KID_RE.fullmatch(version_id):
            raise SecretAccessError("Version ID must be 32 lowercase hex characters.")
        if version_id not in self._allowlist.get(secret_name, set()):
            raise SecretAccessError(f"Version {version_id} is not allowlisted for {secret_name}.")
        now = time.monotonic()
        cached = self._cache.get((secret_name, version_id))
        if cached and cached[1] > now:
            return cached[0]
        secret = self._client.get_secret(secret_name, version=version_id)
        if not secret.value:
            raise SecretAccessError(f"Empty Key Vault secret value for {secret_name}.")
        raw = secret.value.encode("utf-8")
        self._cache[(secret_name, version_id)] = (raw, now + self._ttl)
        return raw


def _b64url_hmac(key: bytes, message: str) -> str:
    digest = hmac.new(key, message.encode("utf-8"), hashlib.sha256).digest()
    return base64.urlsafe_b64encode(digest).rstrip(b"=").decode("ascii")


def validate_ack_params(
    *,
    dedup_key: str,
    instance_id: str,
    kid: str,
    exp: str,
    nonce: str,
    sig: str,
) -> int:
    """Validate each ackUrl parameter independently and return exp as int."""
    if not DEDUP_KEY_RE.fullmatch(dedup_key or ""):
        raise ValueError("Invalid dedupKey format.")
    if not INSTANCE_ID_RE.fullmatch(instance_id or ""):
        raise ValueError("Invalid instanceId format.")
    if not KID_RE.fullmatch(kid or ""):
        raise ValueError("Invalid kid format.")
    if not EXP_RE.fullmatch(exp or ""):
        raise ValueError("Invalid exp format.")
    if not NONCE_RE.fullmatch(nonce or ""):
        raise ValueError("Invalid nonce format.")
    if not SIG_RE.fullmatch(sig or ""):
        raise ValueError("Invalid sig format.")
    return int(exp)


def sign_ack_params(
    *,
    store: SecretVersionStore,
    dedup_key: str,
    instance_id: str,
    exp: int,
    nonce: str,
    kid: str | None = None,
    secret_name: str = "ack-hmac",
) -> dict[str, str]:
    chosen_kid = kid or store.current_version(secret_name)
    exp_str = f"{exp:010d}"
    msg = f"v1|{chosen_kid}|{dedup_key}|{instance_id}|{exp_str}|{nonce}"
    key = store.get_secret_version(secret_name, chosen_kid)
    sig = _b64url_hmac(key, msg)
    validate_ack_params(
        dedup_key=dedup_key,
        instance_id=instance_id,
        kid=chosen_kid,
        exp=exp_str,
        nonce=nonce,
        sig=sig,
    )
    return {
        "dedupKey": dedup_key,
        "instanceId": instance_id,
        "kid": chosen_kid,
        "exp": exp_str,
        "nonce": nonce,
        "sig": sig,
    }


def build_ack_url(
    *,
    ack_base_url: str,
    store: SecretVersionStore,
    dedup_key: str,
    instance_id: str,
    exp: int,
    nonce: str,
    kid: str | None = None,
) -> str:
    params = sign_ack_params(
        store=store,
        dedup_key=dedup_key,
        instance_id=instance_id,
        exp=exp,
        nonce=nonce,
        kid=kid,
    )
    base = ack_base_url.rstrip("/")
    query = "&".join(f"{k}={v}" for k, v in params.items())
    return f"{base}/api/ack?{query}"


def verify_ack_params(
    *,
    store: SecretVersionStore,
    dedup_key: str,
    instance_id: str,
    kid: str,
    exp: str,
    nonce: str,
    sig: str,
    now_epoch: int,
    secret_name: str = "ack-hmac",
) -> int:
    exp_int = validate_ack_params(
        dedup_key=dedup_key,
        instance_id=instance_id,
        kid=kid,
        exp=exp,
        nonce=nonce,
        sig=sig,
    )
    if now_epoch >= exp_int:
        raise ValueError("Ack link expired.")
    key = store.get_secret_version(secret_name, kid)
    expected_sig = _b64url_hmac(
        key,
        f"v1|{kid}|{dedup_key}|{instance_id}|{exp}|{nonce}",
    )
    if not hmac.compare_digest(sig, expected_sig):
        raise ValueError("Invalid ackUrl HMAC signature.")
    return exp_int


def sign_csrf_token(
    *,
    store: SecretVersionStore,
    oid: str,
    instance_id: str,
    ack_exp: int,
    now_epoch: int,
    csrf_kid: str | None = None,
    secret_name: str = "ack-csrf",
) -> tuple[str, str, int, str]:
    """Return (csrf_kid, csrf_exp_str, csrf_exp_int, csrf_sig)."""
    if not oid or "|" in oid:
        raise ValueError("Invalid Entra oid for CSRF binding.")
    if not INSTANCE_ID_RE.fullmatch(instance_id or ""):
        raise ValueError("Invalid instanceId for CSRF binding.")
    chosen_kid = csrf_kid or store.current_version(secret_name)
    csrf_exp_int = min(now_epoch + 3600, ack_exp)
    if now_epoch >= csrf_exp_int:
        raise ValueError("Ack link already expired.")
    csrf_exp_str = f"{csrf_exp_int:010d}"
    key = store.get_secret_version(secret_name, chosen_kid)
    msg = f"csrf-v1|{chosen_kid}|{oid}|{instance_id}|{csrf_exp_str}"
    sig = _b64url_hmac(key, msg)
    return chosen_kid, csrf_exp_str, csrf_exp_int, sig


def verify_csrf_token(
    *,
    store: SecretVersionStore,
    csrf_kid: str,
    csrf_exp: str,
    csrf_token: str,
    cookie_token: str,
    oid: str,
    instance_id: str,
    now_epoch: int,
    secret_name: str = "ack-csrf",
) -> int:
    if not KID_RE.fullmatch(csrf_kid or ""):
        raise ValueError("Invalid csrfKid format.")
    if not EXP_RE.fullmatch(csrf_exp or ""):
        raise ValueError("Invalid csrfExp format.")
    if not SIG_RE.fullmatch(csrf_token or "") or not SIG_RE.fullmatch(cookie_token or ""):
        raise ValueError("Invalid CSRF token format.")
    if not oid or "|" in oid:
        raise ValueError("Invalid Entra oid.")
    csrf_exp_int = int(csrf_exp)
    if now_epoch >= csrf_exp_int:
        raise ValueError("CSRF token expired.")
    # Validate csrfKid against allowlist BEFORE calling Key Vault.
    key = store.get_secret_version(secret_name, csrf_kid)
    expected = _b64url_hmac(
        key,
        f"csrf-v1|{csrf_kid}|{oid}|{instance_id}|{csrf_exp}",
    )
    if not hmac.compare_digest(csrf_token, expected):
        raise ValueError("CSRF form token mismatch.")
    if not hmac.compare_digest(cookie_token, expected):
        raise ValueError("CSRF cookie token mismatch.")
    return csrf_exp_int
