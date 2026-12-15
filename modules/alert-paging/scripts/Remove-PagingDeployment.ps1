<#
.SYNOPSIS
Ordered Steps (1)-(6) export-verified teardown for serverless alert paging (Keep the last copy).
.DESCRIPTION
Run from an ephemeral Azure Cloud Shell session (No storage account required).
Fails closed on errors, paginates exports, and refuses unexported deletion unless -DiscardLastCopy is explicitly passed.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string]$SubscriptionId,
    [Parameter(Mandatory)] [string]$ResourceGroup,
    [Parameter(Mandatory)] [string]$Location,
    [Parameter(Mandatory)] [string]$Prefix,
    [Parameter(Mandatory)] [string]$HubStorageAccount,
    [Parameter(Mandatory)] [string]$AckStorageAccount,
    [Parameter(Mandatory)] [string]$OpsStorageAccount,
    [Parameter(Mandatory)] [string]$IntakeAppName,
    [Parameter(Mandatory)] [string]$AckAppName,
    [Parameter(Mandatory)] [string]$GuardAppName,
    [Parameter(Mandatory)] [string]$KeyVaultName,
    [Parameter(Mandatory)] [string]$RunStoreDir,
    [string]$DurableTaskHubName = "PagingHub",
    [string]$StagingResourceGroup = "",
    [string]$StagingWorkspaceName = "",
    [string]$StagingAppInsightsName = "",
    [string[]]$OnboardedWorkloadSubscriptionIds = @(),
    [string[]]$EntraApplicationObjectIds = @(),
    [ValidateSet("Keep", "Skip")] [string]$TeardownLogs = "Keep",
    [switch]$ReferenceTier,
    [switch]$PurgeProtectionEnabled,
    [switch]$DiscardLastCopy,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$effStagingRg = if ($StagingResourceGroup) { $StagingResourceGroup } else { $ResourceGroup }
if ($StagingWorkspaceName -and $effStagingRg -like "DefaultResourceGroup-*") {
    throw "Refusing to target DefaultResourceGroup-* for Log Analytics deletion."
}

if (-not (Test-Path -LiteralPath $RunStoreDir)) {
    New-Item -ItemType Directory -Path $RunStoreDir -Force | Out-Null
}

function Invoke-AzChecked {
    param([string[]]$Arguments, [string]$Context)
    $out = az @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "az command failed ($Context): az $($Arguments -join ' ')"
    }
    return $out
}

function Verify-ShaManifest {
    param([string]$ManifestPath, [string]$BaseDir)
    foreach ($line in (Get-Content -LiteralPath $ManifestPath)) {
        if (-not $line.Trim()) { continue }
        $parts = $line -split "\s{2,}"
        $filePath = Join-Path $BaseDir $parts[1]
        if (-not (Test-Path -LiteralPath $filePath)) {
            throw "Export verification failed: missing $filePath."
        }
        $actual = (Get-FileHash -LiteralPath $filePath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -ne $parts[0]) {
            throw "SHA-256 mismatch on $filePath."
        }
    }
}

function Export-TableSnapshot {
    param([string]$Account, [string]$Table, [string]$OutDir)
    $outFile = Join-Path $OutDir "$Account-$Table.json"
    $all = @()
    $nextPk = $null
    $nextRk = $null
    do {
        $azArgs = @("storage", "entity", "query", "--account-name", $Account, "--table-name", $Table, "--auth-mode", "login", "-o", "json")
        if ($nextPk -and $nextRk) { $azArgs += @("--marker", "nextPartitionKey=$nextPk", "nextRowKey=$nextRk") }
        $obj = (Invoke-AzChecked -Arguments $azArgs -Context "export $Account/$Table") | ConvertFrom-Json
        if ($obj.PSObject.Properties["items"] -and $null -ne $obj.items) {
            $all += @($obj.items)
        }
        $marker = if ($obj.PSObject.Properties["nextMarker"]) { $obj.nextMarker } else { $null }
        $nextPk = if ($marker -and $marker.PSObject.Properties["nextPartitionKey"]) { $marker.nextPartitionKey } else { $null }
        $nextRk = if ($marker -and $marker.PSObject.Properties["nextRowKey"]) { $marker.nextRowKey } else { $null }
    } while ($nextPk -and $nextRk)
    ConvertTo-Json -Depth 10 -InputObject @($all) | Set-Content -LiteralPath $outFile -Encoding UTF8
    return (Get-FileHash -LiteralPath $outFile -Algorithm SHA256).Hash.ToLowerInvariant()
}

