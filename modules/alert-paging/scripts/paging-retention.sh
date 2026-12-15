#!/usr/bin/env bash
# Export-gated retention purge for serverless alert paging tables and terminal Durable Task Hub rows.
# Run from an ephemeral Azure Cloud Shell session (No storage account required).
set -euo pipefail

HUB_STORAGE=""
ACK_STORAGE=""
RESOURCE_GROUP=""
EXPORT_DIR=""
TASK_HUB="PagingHub"
RETENTION_DAYS=30
RETENTION_MINUTES=0
DISCARD_LAST_COPY=false
DRY_RUN=false

usage() {
  cat <<'EOF'
Usage: paging-retention.sh --hub-storage <name> --ack-storage <name> \
  --resource-group <rg> --export-dir <dir> [--task-hub PagingHub] [--retention-days 30] \
  [--retention-minutes 0] [--discard-last-copy] [--dry-run]
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --hub-storage) HUB_STORAGE="$2"; shift 2 ;;
    --ack-storage) ACK_STORAGE="$2"; shift 2 ;;
    --resource-group) RESOURCE_GROUP="$2"; shift 2 ;;
    --export-dir) EXPORT_DIR="$2"; shift 2 ;;
    --task-hub) TASK_HUB="$2"; shift 2 ;;
    --retention-days) RETENTION_DAYS="$2"; shift 2 ;;
    --retention-minutes) RETENTION_MINUTES="$2"; shift 2 ;;
    --discard-last-copy) DISCARD_LAST_COPY=true; shift ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
  esac
done

[[ -n "$HUB_STORAGE" && -n "$ACK_STORAGE" && -n "$RESOURCE_GROUP" && -n "$EXPORT_DIR" ]] || {
  usage >&2
  exit 2
}
[[ "$RETENTION_DAYS" =~ ^[0-9]+$ && "$RETENTION_MINUTES" =~ ^[0-9]+$ ]] || {
  echo "retention-days and retention-minutes must be non-negative integers." >&2
  exit 2
}

if (( RETENTION_MINUTES > 0 )); then
  CUTOFF_EPOCH=$(( $(date -u +%s) - (RETENTION_MINUTES * 60) ))
else
  CUTOFF_EPOCH=$(( $(date -u +%s) - (RETENTION_DAYS * 86400) ))
