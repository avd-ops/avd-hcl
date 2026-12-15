#!/usr/bin/env bash
# Post-breach circuit-breaker recovery runbook (exports stranded locks/queues with SHA-256 verification, restores CircuitBreakerState, disables APR halt, restarts intake/ack).
set -euo pipefail

SUBSCRIPTION_ID=""
RESOURCE_GROUP=""
HUB_STORAGE=""
OPS_STORAGE=""
INTAKE_APP=""
ACK_APP=""
EXPORT_DIR=""
EXTRA_APR_IDS=""
DISCARD_LAST_COPY=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --subscription-id) SUBSCRIPTION_ID="$2"; shift 2 ;;
    --resource-group) RESOURCE_GROUP="$2"; shift 2 ;;
    --hub-storage) HUB_STORAGE="$2"; shift 2 ;;
    --ops-storage) OPS_STORAGE="$2"; shift 2 ;;
    --intake-app) INTAKE_APP="$2"; shift 2 ;;
    --ack-app) ACK_APP="$2"; shift 2 ;;
    --export-dir) EXPORT_DIR="$2"; shift 2 ;;
    --extra-apr-ids) EXTRA_APR_IDS="$2"; shift 2 ;;
    --discard-last-copy) DISCARD_LAST_COPY=true; shift ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

[[ -n "$SUBSCRIPTION_ID" && -n "$RESOURCE_GROUP" && -n "$HUB_STORAGE" && -n "$OPS_STORAGE" && -n "$INTAKE_APP" && -n "$ACK_APP" && -n "$EXPORT_DIR" ]] || {
  echo "Usage: reset-paging-circuit-breaker.sh --subscription-id <uuid> --resource-group <rg> --hub-storage <st> --ops-storage <st> --intake-app <app> --ack-app <app> --export-dir <dir> [--extra-apr-ids <csv>] [--discard-last-copy]" >&2
  exit 2
}

ARM_RE='^/subscriptions/[0-9a-fA-F-]{36}/'
mkdir -p "$EXPORT_DIR"
AT="@"
TS="$(date -u +%Y%m%dT%H%M%SZ)"
ACTIVE_NAME="stranded-active-${TS}.json"
ACTIVE_FILE="${EXPORT_DIR}/${ACTIVE_NAME}"
az storage entity query --account-name "$HUB_STORAGE" --table-name "IncidentLocks" --filter "PartitionKey eq 'active'" --auth-mode login -o json > "$ACTIVE_FILE"

MANIFEST_FILE="${EXPORT_DIR}/reset-manifest.sha256"
: > "$MANIFEST_FILE"

if [[ "$DISCARD_LAST_COPY" != "true" ]]; then
  (cd "$EXPORT_DIR" && sha256sum "$ACTIVE_NAME") >> "$MANIFEST_FILE"
  QUEUE_NAME="ack-events-drain-${TS}.json"
  QUEUE_FILE="${EXPORT_DIR}/${QUEUE_NAME}"
  echo "[]" > "$QUEUE_FILE"
  while true; do
    BATCH_JSON="$(az storage message get --account-name "$HUB_STORAGE" --queue-name "ack-events" --num-messages 32 --visibility-timeout 60 --auth-mode login -o json)"
    COUNT="$(python3 -c 'import json,sys; print(len(json.loads(sys.argv[1])))' "$BATCH_JSON")"
    [[ "$COUNT" -eq 0 ]] && break
    python3 - "$QUEUE_FILE" "$BATCH_JSON" <<'PYEOF' | while IFS=$'\t' read -r mid pop; do
import json, sys
q_path, b_str = sys.argv[1], sys.argv[2]
batch = json.loads(b_str)
cur = json.load(open(q_path, encoding="utf-8"))
cur.extend(batch)
json.dump(cur, open(q_path, "w", encoding="utf-8"), indent=2)
for m in batch:
    print(f"{m['id']}\t{m['popReceipt']}")
PYEOF
      az storage message delete --account-name "$HUB_STORAGE" --queue-name "ack-events" --id "$mid" --pop-receipt "$pop" --auth-mode login >/dev/null
    done
  done
  (cd "$EXPORT_DIR" && sha256sum "$QUEUE_NAME") >> "$MANIFEST_FILE"
  (cd "$EXPORT_DIR" && sha256sum -c reset-manifest.sha256)