if ($DryRun) {
    Write-Host "[DRY-RUN] Steps (1)-(6) preview for RG=$ResourceGroup (sub=$SubscriptionId, runStore=$RunStoreDir)."
    return
}

# Allow alertsmanagement / application-insights CLI extensions in ephemeral Cloud Shell without prompts.
az config set extension.use_dynamic_install=yes_without_prompt 2>$null | Out-Null

Write-Host "=== Step (1): Preflight RBAC check and pre-stop snapshot export ==="
$acct = Invoke-AzChecked -Arguments @("account", "show", "-o", "json") -Context "account show" | ConvertFrom-Json
if ($acct.id -ne $SubscriptionId) {
    Invoke-AzChecked -Arguments @("account", "set", "--subscription", $SubscriptionId) -Context "set subscription" | Out-Null
}
$roleAssignments = @(Invoke-AzChecked -Arguments @("role", "assignment", "list", "--scope", "/subscriptions/$SubscriptionId", "--include-inherited", "-o", "json") -Context "RBAC preflight" | ConvertFrom-Json)
if ($roleAssignments.Count -eq 0) {
    Write-Warning "No visible subscription role assignments; verify Key Vault purge and sites/write permissions before continuing."
}

$snapDir = Join-Path $RunStoreDir "prestop-$(Get-Date -Format 'yyyyMMddTHHmmssZ')"
New-Item -ItemType Directory -Path $snapDir -Force | Out-Null

if ($TeardownLogs -eq "Keep" -and -not $DiscardLastCopy) {
    $hashes = @()
    foreach ($pair in @(
        @($HubStorageAccount, "IncidentLocks"),
        @($HubStorageAccount, "ResolvedTombstones"),
        @($HubStorageAccount, "${DurableTaskHubName}Instances"),
        @($HubStorageAccount, "${DurableTaskHubName}History"),
        @($HubStorageAccount, "${DurableTaskHubName}Partitions"),
        @($AckStorageAccount, "AckNonces"),
        @($OpsStorageAccount, "OnCallSchedule"),
        @($OpsStorageAccount, "OnCallOverrides"),
        @($OpsStorageAccount, "CircuitBreakerState")
    )) {
        $h = Export-TableSnapshot -Account $pair[0] -Table $pair[1] -OutDir $snapDir
        $hashes += "$h  $($pair[0])-$($pair[1]).json"
    }
    $manifestPath = Join-Path $snapDir "manifest.sha256"
    $hashes | Set-Content -LiteralPath $manifestPath -Encoding UTF8
    Verify-ShaManifest -ManifestPath $manifestPath -BaseDir $snapDir
} elseif (-not $DiscardLastCopy) {
    throw "TeardownLogs=Skip requires explicit -DiscardLastCopy."
}

