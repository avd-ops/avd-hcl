#!/usr/bin/env bash
# Break-glass IncidentLocks recovery: archives a stuck active lock to history (dead_letter) and ETag-deletes active.
set -euo pipefail

HUB_STORAGE=""
DEDUP_KEY=""
REASON="dead_letter"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --hub-storage) HUB_STORAGE="$2"; shift 2 ;;
    --dedup-key) DEDUP_KEY="$2"; shift 2 ;;
    --reason) REASON="$2"; shift 2 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

[[ -n "$HUB_STORAGE" && -n "$DEDUP_KEY" ]] || {
  echo "Usage: paging-lock-recovery.sh --hub-storage <name> --dedup-key <64hex> [--reason dead_letter]" >&2
  exit 2
}

ENTITY_JSON="$(az storage entity show --account-name "$HUB_STORAGE" --table-name "IncidentLocks" --partition-key "active" --row-key "$DEDUP_KEY" --auth-mode login -o json)"
read -r INSTANCE_ID PREV_STATE ETAG < <(python3 -c '
import json, sys
d = json.loads(sys.stdin.read())
print(d["instanceId"], d.get("state", "open"), d.get("odata.etag", "*"))
' <<< "$ENTITY_JSON")

NOW="$(date -u +%s)"
HIST_RK="${DEDUP_KEY}_${INSTANCE_ID}"
AT="@"

az storage entity insert \
  --account-name "$HUB_STORAGE" \
  --table-name "IncidentLocks" \
  --if-exists merge \
  --auth-mode login \
  --entity "PartitionKey=history" "RowKey=${HIST_RK}" "dedupKey=${DEDUP_KEY}" "instanceId=${INSTANCE_ID}" "reason=${REASON}" "previousState=${PREV_STATE}" "archivedAtUtc=${NOW}" "archivedAtUtc${AT}odata.type=Edm.Int64" >/dev/null

az storage entity delete \
  --account-name "$HUB_STORAGE" \
  --table-name "IncidentLocks" \
  --partition-key "active" \
  --row-key "$DEDUP_KEY" \
  --if-match "$ETAG" \
  --auth-mode login >/dev/null

echo "Archived stuck lock ${HIST_RK} and removed active row."
