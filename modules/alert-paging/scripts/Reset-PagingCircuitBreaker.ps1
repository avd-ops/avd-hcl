<#
.SYNOPSIS
Post-breach circuit-breaker recovery runbook (exports stranded locks/queues with SHA-256 verification, restores CircuitBreakerState, disables APR halt, restarts intake/ack).
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string]$SubscriptionId,
    [Parameter(Mandatory)] [string]$ResourceGroup,
    [Parameter(Mandatory)] [string]$HubStorageAccount,
    [Parameter(Mandatory)] [string]$OpsStorageAccount,
    [Parameter(Mandatory)] [string]$IntakeAppName,
    [Parameter(Mandatory)] [string]$AckAppName,
    [Parameter(Mandatory)] [string]$ExportDir,
    [string[]]$ExtraBudgetHaltRuleIds = @(),
    [switch]$DiscardLastCopy
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$armPathRegex = "^/subscriptions/[0-9a-fA-F-]{36}/"
foreach ($extraId in $ExtraBudgetHaltRuleIds) {
    if ($extraId -and $extraId -notmatch $armPathRegex) {
        throw "Invalid ARM resource ID in ExtraBudgetHaltRuleIds: $extraId"
    }
}

if (-not (Test-Path -LiteralPath $ExportDir)) {
    New-Item -ItemType Directory -Path $ExportDir -Force | Out-Null
}

$at = "@"
$typeInt64 = "archivedAtUtc${at}odata.type=Edm.Int64"
$typeBool = "tripped${at}odata.type=Edm.Boolean"
$typeResetInt64 = "resetAtUtc${at}odata.type=Edm.Int64"

$manifestLines = @()
$manifestPath = Join-Path $ExportDir "reset-manifest.sha256"

# 1. Export & drain stranded active IncidentLocks into history
$rawLocks = az storage entity query --account-name $HubStorageAccount --table-name "IncidentLocks" --filter "PartitionKey eq 'active'" --auth-mode login -o json
if ($LASTEXITCODE -ne 0) { throw "Failed querying active IncidentLocks." }
$locksObj = $rawLocks | ConvertFrom-Json
$activeLocks = if ($locksObj.PSObject.Properties["items"] -and $null -ne $locksObj.items) { @($locksObj.items) } else { @() }

$snap = Join-Path $ExportDir "stranded-active-$(Get-Date -Format 'yyyyMMddTHHmmssZ').json"
ConvertTo-Json -Depth 10 -InputObject @($activeLocks) | Set-Content -LiteralPath $snap -Encoding UTF8
$manifestLines += "$((Get-FileHash -LiteralPath $snap -Algorithm SHA256).Hash.ToLowerInvariant())  $(Split-Path -Leaf $snap)"

# Export all ack-events messages iteratively before clearing (never truncate at 32!)
$qMsgs = @()
if (-not $DiscardLastCopy) {
    $qSnap = Join-Path $ExportDir "ack-events-drain-$(Get-Date -Format 'yyyyMMddTHHmmssZ').json"
    while ($true) {
        $batchRaw = az storage message get --account-name $HubStorageAccount --queue-name "ack-events" --num-messages 32 --visibility-timeout 60 --auth-mode login -o json
        if ($LASTEXITCODE -ne 0) { throw "Failed draining ack-events for export." }
        $batch = @($batchRaw | ConvertFrom-Json)
        if ($batch.Count -eq 0) { break }
        $qMsgs += $batch
        foreach ($m in $batch) {
            az storage message delete --account-name $HubStorageAccount --queue-name "ack-events" --id $m.id --pop-receipt $m.popReceipt --auth-mode login | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "Failed deleting exported ack-events message $($m.id)." }
        }
    }
    ConvertTo-Json -Depth 10 -InputObject @($qMsgs) | Set-Content -LiteralPath $qSnap -Encoding UTF8
    $manifestLines += "$((Get-FileHash -LiteralPath $qSnap -Algorithm SHA256).Hash.ToLowerInvariant())  $(Split-Path -Leaf $qSnap)"

    $manifestLines | Set-Content -LiteralPath $manifestPath -Encoding UTF8
    foreach ($line in $manifestLines) {
        $parts = $line -split "\s{2,}"
        $fp = Join-Path $ExportDir $parts[1]
        if ((Get-FileHash -LiteralPath $fp -Algorithm SHA256).Hash.ToLowerInvariant() -ne $parts[0]) {
            throw "SHA-256 verification failed for $fp."
        }
    }
} else {
    if ($PSCmdlet.ShouldProcess("$HubStorageAccount/ack-events", "Clear stranded ack-events queue (-DiscardLastCopy)")) {
        az storage message clear --account-name $HubStorageAccount --queue-name "ack-events" --auth-mode login | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Failed clearing ack-events." }
    }
}