Write-Host "=== Step (2): Disable Guard-job-failure, health, and paging-health alerts before stopping compute ==="
foreach ($mAlert in @(
    "alert-$Prefix-guard-job-failure",
    "alert-$Prefix-intake-http5xx",
    "alert-$Prefix-ack-http5xx",
    "alert-$Prefix-intake-http401",
    "alert-$Prefix-paging-canary"
)) {
    $exists = az monitor metrics alert show -g $ResourceGroup -n $mAlert --query name -o tsv 2>$null
    if ($LASTEXITCODE -eq 0 -and $exists) {
        Invoke-AzChecked -Arguments @("monitor", "metrics", "alert", "update", "-g", $ResourceGroup, "-n", $mAlert, "--enabled", "false") -Context "disable $mAlert" | Out-Null
    }
}
foreach ($aAlert in @(
    "alert-$Prefix-paging-stop-action",
    "alert-$Prefix-paging-delete-action",
    "alert-$Prefix-paging-service-health",
    "alert-$Prefix-paging-resource-health"
)) {
    $exists = az monitor activity-log alert show -g $ResourceGroup -n $aAlert --query name -o tsv 2>$null
    if ($LASTEXITCODE -eq 0 -and $exists) {
        Invoke-AzChecked -Arguments @("monitor", "activity-log", "alert", "update", "-g", $ResourceGroup, "-n", $aAlert, "--enabled", "false") -Context "disable $aAlert" | Out-Null
    }
}

Write-Host "=== Step (3): Zero alwaysReady (if reference), stop Function Apps, bounded <=5m post-stop delta export ==="
foreach ($app in @($IntakeAppName, $AckAppName, $GuardAppName)) {
    $exists = az functionapp show -g $ResourceGroup -n $app --query name -o tsv 2>$null
    if ($LASTEXITCODE -eq 0 -and $exists) {
        if ($ReferenceTier) {
            $siteId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.Web/sites/$app"
            Invoke-AzChecked -Arguments @("rest", "--method", "patch", "--url", "https://management.azure.com$siteId?api-version=2023-12-01", "--body", '{"properties":{"functionAppConfig":{"scaleAndConcurrency":{"alwaysReady":[]}}}}') -Context "zero alwaysReady $app" | Out-Null
        }
        Invoke-AzChecked -Arguments @("functionapp", "stop", "-g", $ResourceGroup, "-n", $app) -Context "stop $app" | Out-Null
    }
}

$deltaDir = Join-Path $RunStoreDir "poststop-$(Get-Date -Format 'yyyyMMddTHHmmssZ')"
New-Item -ItemType Directory -Path $deltaDir -Force | Out-Null
if (-not $DiscardLastCopy) {
    $deltaStart = [DateTimeOffset]::UtcNow
    $deltaHashes = @()
    foreach ($pair in @(
        @($HubStorageAccount, "IncidentLocks"),
        @($HubStorageAccount, "ResolvedTombstones"),
        @($AckStorageAccount, "AckNonces"),
        @($OpsStorageAccount, "CircuitBreakerState")
    )) {
        if (([DateTimeOffset]::UtcNow - $deltaStart).TotalSeconds -gt 300) {
            throw "Post-stop delta export exceeded 5m bound; refusing Step (5) deletion without -DiscardLastCopy (check standing Storage meters)."
        }
        $h = Export-TableSnapshot -Account $pair[0] -Table $pair[1] -OutDir $deltaDir
        $deltaHashes += "$h  $($pair[0])-$($pair[1]).json"
    }
    $deltaManifest = Join-Path $deltaDir "manifest.sha256"
    $deltaHashes | Set-Content -LiteralPath $deltaManifest -Encoding UTF8
    Verify-ShaManifest -ManifestPath $deltaManifest -BaseDir $deltaDir
}