else
  az storage message clear --account-name "$HUB_STORAGE" --queue-name "ack-events" --auth-mode login >/dev/null
fi

NOW="$(date -u +%s)"
python3 - "$ACTIVE_FILE" <<'PYEOF' | while IFS=$'\t' read -r rk inst etag; do
import json, sys
for r in json.load(open(sys.argv[1], encoding="utf-8")).get("items") or []:
    print(f"{r['RowKey']}\t{r['instanceId']}\t{r.get('odata.etag', '*')}")
PYEOF
  az storage entity insert --account-name "$HUB_STORAGE" --table-name "IncidentLocks" --if-exists merge --auth-mode login \
    --entity "PartitionKey=history" "RowKey=${rk}_${inst}" "dedupKey=${rk}" "instanceId=${inst}" "reason=circuit_breaker_reset" "archivedAtUtc=${NOW}" "archivedAtUtc${AT}odata.type=Edm.Int64" >/dev/null
  az storage entity delete --account-name "$HUB_STORAGE" --table-name "IncidentLocks" --partition-key "active" --row-key "$rk" --if-match "$etag" --auth-mode login >/dev/null
done

RULES_JSON="$(az storage entity query --account-name "$OPS_STORAGE" --table-name "CircuitBreakerState" --filter "PartitionKey eq 'health_rule'" --auth-mode login -o json)"
python3 - "$RULES_JSON" <<'PYEOF' | while IFS=$'\t' read -r rid enabled; do
import json, sys
for r in json.loads(sys.argv[1]).get("items") or []:
    print(f"{r['resourceId']}\t{str(bool(r.get('priorEnabled', True))).lower()}")
PYEOF
  [[ "$rid" =~ $ARM_RE ]] || { echo "Invalid ARM resourceId in CircuitBreakerState: $rid" >&2; exit 1; }
  api="2020-10-01"
  [[ "${rid,,}" == *"/metricalerts/"* ]] && api="2018-03-01"
  updated="$(az rest --method get --url "https://management.azure.com${rid}?api-version=${api}" -o json | python3 -c "import json,sys; d=json.load(sys.stdin); d.setdefault('properties',{})['enabled']=(sys.argv[1]=='true'); print(json.dumps(d))" "$enabled")"
  az rest --method put --url "https://management.azure.com${rid}?api-version=${api}" --body "$updated" >/dev/null
done

APR_LIST=(
  "/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${RESOURCE_GROUP}/providers/Microsoft.AlertsManagement/actionRules/apr-budget-halt"
  "/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${RESOURCE_GROUP}/providers/Microsoft.AlertsManagement/actionRules/apr-budget-halt-fallback"
)
if [[ -n "$EXTRA_APR_IDS" ]]; then
  IFS=',' read -ra EXTRA_ARR <<< "$EXTRA_APR_IDS"
  APR_LIST+=("${EXTRA_ARR[@]}")
fi
for apr in "${APR_LIST[@]}"; do
  [[ -z "$apr" ]] && continue
  [[ "$apr" =~ $ARM_RE ]] || { echo "Invalid ARM resourceId in extra APR IDs: $apr" >&2; exit 1; }
  updated="$(az rest --method get --url "https://management.azure.com${apr}?api-version=2021-08-08" -o json | python3 -c "import json,sys; d=json.load(sys.stdin); d.setdefault('properties',{})['enabled']=False; print(json.dumps(d))")"
  az rest --method put --url "https://management.azure.com${apr}?api-version=2021-08-08" --body "$updated" >/dev/null
done

az storage entity insert --account-name "$OPS_STORAGE" --table-name "CircuitBreakerState" --if-exists merge --auth-mode login \
  --entity "PartitionKey=breaker" "RowKey=state" "tripped=false" "tripped${AT}odata.type=Edm.Boolean" "resetAtUtc=${NOW}" "resetAtUtc${AT}odata.type=Edm.Int64" >/dev/null

az functionapp start -g "$RESOURCE_GROUP" -n "$INTAKE_APP" >/dev/null
az functionapp start -g "$RESOURCE_GROUP" -n "$ACK_APP" >/dev/null
echo "Circuit-breaker reset completed; intake and ack restarted."