$now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
foreach ($row in $activeLocks) {
    $rk = "$($row.RowKey)_$($row.instanceId)"
    $etag = if ($row.PSObject.Properties["odata.etag"] -and $row.'odata.etag') { $row.'odata.etag' } else { "*" }
    if ($PSCmdlet.ShouldProcess("IncidentLocks/history/$rk", "Archive stranded active lock")) {
        az storage entity insert --account-name $HubStorageAccount --table-name "IncidentLocks" --if-exists merge --auth-mode login `
            --entity "PartitionKey=history" "RowKey=$rk" "dedupKey=$($row.RowKey)" "instanceId=$($row.instanceId)" "reason=circuit_breaker_reset" "archivedAtUtc=$now" $typeInt64 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Failed archiving active lock $rk." }
        az storage entity delete --account-name $HubStorageAccount --table-name "IncidentLocks" --partition-key "active" --row-key $row.RowKey --if-match $etag --auth-mode login | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Failed deleting active lock $($row.RowKey)." }
    }
}

# 2. Restore prior enabled flags on paging-health alert rules from CircuitBreakerState
$rawRules = az storage entity query --account-name $OpsStorageAccount --table-name "CircuitBreakerState" --filter "PartitionKey eq 'health_rule'" --auth-mode login -o json
if ($LASTEXITCODE -ne 0) { throw "Failed querying CircuitBreakerState." }
$rulesObj = $rawRules | ConvertFrom-Json
$rules = if ($rulesObj.PSObject.Properties["items"] -and $null -ne $rulesObj.items) { @($rulesObj.items) } else { @() }
foreach ($rule in $rules) {
    $enabled = [bool]$rule.priorEnabled
    $rid = [string]$rule.resourceId
    if ($rid -notmatch $armPathRegex) { throw "Invalid ARM resourceId in CircuitBreakerState: $rid" }
    if ($PSCmdlet.ShouldProcess($rid, "Restore enabled=$enabled")) {
        $api = if ($rid -match "/metricAlerts/") { "2018-03-01" } else { "2020-10-01" }
        $doc = az rest --method get --url "https://management.azure.com${rid}?api-version=${api}" -o json | ConvertFrom-Json
        if ($LASTEXITCODE -ne 0) { throw "Failed reading $rid." }
        $doc.properties.enabled = $enabled
        $body = $doc | ConvertTo-Json -Depth 15 -Compress
        az rest --method put --url "https://management.azure.com${rid}?api-version=${api}" --body $body | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Failed updating $rid." }
    }
}

# 3. Disable apr-budget-halt and apr-budget-halt-fallback (2021-08-08 GA API)
$aprIds = @(
    "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.AlertsManagement/actionRules/apr-budget-halt",
    "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.AlertsManagement/actionRules/apr-budget-halt-fallback"
) + $ExtraBudgetHaltRuleIds
foreach ($apr in $aprIds) {
    if ($PSCmdlet.ShouldProcess($apr, "Disable budget-halt Alert Processing Rule")) {
        $doc = az rest --method get --url "https://management.azure.com${apr}?api-version=2021-08-08" -o json | ConvertFrom-Json
        if ($LASTEXITCODE -ne 0) { throw "Failed reading $apr." }
        $doc.properties.enabled = $false
        $body = $doc | ConvertTo-Json -Depth 15 -Compress
        az rest --method put --url "https://management.azure.com${apr}?api-version=2021-08-08" --body $body | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Failed disabling $apr." }
    }
}

# 4. Mark breaker untripped and restart intake & ack
$resetNow = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
if ($PSCmdlet.ShouldProcess($OpsStorageAccount, "Clear CircuitBreakerState and start intake/ack")) {
    az storage entity insert --account-name $OpsStorageAccount --table-name "CircuitBreakerState" --if-exists merge --auth-mode login `
        --entity "PartitionKey=breaker" "RowKey=state" "tripped=false" $typeBool "resetAtUtc=$resetNow" $typeResetInt64 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed updating CircuitBreakerState." }
    az functionapp start -g $ResourceGroup -n $IntakeAppName | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed starting $IntakeAppName." }
    az functionapp start -g $ResourceGroup -n $AckAppName | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed starting $AckAppName." }
}
Write-Host "Circuit-breaker reset completed; intake and ack restarted."