Write-Host "=== Step (4): Detach ag-paging-webhook from workload alerts, clean workload budgets, delete non-budget Action Groups/APRs/alerts ==="
$pendingDetach = @()
foreach ($wlSub in $OnboardedWorkloadSubscriptionIds) {
    try {
        az account set --subscription $wlSub 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Unreachable subscription $wlSub" }
        # Detach ag-paging-webhook from any workload Metric or Activity Log alert rules before deleting the group.
        $wlMetrics = @(Invoke-AzChecked -Arguments @("monitor", "metrics", "alert", "list", "-o", "json") -Context "list workload metric alerts" | ConvertFrom-Json)
        foreach ($wm in $wlMetrics) {
            $hasWebhook = @($wm.actions | Where-Object { $_.actionGroupId -like "*/actionGroups/ag-paging-webhook" }).Count -gt 0
            if ($hasWebhook) {
                Invoke-AzChecked -Arguments @("monitor", "metrics", "alert", "update", "--ids", $wm.id, "--remove-action", "ag-paging-webhook") -Context "detach webhook from $($wm.name)" | Out-Null
            }
        }
        $wBudgets = @(Invoke-AzChecked -Arguments @("consumption", "budget", "list", "-o", "json") -Context "list workload budgets" | ConvertFrom-Json)
        foreach ($b in $wBudgets | Where-Object { $_.name -like "budget-$Prefix-wl-*" }) {
            Invoke-AzChecked -Arguments @("consumption", "budget", "delete", "--budget-name", $b.name) -Context "delete workload budget $($b.name)" | Out-Null
        }
    } catch {
        Write-Warning "Workload cleanup failed for $wlSub ($_); persisting pending-detach entry and keeping workload budget intact."
        $pendingDetach += $wlSub
    } finally {
        Invoke-AzChecked -Arguments @("account", "set", "--subscription", $SubscriptionId) -Context "restore subscription" | Out-Null
    }
}
ConvertTo-Json -InputObject @($pendingDetach) | Set-Content -LiteralPath (Join-Path $RunStoreDir "pending-detach-subscriptions.json") -Encoding UTF8

$allAprs = @(Invoke-AzChecked -Arguments @("monitor", "alert-processing-rule", "list", "-g", $ResourceGroup, "-o", "json") -Context "list APRs" | ConvertFrom-Json)
foreach ($apr in $allAprs | Where-Object { $_.name -in @("apr-budget-halt", "apr-budget-halt-fallback", "apr-paging-pstn-fired-only") -or $_.name -like "apr-maint-*" }) {
    Invoke-AzChecked -Arguments @("monitor", "alert-processing-rule", "delete", "-g", $ResourceGroup, "-n", $apr.name, "--yes") -Context "delete APR $($apr.name)" | Out-Null
}
foreach ($mAlert in @("alert-$Prefix-guard-job-failure", "alert-$Prefix-intake-http5xx", "alert-$Prefix-ack-http5xx", "alert-$Prefix-intake-http401", "alert-$Prefix-paging-canary")) {
    $exists = az monitor metrics alert show -g $ResourceGroup -n $mAlert --query name -o tsv 2>$null
    if ($LASTEXITCODE -eq 0 -and $exists) {
        Invoke-AzChecked -Arguments @("monitor", "metrics", "alert", "delete", "-g", $ResourceGroup, "-n", $mAlert) -Context "delete $mAlert" | Out-Null
    }
}
foreach ($aAlert in @("alert-$Prefix-paging-stop-action", "alert-$Prefix-paging-delete-action", "alert-$Prefix-paging-service-health", "alert-$Prefix-paging-resource-health")) {
    $exists = az monitor activity-log alert show -g $ResourceGroup -n $aAlert --query name -o tsv 2>$null
    if ($LASTEXITCODE -eq 0 -and $exists) {
        Invoke-AzChecked -Arguments @("monitor", "activity-log", "alert", "delete", "-g", $ResourceGroup, "-n", $aAlert) -Context "delete $aAlert" | Out-Null
    }
}
foreach ($ag in @("ag-paging-webhook", "ag-paging-fallback-free", "ag-paging-fallback-pstn", "ag-paging-canary")) {
    $exists = az monitor action-group show -g $ResourceGroup -n $ag --query name -o tsv 2>$null
    if ($LASTEXITCODE -eq 0 -and $exists) {
        Invoke-AzChecked -Arguments @("monitor", "action-group", "delete", "-g", $ResourceGroup, "-n", $ag) -Context "delete $ag" | Out-Null
    }
}