fi
CUTOFF_ISO="$(python3 -c "import datetime; print(datetime.datetime.fromtimestamp(${CUTOFF_EPOCH}, datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'))")"

mkdir -p "$EXPORT_DIR"
MANIFEST_FILE="${EXPORT_DIR}/manifest.sha256"
: > "$MANIFEST_FILE"

query_table_paginated() {
  local acct="$1" tbl="$2" flt="$3" raw_out="$4"
  local next_pk="" next_rk=""
  python3 -c 'import json,sys; json.dump([], open(sys.argv[1], "w", encoding="utf-8"))' "$raw_out"
  while true; do
    local -a args=(storage entity query --account-name "$acct" --table-name "$tbl" --auth-mode login -o json)
    [[ -n "$flt" ]] && args+=(--filter "$flt")
    [[ -n "$next_pk" && -n "$next_rk" ]] && args+=(--marker "nextPartitionKey=${next_pk}" "nextRowKey=${next_rk}")
    local page_json
    page_json="$(az "${args[@]}")"
    read -r next_pk next_rk < <(python3 - "$raw_out" "$page_json" <<'PYEOF'
import json, sys
agg_path, page_str = sys.argv[1], sys.argv[2]
page = json.loads(page_str)
agg = json.load(open(agg_path, encoding="utf-8"))
agg.extend(page.get("items") or [])
json.dump(agg, open(agg_path, "w", encoding="utf-8"))
m = page.get("nextMarker") or {}
print(m.get("nextPartitionKey", ""), m.get("nextRowKey", ""))
PYEOF
)
    [[ -z "$next_pk" || -z "$next_rk" ]] && break
  done
}

declare -a TARGETS=(
  "${HUB_STORAGE}:IncidentLocks:PartitionKey eq 'history':history:false"
  "${HUB_STORAGE}:IncidentLocks:PartitionKey eq 'poison':poison:false"
  "${HUB_STORAGE}:ResolvedTombstones:PartitionKey eq 'tombstone':tombstone:false"
  "${ACK_STORAGE}:AckNonces:PartitionKey eq 'nonce':nonce:false"
  "${HUB_STORAGE}:${TASK_HUB}Instances::instances:true"
)

if [[ "$DRY_RUN" == "true" ]]; then
  echo "[DRY-RUN] Cutoff=${CUTOFF_ISO} (${CUTOFF_EPOCH}); tables=${#TARGETS[@]}; no deletions executed."
  exit 0
fi

TERMINAL_IDS_FILE="${EXPORT_DIR}/.terminal_instances.json"
echo "[]" > "$TERMINAL_IDS_FILE"
DELETE_QUEUE=()

for entry in "${TARGETS[@]}"; do
  IFS=':' read -r acct tbl flt tag terminal_only <<< "$entry"
  out_name="${acct}-${tbl}-${tag}.json"
  out_file="${EXPORT_DIR}/${out_name}"
  raw_file="${out_file}.raw"
  query_table_paginated "$acct" "$tbl" "$flt" "$raw_file"
  python3 - "$out_file" "$raw_file" "$CUTOFF_EPOCH" "$terminal_only" "$TERMINAL_IDS_FILE" <<'PYEOF'
import datetime, json, sys
out_path, raw_path, cutoff, term_only, term_ids_path = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4] == "true", sys.argv[5]
rows = json.load(open(raw_path, encoding="utf-8"))
term_ids = set(json.load(open(term_ids_path, encoding="utf-8")))
terminal_states = {"Completed", "Terminated", "Failed", "Canceled"}
expired = []
for r in rows:
    ts = int(r.get("archivedAtUtc") or r.get("recordedAtUtc") or r.get("expiresAtUtc") or r.get("pendingUntilUtc") or 0)
    if ts == 0:
        for iso_k in ("LastUpdatedTime", "CreatedTime", "Timestamp"):
            val = r.get(iso_k)
            if isinstance(val, str) and val:
                try:
                    ts = int(datetime.datetime.fromisoformat(val.replace("Z", "+00:00")).timestamp())
                    break
                except ValueError:
                    pass
    if not (0 < ts <= cutoff):
        continue
    if term_only:
        if r.get("RuntimeStatus") not in terminal_states:
            continue
        term_ids.add(str(r["PartitionKey"]))
    expired.append(r)
json.dump(expired, open(out_path, "w", encoding="utf-8"), indent=2)
json.dump(sorted(term_ids), open(term_ids_path, "w", encoding="utf-8"))
PYEOF
  rm -f "$raw_file"
  (cd "$EXPORT_DIR" && sha256sum "$out_name") >> "$MANIFEST_FILE"
  DELETE_QUEUE+=("${acct}:${tbl}:${out_file}")
done

if [[ "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$TERMINAL_IDS_FILE")" -gt 0 ]]; then
  hist_name="${HUB_STORAGE}-${TASK_HUB}History-terminal.json"
  hist_file="${EXPORT_DIR}/${hist_name}"
  query_table_paginated "$HUB_STORAGE" "${TASK_HUB}History" "" "${hist_file}.raw"
  python3 - "$hist_file" "${hist_file}.raw" "$TERMINAL_IDS_FILE" <<'PYEOF'
import json, sys
out_path, raw_path, term_ids_path = sys.argv[1], sys.argv[2], sys.argv[3]
term_ids = set(json.load(open(term_ids_path, encoding="utf-8")))
rows = [r for r in json.load(open(raw_path, encoding="utf-8")) if str(r.get("PartitionKey")) in term_ids]
json.dump(rows, open(out_path, "w", encoding="utf-8"), indent=2)
PYEOF
  rm -f "${hist_file}.raw"
  (cd "$EXPORT_DIR" && sha256sum "$hist_name") >> "$MANIFEST_FILE"
  DELETE_QUEUE+=("${HUB_STORAGE}:${TASK_HUB}History:${hist_file}")
fi
rm -f "$TERMINAL_IDS_FILE"

if [[ "$DISCARD_LAST_COPY" != "true" ]]; then
  (cd "$EXPORT_DIR" && sha256sum -c manifest.sha256)
fi

for q_entry in "${DELETE_QUEUE[@]}"; do
  IFS=':' read -r acct tbl out_file <<< "$q_entry"
  python3 - "$out_file" <<'PYEOF' | while IFS=$'\t' read -r pk rk etag; do
import json, sys
for r in json.load(open(sys.argv[1], encoding="utf-8")):
    print(f"{r['PartitionKey']}\t{r['RowKey']}\t{r.get('odata.etag', '*')}")
PYEOF
    az storage entity delete --account-name "$acct" --table-name "$tbl" --partition-key "$pk" --row-key "$rk" --if-match "$etag" --auth-mode login >/dev/null
  done
done

echo "Retention purge completed (cutoff=${CUTOFF_ISO}, resource_group=${RESOURCE_GROUP})."
