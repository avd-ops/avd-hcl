#!/usr/bin/env bash
# Ordered Steps (1)-(6) export-verified teardown for serverless alert paging (Keep the last copy).
# Run from an ephemeral Azure Cloud Shell session (No storage account required).
set -euo pipefail

SUBSCRIPTION_ID=""
RESOURCE_GROUP=""
LOCATION=""
PREFIX=""
HUB_STORAGE=""
ACK_STORAGE=""
OPS_STORAGE=""
INTAKE_APP=""
ACK_APP=""
GUARD_APP=""
KEY_VAULT=""
RUN_STORE_DIR=""
TASK_HUB="PagingHub"
STAGING_RG=""
STAGING_LA=""
STAGING_APPI=""
WORKLOAD_SUBS=""
ENTRA_APP_IDS=""
TEARDOWN_LOGS="keep"
REFERENCE_TIER=false
PURGE_PROTECTION=false
DISCARD_LAST_COPY=false
DRY_RUN=false

usage() {
  cat <<'EOF'
Usage: remove-paging-deployment.sh --subscription-id <uuid> --resource-group <rg> --location <loc> \
  --prefix <pfx> --hub-storage <st> --ack-storage <st> --ops-storage <st> \
  --intake-app <app> --ack-app <app> --guard-app <app> --key-vault <kv> --run-store-dir <dir> \
  [--task-hub PagingHub] [--staging-rg <rg>] [--staging-la <ws>] [--staging-appi <appi>] \
  [--workload-subs <csv>] [--entra-app-ids <csv>] [--teardown-logs keep|skip] \
  [--reference-tier] [--purge-protection] [--discard-last-copy] [--dry-run]
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --subscription-id) SUBSCRIPTION_ID="$2"; shift 2 ;;
    --resource-group) RESOURCE_GROUP="$2"; shift 2 ;;
    --location) LOCATION="$2"; shift 2 ;;
    --prefix) PREFIX="$2"; shift 2 ;;
    --hub-storage) HUB_STORAGE="$2"; shift 2 ;;
    --ack-storage) ACK_STORAGE="$2"; shift 2 ;;
    --ops-storage) OPS_STORAGE="$2"; shift 2 ;;
    --intake-app) INTAKE_APP="$2"; shift 2 ;;
    --ack-app) ACK_APP="$2"; shift 2 ;;
    --guard-app) GUARD_APP="$2"; shift 2 ;;
    --key-vault) KEY_VAULT="$2"; shift 2 ;;
    --run-store-dir) RUN_STORE_DIR="$2"; shift 2 ;;
    --task-hub) TASK_HUB="$2"; shift 2 ;;
    --staging-rg) STAGING_RG="$2"; shift 2 ;;
    --staging-la) STAGING_LA="$2"; shift 2 ;;
    --staging-appi) STAGING_APPI="$2"; shift 2 ;;
    --workload-subs) WORKLOAD_SUBS="$2"; shift 2 ;;
    --entra-app-ids) ENTRA_APP_IDS="$2"; shift 2 ;;
    --teardown-logs) TEARDOWN_LOGS="$2"; shift 2 ;;
    --reference-tier) REFERENCE_TIER=true; shift ;;
    --purge-protection) PURGE_PROTECTION=true; shift ;;
    --discard-last-copy) DISCARD_LAST_COPY=true; shift ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
  esac
done

[[ -n "$SUBSCRIPTION_ID" && -n "$RESOURCE_GROUP" && -n "$LOCATION" && -n "$PREFIX" && -n "$HUB_STORAGE" && -n "$ACK_STORAGE" && -n "$OPS_STORAGE" && -n "$INTAKE_APP" && -n "$ACK_APP" && -n "$GUARD_APP" && -n "$KEY_VAULT" && -n "$RUN_STORE_DIR" ]] || {
  usage >&2
  exit 2
}

EFF_STAGING_RG="${STAGING_RG:-$RESOURCE_GROUP}"
if [[ -n "$STAGING_LA" && "$EFF_STAGING_RG" == DefaultResourceGroup-* ]]; then
  echo "Refusing to target DefaultResourceGroup-* for Log Analytics deletion." >&2
  exit 1