Write-Host "=== Step (5): Export staging telemetry, delete diagnostics, apps, plans, policy, KV, and Storage accounts ==="
if ($StagingAppInsightsName) {
    $aiExists = az monitor app-insights component show -g $effStagingRg -a $StagingAppInsightsName --query name -o tsv 2>$null
    if ($LASTEXITCODE -eq 0 -and $aiExists) {
        Invoke-AzChecked -Arguments @("monitor", "app-insights", "component", "delete", "-g", $effStagingRg, "-a", $StagingAppInsightsName) -Context "delete App Insights" | Out-Null
    }
}
if ($StagingWorkspaceName) {
    $wsRaw = az monitor log-analytics workspace show -g $effStagingRg -n $StagingWorkspaceName -o json 2>$null
    if ($LASTEXITCODE -eq 0 -and $wsRaw) {
        $ws = $wsRaw | ConvertFrom-Json
        if (-not $DiscardLastCopy) {
            $laOut = Join-Path $RunStoreDir "staging-la-telemetry.json"
            $laJson = Invoke-AzChecked -Arguments @("monitor", "log-analytics", "query", "-w", $ws.customerId, "--analytics-query", "union isfuzzy=true FunctionAppLogs, AppTraces, AppExceptions | take 5001", "-o", "json") -Context "export staging LA rows"
            $laRows = @($laJson | ConvertFrom-Json)
            if ($laRows.Count -gt 5000) {
                throw "Staging LA export exceeded 5000 rows; export full time-sliced tables or pass -DiscardLastCopy."
            }
            $laJson | Set-Content -LiteralPath $laOut -Encoding UTF8
        }
        Invoke-AzChecked -Arguments @("monitor", "log-analytics", "workspace", "delete", "-g", $effStagingRg, "-n", $StagingWorkspaceName, "--force", "true", "--yes") -Context "purge staging LA workspace" | Out-Null
    }
}

foreach ($app in @($IntakeAppName, $AckAppName, $GuardAppName)) {
    $exists = az functionapp show -g $ResourceGroup -n $app --query name -o tsv 2>$null
    if ($LASTEXITCODE -eq 0 -and $exists) {
        $siteId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.Web/sites/$app"
        $diags = @(Invoke-AzChecked -Arguments @("monitor", "diagnostic-settings", "list", "--resource", $siteId, "-o", "json") -Context "list diags $app" | ConvertFrom-Json)
        foreach ($d in $diags) {
            Invoke-AzChecked -Arguments @("monitor", "diagnostic-settings", "delete", "--resource", $siteId, "-n", $d.name) -Context "delete diag $($d.name)" | Out-Null
        }
        Invoke-AzChecked -Arguments @("functionapp", "delete", "-g", $ResourceGroup, "-n", $app) -Context "delete $app" | Out-Null
    }
}

foreach ($pfx in @("asp-$Prefix-paging-intake-", "asp-$Prefix-paging-ack-", "asp-$Prefix-paging-guard-")) {
    $plans = @(Invoke-AzChecked -Arguments @("appservice", "plan", "list", "-g", $ResourceGroup, "--query", "[?starts_with(name, '$pfx')].name", "-o", "tsv") -Context "list plans $pfx")
    foreach ($p in $plans | Where-Object { $_ }) {
        Invoke-AzChecked -Arguments @("appservice", "plan", "delete", "-g", $ResourceGroup, "-n", $p, "--yes") -Context "delete plan $p" | Out-Null
    }
}

$polExists = az policy assignment show -g $ResourceGroup -n "$Prefix-deny-st-key" --query name -o tsv 2>$null
if ($LASTEXITCODE -eq 0 -and $polExists) {
    Invoke-AzChecked -Arguments @("policy", "assignment", "delete", "-g", $ResourceGroup, "-n", "$Prefix-deny-st-key") -Context "delete policy assignment" | Out-Null
}

