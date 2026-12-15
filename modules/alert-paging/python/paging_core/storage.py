"""Azure Table Storage and Queue Storage adapters (Azure Entra, Azurite, and In-Memory)."""

from __future__ import annotations

import copy
import json
import random
import time
from collections.abc import Callable
from typing import Any, Protocol


class ConflictError(Exception):
    """HTTP 409 entity already exists."""


class PreconditionFailedError(Exception):
    """HTTP 412 ETag mismatch."""


class NotFoundError(Exception):
    """HTTP 404 entity not found."""


class ContentionExhaustedError(Exception):
    """Raised when 3-attempt jittered 412 ETag retries all fail."""


class TableStore(Protocol):
    def get_entity(self, partition_key: str, row_key: str) -> dict[str, Any]: ...

    def create_entity(self, entity: dict[str, Any]) -> str: ...

    def update_entity(self, entity: dict[str, Any], etag: str) -> str: ...

    def replace_entity(self, entity: dict[str, Any], etag: str) -> str: ...

    def delete_entity(self, partition_key: str, row_key: str, etag: str) -> None: ...

    def upsert_no_etag(self, entity: dict[str, Any]) -> str: ...

    def list_entities(self, partition_key: str | None = None) -> list[dict[str, Any]]: ...


class QueueStore(Protocol):
    def send_message(self, payload: dict[str, Any]) -> None: ...


class AzureTableStore:
    """TableClient wrapper using Entra DefaultAzureCredential or Azurite connection string."""

    def __init__(
        self,
        *,
        table_name: str,
        endpoint: str | None = None,
        connection_string: str | None = None,
        credential: Any = None,
    ) -> None:
        from azure.data.tables import TableClient

        if connection_string:
            self._client = TableClient.from_connection_string(
                conn_str=connection_string,
                table_name=table_name,
            )
        elif endpoint:
            if credential is None:
                from azure.identity import DefaultAzureCredential

                credential = DefaultAzureCredential()
            self._client = TableClient(
                endpoint=endpoint,
                table_name=table_name,
                credential=credential,
            )
        else:
            raise ValueError("Provide either endpoint or connection_string.")

    def create_table_if_not_exists(self) -> None:
        from azure.core.exceptions import ResourceExistsError

        try:
            self._client.create_table()
        except ResourceExistsError:
            pass

    def get_entity(self, partition_key: str, row_key: str) -> dict[str, Any]:
        from azure.core.exceptions import ResourceNotFoundError

        try:
            ent = self._client.get_entity(partition_key=partition_key, row_key=row_key)
            data = dict(ent)
            data["_etag"] = ent.metadata.get("etag", "")
            return data
        except ResourceNotFoundError as exc:
            raise NotFoundError(f"{partition_key}/{row_key} not found") from exc

    def create_entity(self, entity: dict[str, Any]) -> str:
        from azure.core.exceptions import ResourceExistsError

        clean = {k: v for k, v in entity.items() if k != "_etag"}
        try:
            meta = self._client.create_entity(entity=clean)
            return str(meta.get("etag", ""))
        except ResourceExistsError as exc:
            raise ConflictError("Entity already exists (409)") from exc

    def update_entity(self, entity: dict[str, Any], etag: str) -> str:
        return self._write_with_etag(entity, etag, mode_name="MERGE")

    def replace_entity(self, entity: dict[str, Any], etag: str) -> str:
        return self._write_with_etag(entity, etag, mode_name="REPLACE")

    def _write_with_etag(self, entity: dict[str, Any], etag: str, *, mode_name: str) -> str:
        from azure.core import MatchConditions
        from azure.core.exceptions import ResourceModifiedError, ResourceNotFoundError
        from azure.data.tables import UpdateMode

        mode = UpdateMode.REPLACE if mode_name == "REPLACE" else UpdateMode.MERGE
        clean = {k: v for k, v in entity.items() if k != "_etag"}
        try:
            meta = self._client.update_entity(
                entity=clean,
                mode=mode,
                etag=etag,
                match_condition=MatchConditions.IfNotModified,
            )
            return str(meta.get("etag", ""))
        except ResourceModifiedError as exc:
            raise PreconditionFailedError("ETag mismatch (412)") from exc
        except ResourceNotFoundError as exc:
            raise NotFoundError("Entity disappeared (404)") from exc

    def delete_entity(self, partition_key: str, row_key: str, etag: str) -> None:
        from azure.core import MatchConditions
        from azure.core.exceptions import ResourceModifiedError, ResourceNotFoundError

        try:
            self._client.delete_entity(
                partition_key=partition_key,
                row_key=row_key,
                etag=etag,
                match_condition=MatchConditions.IfNotModified,
            )
        except ResourceModifiedError as exc:
            raise PreconditionFailedError("ETag mismatch on delete (412)") from exc
        except ResourceNotFoundError as exc:
            raise NotFoundError("Entity disappeared on delete (404)") from exc

    def upsert_no_etag(self, entity: dict[str, Any]) -> str:
        from azure.data.tables import UpdateMode

        clean = {k: v for k, v in entity.items() if k != "_etag"}
        meta = self._client.upsert_entity(entity=clean, mode=UpdateMode.MERGE)
        return str(meta.get("etag", ""))

    def list_entities(self, partition_key: str | None = None) -> list[dict[str, Any]]:
        if partition_key is not None:
            escaped = partition_key.replace("'", "''")
            rows = self._client.query_entities(query_filter=f"PartitionKey eq '{escaped}'")
        else:
            rows = self._client.list_entities()
        out = []
        for ent in rows:
            data = dict(ent)
            data["_etag"] = ent.metadata.get("etag", "")
            out.append(data)
        return out