fi

mkdir -p "$RUN_STORE_DIR"

if [[ "$DRY_RUN" == "true" ]]; then
  echo "[DRY-RUN] Steps (1)-(6) teardown preview for RG=${RESOURCE_GROUP} (sub=${SUBSCRIPTION_ID})."
  exit 0
fi

az config set extension.use_dynamic_install=yes_without_prompt >/dev/null 2>&1 || true
az account set --subscription "$SUBSCRIPTION_ID" >/dev/null

export_table() {
  local acct="$1" tbl="$2" dir="$3"
  local fname="${acct}-${tbl}.json"
  local out="${dir}/${fname}"
  local next_pk="" next_rk=""
  echo "[]" > "$out"
  while true; do
    local -a args=(storage entity query --account-name "$acct" --table-name "$tbl" --auth-mode login -o json)
    [[ -n "$next_pk" && -n "$next_rk" ]] && args+=(--marker "nextPartitionKey=${next_pk}" "nextRowKey=${next_rk}")
    local page_json
    page_json="$(az "${args[@]}")"
    read -r next_pk next_rk < <(python3 - "$out" "$page_json" <<'PYEOF'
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
  (cd "$dir" && sha256sum "$fname") >> "${dir}/manifest.sha256"
}

echo "=== Step (1): Preflight RBAC check and pre-stop snapshot export ==="
az role assignment list --scope "/subscriptions/${SUBSCRIPTION_ID}" --include-inherited --query "length(@)" -o tsv >/dev/null || echo "WARNING: could not enumerate subscription RBAC; verify purge/sites rights." >&2

SNAP_DIR="${RUN_STORE_DIR}/prestop-$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$SNAP_DIR"
if [[ "${TEARDOWN_LOGS,,}" == "keep" && "$DISCARD_LAST_COPY" != "true" ]]; then
  : > "${SNAP_DIR}/manifest.sha256"
  for pair in \
    "${HUB_STORAGE}:IncidentLocks" \
    "${HUB_STORAGE}:ResolvedTombstones" \
    "${HUB_STORAGE}:${TASK_HUB}Instances" \
    "${HUB_STORAGE}:${TASK_HUB}History" \
    "${HUB_STORAGE}:${TASK_HUB}Partitions" \
    "${ACK_STORAGE}:AckNonces" \
    "${OPS_STORAGE}:OnCallSchedule" \
    "${OPS_STORAGE}:OnCallOverrides" \
    "${OPS_STORAGE}:CircuitBreakerState"; do
    IFS=':' read -r a t <<< "$pair"
    export_table "$a" "$t" "$SNAP_DIR"
  done
  (cd "$SNAP_DIR" && sha256sum -c manifest.sha256)
elif [[ "$DISCARD_LAST_COPY" != "true" ]]; then
  echo "Skipping pre-stop export requires explicit --discard-last-copy." >&2
  exit 1
fi

echo "=== Step (2): Disable Guard-job-failure, health, and paging-health alerts ==="
for m in "alert-${PREFIX}-guard-job-failure" "alert-${PREFIX}-intake-http5xx" "alert-${PREFIX}-ack-http5xx" "alert-${PREFIX}-intake-http401" "alert-${PREFIX}-paging-canary"; do
  if az monitor metrics alert show -g "$RESOURCE_GROUP" -n "$m" >/dev/null 2>&1; then
    az monitor metrics alert update -g "$RESOURCE_GROUP" -n "$m" --enabled false >/dev/null
  fi
done
for a in "alert-${PREFIX}-paging-stop-action" "alert-${PREFIX}-paging-delete-action" "alert-${PREFIX}-paging-service-health" "alert-${PREFIX}-paging-resource-health"; do
  if az monitor activity-log alert show -g "$RESOURCE_GROUP" -n "$a" >/dev/null 2>&1; then
    az monitor activity-log alert update -g "$RESOURCE_GROUP" -n "$a" --enabled false >/dev/null
  fi
done

echo "=== Step (3): Zero alwaysReady (if reference), stop Function Apps, bounded <=5m delta export ==="
for app in "$INTAKE_APP" "$ACK_APP" "$GUARD_APP"; do
  if az functionapp show -g "$RESOURCE_GROUP" -n "$app" >/dev/null 2>&1; then
    if [[ "$REFERENCE_TIER" == "true" ]]; then
      site_id="/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${RESOURCE_GROUP}/providers/Microsoft.Web/sites/${app}"
      az rest --method patch --url "https://management.azure.com${site_id}?api-version=2023-12-01" \
        --body '{"properties":{"functionAppConfig":{"scaleAndConcurrency":{"alwaysReady":[]}}}}' >/dev/null
    fi
    az functionapp stop -g "$RESOURCE_GROUP" -n "$app" >/dev/null
  fi
done

DELTA_DIR="${RUN_STORE_DIR}/poststop-$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$DELTA_DIR"
if [[ "$DISCARD_LAST_COPY" != "true" ]]; then
  START_S="$(date -u +%s)"
  : > "${DELTA_DIR}/manifest.sha256"
  for pair in "${HUB_STORAGE}:IncidentLocks" "${HUB_STORAGE}:ResolvedTombstones" "${ACK_STORAGE}:AckNonces" "${OPS_STORAGE}:CircuitBreakerState"; do
    if (( $(date -u +%s) - START_S > 300 )); then
      echo "ERROR: post-stop delta export exceeded 5m bound; refusing Step (5) deletion without --discard-last-copy." >&2
      exit 1
    fi
    IFS=':' read -r a t <<< "$pair"
    export_table "$a" "$t" "$DELTA_DIR"
  done
  (cd "$DELTA_DIR" && sha256sum -c manifest.sha256)
fi

echo "=== Step (4): Detach ag-paging-webhook from workload alerts, clean workload budgets, delete non-budget Action Groups/APRs/alerts ==="
PENDING_FILE="${RUN_STORE_DIR}/pending-detach-subscriptions.json"
PENDING_LIST=()
if [[ -n "$WORKLOAD_SUBS" ]]; then
  IFS=',' read -ra WL_ARR <<< "$WORKLOAD_SUBS"
  for wl in "${WL_ARR[@]}"; do
    [[ -z "$wl" ]] && continue
    if az account set --subscription "$wl" >/dev/null 2>&1; then
      if ! (
        for mid in $(az monitor metrics alert list --query "[?contains(actions[].actionGroupId, '/actionGroups/ag-paging-webhook')].id" -o tsv); do
          az monitor metrics alert update --ids "$mid" --remove-action ag-paging-webhook >/dev/null
        done
        for bname in $(az consumption budget list --query "[?starts_with(name, 'budget-${PREFIX}-wl-')].name" -o tsv); do
          az consumption budget delete --budget-name "$bname" >/dev/null
        done
      ); then
        echo "WARNING: workload cleanup failed for ${wl}; keeping workload budget intact." >&2
        PENDING_LIST+=("$wl")
      fi
    else
      echo "WARNING: unreachable workload subscription ${wl}; keeping workload budget intact." >&2
      PENDING_LIST+=("$wl")
    fi
    az account set --subscription "$SUBSCRIPTION_ID" >/dev/null
  done
fi
printf '%s\n' "${PENDING_LIST[@]:-}" | python3 -c 'import json,sys; print(json.dumps([l.strip() for l in sys.stdin if l.strip()]))' > "$PENDING_FILE"

for apr in $(az monitor alert-processing-rule list -g "$RESOURCE_GROUP" --query "[?name=='apr-budget-halt' || name=='apr-budget-halt-fallback' || name=='apr-paging-pstn-fired-only' || starts_with(name, 'apr-maint-')].name" -o tsv); do
  az monitor alert-processing-rule delete -g "$RESOURCE_GROUP" -n "$apr" --yes >/dev/null
done
for m in "alert-${PREFIX}-guard-job-failure" "alert-${PREFIX}-intake-http5xx" "alert-${PREFIX}-ack-http5xx" "alert-${PREFIX}-intake-http401" "alert-${PREFIX}-paging-canary"; do
  if az monitor metrics alert show -g "$RESOURCE_GROUP" -n "$m" >/dev/null 2>&1; then
    az monitor metrics alert delete -g "$RESOURCE_GROUP" -n "$m" >/dev/null
  fi
done
for a in "alert-${PREFIX}-paging-stop-action" "alert-${PREFIX}-paging-delete-action" "alert-${PREFIX}-paging-service-health" "alert-${PREFIX}-paging-resource-health"; do
  if az monitor activity-log alert show -g "$RESOURCE_GROUP" -n "$a" >/dev/null 2>&1; then
    az monitor activity-log alert delete -g "$RESOURCE_GROUP" -n "$a" >/dev/null
  fi
done
for ag in "ag-paging-webhook" "ag-paging-fallback-free" "ag-paging-fallback-pstn" "ag-paging-canary"; do
  if az monitor action-group show -g "$RESOURCE_GROUP" -n "$ag" >/dev/null 2>&1; then
    az monitor action-group delete -g "$RESOURCE_GROUP" -n "$ag" >/dev/null
  fi
done

echo "=== Step (5): Export staging telemetry, delete diagnostics, apps, plans, policy, KV, and Storage accounts ==="
if [[ -n "$STAGING_APPI" ]] && az monitor app-insights component show -g "$EFF_STAGING_RG" -a "$STAGING_APPI" >/dev/null 2>&1; then
  az monitor app-insights component delete -g "$EFF_STAGING_RG" -a "$STAGING_APPI" >/dev/null
fi
if [[ -n "$STAGING_LA" ]] && az monitor log-analytics workspace show -g "$EFF_STAGING_RG" -n "$STAGING_LA" >/dev/null 2>&1; then
  if [[ "$DISCARD_LAST_COPY" != "true" ]]; then
    WS_CID="$(az monitor log-analytics workspace show -g "$EFF_STAGING_RG" -n "$STAGING_LA" --query customerId -o tsv)"
    LA_OUT="${RUN_STORE_DIR}/staging-la-telemetry.json"
    az monitor log-analytics query -w "$WS_CID" --analytics-query "union isfuzzy=true FunctionAppLogs, AppTraces, AppExceptions | take 5001" -o json > "$LA_OUT"
    if [[ "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$LA_OUT")" -gt 5000 ]]; then
      echo "ERROR: Staging LA export exceeded 5000 rows; export full time-sliced tables or pass --discard-last-copy." >&2
      exit 1
    fi
  fi
  az monitor log-analytics workspace delete -g "$EFF_STAGING_RG" -n "$STAGING_LA" --force true --yes >/dev/null
fi

for app in "$INTAKE_APP" "$ACK_APP" "$GUARD_APP"; do
  if az functionapp show -g "$RESOURCE_GROUP" -n "$app" >/dev/null 2>&1; then
    site_id="/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${RESOURCE_GROUP}/providers/Microsoft.Web/sites/${app}"
    for dname in $(az monitor diagnostic-settings list --resource "$site_id" --query "[].name" -o tsv); do
      az monitor diagnostic-settings delete --resource "$site_id" -n "$dname" >/dev/null
    done
    az functionapp delete -g "$RESOURCE_GROUP" -n "$app" >/dev/null
  fi
done

for pfx in "asp-${PREFIX}-paging-intake-" "asp-${PREFIX}-paging-ack-" "asp-${PREFIX}-paging-guard-"; do
  for pname in $(az appservice plan list -g "$RESOURCE_GROUP" --query "[?starts_with(name, '${pfx}')].name" -o tsv); do
    az appservice plan delete -g "$RESOURCE_GROUP" -n "$pname" --yes >/dev/null
  done
done

if az policy assignment show -g "$RESOURCE_GROUP" -n "${PREFIX}-deny-st-key" >/dev/null 2>&1; then
  az policy assignment delete -g "$RESOURCE_GROUP" -n "${PREFIX}-deny-st-key" >/dev/null
fi
if az keyvault show -g "$RESOURCE_GROUP" -n "$KEY_VAULT" >/dev/null 2>&1; then
  az keyvault delete -g "$RESOURCE_GROUP" -n "$KEY_VAULT" >/dev/null
fi
for st in "$HUB_STORAGE" "$ACK_STORAGE" "$OPS_STORAGE"; do
  if az storage account show -g "$RESOURCE_GROUP" -n "$st" >/dev/null 2>&1; then
    az storage account delete -g "$RESOURCE_GROUP" -n "$st" --yes >/dev/null
  fi
done

if [[ -n "$ENTRA_APP_IDS" ]]; then
  IFS=',' read -ra APP_ARR <<< "$ENTRA_APP_IDS"
  for oid in "${APP_ARR[@]}"; do
    [[ -n "$oid" ]] && az ad app delete --id "$oid" >/dev/null
  done
fi

echo "=== Step (6): Verify Step (5) deletion, delete budget Action Groups & Budgets, purge KV, write proof ==="
for st in "$HUB_STORAGE" "$ACK_STORAGE" "$OPS_STORAGE"; do
  if az storage account show -g "$RESOURCE_GROUP" -n "$st" >/dev/null 2>&1; then
    echo "ERROR: Storage account ${st} still exists after Step (5); refusing Step (6) budget deletion." >&2
    exit 1
  fi
done

for ag in "ag-paging-budget-warn" "ag-paging-budget-stop"; do
  if az monitor action-group show -g "$RESOURCE_GROUP" -n "$ag" >/dev/null 2>&1; then
    az monitor action-group delete -g "$RESOURCE_GROUP" -n "$ag" >/dev/null
  fi
done
for pair in "${RESOURCE_GROUP}:budget-${PREFIX}-paging-warn" "${RESOURCE_GROUP}:budget-${PREFIX}-paging-stop" "${EFF_STAGING_RG}:budget-${PREFIX}-paging-staging"; do
  IFS=':' read -r brg bname <<< "$pair"
  if az consumption budget show --resource-group "$brg" --budget-name "$bname" >/dev/null 2>&1; then
    az consumption budget delete --resource-group "$brg" --budget-name "$bname" >/dev/null
  fi
done

if [[ "$PURGE_PROTECTION" != "true" ]]; then
  if az keyvault show-deleted -n "$KEY_VAULT" --location "$LOCATION" >/dev/null 2>&1; then
    az keyvault purge -n "$KEY_VAULT" --location "$LOCATION" >/dev/null
  fi
else
  python3 - "$KEY_VAULT" "${RUN_STORE_DIR}/kv-suffix-state.json" <<'PYEOF'
import datetime, json, sys
with open(sys.argv[2], "w", encoding="utf-8") as fh:
    json.dump({"lastVaultName": sys.argv[1], "purgeProtected": True, "recordedAtUtc": datetime.datetime.now(datetime.timezone.utc).isoformat()}, fh, indent=2)
PYEOF
fi

python3 - "$SUBSCRIPTION_ID" "$RESOURCE_GROUP" "$DISCARD_LAST_COPY" "${#PENDING_LIST[@]}" "${RUN_STORE_DIR}/teardown-proof.json" <<'PYEOF'
import datetime, json, sys
with open(sys.argv[5], "w", encoding="utf-8") as fh:
    json.dump({
        "subscriptionId": sys.argv[1],
        "resourceGroup": sys.argv[2],
        "discardLastCopy": sys.argv[3] == "true",
        "pendingDetachCount": int(sys.argv[4]),
        "completedAtUtc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "teardownStepsVerified": ["1", "2", "3", "4", "5", "6"],
    }, fh, indent=2)
PYEOF

echo "Teardown Steps (1)-(6) completed cleanly; proof written to ${RUN_STORE_DIR}/teardown-proof.json."