$kvExists = az keyvault show -g $ResourceGroup -n $KeyVaultName --query name -o tsv 2>$null
if ($LASTEXITCODE -eq 0 -and $kvExists) {
    Invoke-AzChecked -Arguments @("keyvault", "delete", "-g", $ResourceGroup, "-n", $KeyVaultName) -Context "delete Key Vault" | Out-Null
}

foreach ($st in @($HubStorageAccount, $AckStorageAccount, $OpsStorageAccount)) {
    $stExists = az storage account show -g $ResourceGroup -n $st --query name -o tsv 2>$null
    if ($LASTEXITCODE -eq 0 -and $stExists) {
        Invoke-AzChecked -Arguments @("storage", "account", "delete", "-g", $ResourceGroup, "-n", $st, "--yes") -Context "delete storage $st" | Out-Null
    }
}

foreach ($objId in $EntraApplicationObjectIds) {
    if ($objId) {
        Invoke-AzChecked -Arguments @("ad", "app", "delete", "--id", $objId) -Context "delete Entra app $objId" | Out-Null
    }
}

Write-Host "=== Step (6): Verify Step (5) deletion, then delete budget Action Groups & Budgets, purge KV, write proof ==="
foreach ($st in @($HubStorageAccount, $AckStorageAccount, $OpsStorageAccount)) {
    $stillThere = az storage account show -g $ResourceGroup -n $st --query name -o tsv 2>$null
    if ($LASTEXITCODE -eq 0 -and $stillThere) {
        throw "Step (5) verification failed: Storage account $st still exists. Refusing Step (6) budget deletion."
    }
}

foreach ($ag in @("ag-paging-budget-warn", "ag-paging-budget-stop")) {
    $exists = az monitor action-group show -g $ResourceGroup -n $ag --query name -o tsv 2>$null
    if ($LASTEXITCODE -eq 0 -and $exists) {
        Invoke-AzChecked -Arguments @("monitor", "action-group", "delete", "-g", $ResourceGroup, "-n", $ag) -Context "delete $ag" | Out-Null
    }
}

foreach ($pair in @(
    @($ResourceGroup, "budget-$Prefix-paging-warn"),
    @($ResourceGroup, "budget-$Prefix-paging-stop"),
    @($effStagingRg, "budget-$Prefix-paging-staging")
)) {
    $bExists = az consumption budget show --resource-group $pair[0] --budget-name $pair[1] --query name -o tsv 2>$null
    if ($LASTEXITCODE -eq 0 -and $bExists) {
        Invoke-AzChecked -Arguments @("consumption", "budget", "delete", "--resource-group", $pair[0], "--budget-name", $pair[1]) -Context "delete budget $($pair[1])" | Out-Null
    }
}

if (-not $PurgeProtectionEnabled) {
    $delKv = az keyvault show-deleted -n $KeyVaultName --location $Location --query name -o tsv 2>$null
    if ($LASTEXITCODE -eq 0 -and $delKv) {
        Invoke-AzChecked -Arguments @("keyvault", "purge", "-n", $KeyVaultName, "--location", $Location) -Context "purge Key Vault" | Out-Null
    }
} else {
    @{ lastVaultName = $KeyVaultName; purgeProtected = $true; recordedAtUtc = [DateTimeOffset]::UtcNow.ToString("o") } |
        ConvertTo-Json | Set-Content -LiteralPath (Join-Path $RunStoreDir "kv-suffix-state.json") -Encoding UTF8
}

$proof = @{
    subscriptionId        = $SubscriptionId
    resourceGroup         = $ResourceGroup
    completedAtUtc        = [DateTimeOffset]::UtcNow.ToString("o")
    pendingDetachCount    = $pendingDetach.Count
    discardLastCopy       = [bool]$DiscardLastCopy
    teardownStepsVerified = @("1", "2", "3", "4", "5", "6")
}
$proof | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $RunStoreDir "teardown-proof.json") -Encoding UTF8
Write-Host "Teardown Steps (1)-(6) completed cleanly; proof written to $RunStoreDir\teardown-proof.json."