class AzureQueueStore:
    """QueueClient wrapper using Entra DefaultAzureCredential or Azurite connection string."""

    def __init__(
        self,
        *,
        queue_name: str,
        endpoint: str | None = None,
        connection_string: str | None = None,
        credential: Any = None,
    ) -> None:
        from azure.storage.queue import QueueClient

        if connection_string:
            self._client = QueueClient.from_connection_string(
                conn_str=connection_string,
                queue_name=queue_name,
            )
        elif endpoint:
            if credential is None:
                from azure.identity import DefaultAzureCredential

                credential = DefaultAzureCredential()
            self._client = QueueClient(
                account_url=endpoint.rstrip("/"),
                queue_name=queue_name,
                credential=credential,
            )
        else:
            raise ValueError("Provide either endpoint or connection_string.")

    def create_queue_if_not_exists(self) -> None:
        from azure.core.exceptions import ResourceExistsError

        try:
            self._client.create_queue()
        except ResourceExistsError:
            pass

    def send_message(self, payload: dict[str, Any]) -> None:
        self._client.send_message(json.dumps(payload, separators=(",", ":")))

    def receive_messages(self, max_messages: int = 1) -> list[Any]:
        return list(self._client.receive_messages(messages_per_page=max_messages))


class InMemoryTableStore:
    """Deterministic Azure Table emulator with fault-injection hooks for Check 1a tests."""

    def __init__(self) -> None:
        self._rows: dict[tuple[str, str], dict[str, Any]] = {}
        self._seq = 0
        self.inject_412_remaining = 0
        self.inject_409_then_delete_next = False
        self.on_before_read: Callable[[str, str], None] | None = None

    def _next_etag(self) -> str:
        self._seq += 1
        return f'W/"etag-{self._seq}"'

    def get_entity(self, partition_key: str, row_key: str) -> dict[str, Any]:
        if self.on_before_read is not None:
            self.on_before_read(partition_key, row_key)
        row = self._rows.get((partition_key, row_key))
        if row is None:
            raise NotFoundError(f"{partition_key}/{row_key} not found")
        return copy.deepcopy(row)

    def create_entity(self, entity: dict[str, Any]) -> str:
        key = (entity["PartitionKey"], entity["RowKey"])
        if self.inject_409_then_delete_next:
            self.inject_409_then_delete_next = False
            raise ConflictError("Injected 409 before concurrent delete")
        if key in self._rows:
            raise ConflictError("Entity already exists (409)")
        etag = self._next_etag()
        stored = {k: v for k, v in copy.deepcopy(entity).items() if k != "_etag"}
        stored["_etag"] = etag
        self._rows[key] = stored
        return etag

    def update_entity(self, entity: dict[str, Any], etag: str) -> str:
        if self.inject_412_remaining > 0:
            self.inject_412_remaining -= 1
            raise PreconditionFailedError("Injected 412 conflict")
        key = (entity["PartitionKey"], entity["RowKey"])
        current = self._rows.get(key)
        if current is None:
            raise NotFoundError("Entity disappeared (404)")
        if current.get("_etag") != etag:
            raise PreconditionFailedError("ETag mismatch (412)")
        new_etag = self._next_etag()
        merged = copy.deepcopy(current)
        for k, v in entity.items():
            if k != "_etag":
                merged[k] = copy.deepcopy(v)
        merged["_etag"] = new_etag
        self._rows[key] = merged
        return new_etag

    def replace_entity(self, entity: dict[str, Any], etag: str) -> str:
        if self.inject_412_remaining > 0:
            self.inject_412_remaining -= 1
            raise PreconditionFailedError("Injected 412 conflict")
        key = (entity["PartitionKey"], entity["RowKey"])
        current = self._rows.get(key)
        if current is None:
            raise NotFoundError("Entity disappeared (404)")
        if current.get("_etag") != etag:
            raise PreconditionFailedError("ETag mismatch (412)")
        new_etag = self._next_etag()
        replaced = {k: v for k, v in copy.deepcopy(entity).items() if k != "_etag"}
        replaced["_etag"] = new_etag
        self._rows[key] = replaced
        return new_etag

    def delete_entity(self, partition_key: str, row_key: str, etag: str) -> None:
        if self.inject_412_remaining > 0:
            self.inject_412_remaining -= 1
            raise PreconditionFailedError("Injected 412 on delete")
        key = (partition_key, row_key)
        current = self._rows.get(key)
        if current is None:
            raise NotFoundError("Entity disappeared on delete (404)")
        if current.get("_etag") != etag:
            raise PreconditionFailedError("ETag mismatch on delete (412)")
        del self._rows[key]

    def upsert_no_etag(self, entity: dict[str, Any]) -> str:
        key = (entity["PartitionKey"], entity["RowKey"])
        etag = self._next_etag()
        stored = copy.deepcopy(self._rows.get(key, {}))
        for k, v in entity.items():
            if k != "_etag":
                stored[k] = copy.deepcopy(v)
        stored["_etag"] = etag
        self._rows[key] = stored
        return etag

    def list_entities(self, partition_key: str | None = None) -> list[dict[str, Any]]:
        return [
            copy.deepcopy(v)
            for (pk, _), v in self._rows.items()
            if partition_key is None or pk == partition_key
        ]


class InMemoryQueueStore:
    """In-memory Queue store with optional enqueue failure injection."""

    def __init__(self) -> None:
        self.messages: list[dict[str, Any]] = []
        self.fail_next_send = False

    def send_message(self, payload: dict[str, Any]) -> None:
        if self.fail_next_send:
            self.fail_next_send = False
            raise RuntimeError("Injected queue send failure")
        self.messages.append(copy.deepcopy(payload))


def retry_etag_loop(
    fn: Callable[[], Any],
    *,
    max_attempts: int = 3,
    sleep_fn: Callable[[float], None] = time.sleep,
) -> Any:
    """Run fn up to 3 attempts on 412 PreconditionFailedError with 50-150 ms jitter."""
    for attempt in range(max_attempts):
        try:
            return fn()
        except PreconditionFailedError as exc:
            if attempt == max_attempts - 1:
                raise ContentionExhaustedError(str(exc)) from exc
            sleep_fn(random.uniform(0.05, 0.15))
    raise ContentionExhaustedError("ETag retry loop exhausted.")
