<#
.SYNOPSIS
Export-gated retention purge for serverless alert paging tables and terminal Durable Task Hub rows.
.DESCRIPTION
Run from an ephemeral Azure Cloud Shell session (No storage account required).
Paginates Table Storage queries, exports rows older than the configured retention threshold
to an external run store, verifies SHA-256 checksums, and refuses deletion unless export succeeds
or -DiscardLastCopy is explicitly passed (never implied by -Force).
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string]$HubStorageAccount,
    [Parameter(Mandatory)] [string]$AckStorageAccount,
    [Parameter(Mandatory)] [string]$ResourceGroup,
    [Parameter(Mandatory)] [string]$ExportDir,
    [string]$DurableTaskHubName = "PagingHub",
    [int]$RetentionDays = 30,
    [int]$RetentionMinutes = 0,
    [switch]$DiscardLastCopy,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$cutoffEpoch = if ($RetentionMinutes -gt 0) {
    [DateTimeOffset]::UtcNow.AddMinutes(-$RetentionMinutes).ToUnixTimeSeconds()
} else {
    [DateTimeOffset]::UtcNow.AddDays(-$RetentionDays).ToUnixTimeSeconds()
}

if (-not (Test-Path -LiteralPath $ExportDir)) {
    New-Item -ItemType Directory -Path $ExportDir -Force | Out-Null
}

function Invoke-AzEntityQueryAll {
    param([string]$Account, [string]$Table, [string]$Filter)
    $all = @()
    $nextPk = $null
    $nextRk = $null
    do {
        $azArgs = @("storage", "entity", "query", "--account-name", $Account, "--table-name", $Table, "--auth-mode", "login", "-o", "json")
        if ($Filter) { $azArgs += @("--filter", $Filter) }
        if ($nextPk -and $nextRk) { $azArgs += @("--marker", "nextPartitionKey=$nextPk", "nextRowKey=$nextRk") }
        $raw = az @azArgs
        if ($LASTEXITCODE -ne 0) { throw "Failed querying $Account/$Table" }
        $obj = $raw | ConvertFrom-Json
        if ($obj.PSObject.Properties["items"] -and $null -ne $obj.items) {
            $all += @($obj.items)
        }
        $marker = if ($obj.PSObject.Properties["nextMarker"]) { $obj.nextMarker } else { $null }
        $nextPk = if ($marker -and $marker.PSObject.Properties["nextPartitionKey"]) { $marker.nextPartitionKey } else { $null }
        $nextRk = if ($marker -and $marker.PSObject.Properties["nextRowKey"]) { $marker.nextRowKey } else { $null }
    } while ($nextPk -and $nextRk)
    return $all
}

function Get-RowTimestampEpoch {
    param($Row)
    foreach ($field in @("archivedAtUtc", "recordedAtUtc", "expiresAtUtc", "pendingUntilUtc")) {
        if ($Row.PSObject.Properties[$field] -and $Row.$field) {
            return [int64]$Row.$field
        }
    }
    foreach ($isoField in @("LastUpdatedTime", "CreatedTime", "Timestamp")) {
        if ($Row.PSObject.Properties[$isoField] -and $Row.$isoField) {
            try {
                return ([DateTimeOffset]::Parse([string]$Row.$isoField)).ToUnixTimeSeconds()
            } catch {
                continue
            }
        }
    }
    return 0
}

$targets = @(
    @{ Account = $HubStorageAccount; Table = "IncidentLocks"; Partition = "history"; TerminalOnly = $false },
    @{ Account = $HubStorageAccount; Table = "IncidentLocks"; Partition = "poison"; TerminalOnly = $false },
    @{ Account = $HubStorageAccount; Table = "ResolvedTombstones"; Partition = "tombstone"; TerminalOnly = $false },
    @{ Account = $AckStorageAccount; Table = "AckNonces"; Partition = "nonce"; TerminalOnly = $false },
    @{ Account = $HubStorageAccount; Table = "${DurableTaskHubName}Instances"; Partition = ""; TerminalOnly = $true }
)

$terminalStates = @("Completed", "Terminated", "Failed", "Canceled")
$manifestPath = Join-Path $ExportDir "manifest.sha256"
$manifestLines = @()
$exportedRows = @()
$terminalInstanceIds = @{}

foreach ($t in $targets) {
    $filter = if ($t.Partition) { "PartitionKey eq '$($t.Partition)'" } else { "" }
    $partTag = if ($t.Partition) { "-$($t.Partition)" } else { "" }
    $outFile = Join-Path $ExportDir "$($t.Account)-$($t.Table)$partTag.json"

    if ($DryRun) {
        Write-Host "[DRY-RUN] Would paginate $($t.Account)/$($t.Table) ($($t.Partition)) cutoff=$cutoffEpoch -> $outFile"
        continue
    }

    $rows = Invoke-AzEntityQueryAll -Account $t.Account -Table $t.Table -Filter $filter
    $expired = @($rows | Where-Object {
        $ts = Get-RowTimestampEpoch -Row $_
        $tsOk = ($ts -gt 0 -and $ts -le $cutoffEpoch)
        if (-not $tsOk) { return $false }
        if ($t.TerminalOnly) {
            $status = if ($_.PSObject.Properties["RuntimeStatus"]) { [string]$_.RuntimeStatus } else { "" }
            if ($status -notin $terminalStates) { return $false }
            $terminalInstanceIds[[string]$_.PartitionKey] = $true
        }
        return $true
    })

    $expired | ConvertTo-Json -Depth 10 -InputObject @($expired) | Set-Content -LiteralPath $outFile -Encoding UTF8
    $hash = (Get-FileHash -LiteralPath $outFile -Algorithm SHA256).Hash.ToLowerInvariant()
    $manifestLines += "$hash  $(Split-Path -Leaf $outFile)"
    foreach ($r in $expired) {
        $exportedRows += @{ Account = $t.Account; Table = $t.Table; Row = $r }
    }
}

# Only purge Durable History rows belonging to terminal expired Instances (never active/Partitions rows).
if (-not $DryRun -and $terminalInstanceIds.Count -gt 0) {
    $histOut = Join-Path $ExportDir "$HubStorageAccount-${DurableTaskHubName}History.json"
    $histRows = Invoke-AzEntityQueryAll -Account $HubStorageAccount -Table "${DurableTaskHubName}History" -Filter ""
    $expiredHist = @($histRows | Where-Object { $terminalInstanceIds.ContainsKey([string]$_.PartitionKey) })
    ConvertTo-Json -Depth 10 -InputObject @($expiredHist) | Set-Content -LiteralPath $histOut -Encoding UTF8
    $hHash = (Get-FileHash -LiteralPath $histOut -Algorithm SHA256).Hash.ToLowerInvariant()
    $manifestLines += "$hHash  $(Split-Path -Leaf $histOut)"
    foreach ($hr in $expiredHist) {
        $exportedRows += @{ Account = $HubStorageAccount; Table = "${DurableTaskHubName}History"; Row = $hr }
    }
}

if ($DryRun) {
    Write-Host "[DRY-RUN] Retention preview complete; no rows deleted."
    return
}

if (-not $DiscardLastCopy) {
    $manifestLines | Set-Content -LiteralPath $manifestPath -Encoding UTF8
    foreach ($line in $manifestLines) {
        $parts = $line -split "\s{2,}"
        $filePath = Join-Path $ExportDir $parts[1]
        if (-not (Test-Path -LiteralPath $filePath)) {
            throw "Export verification failed: missing $filePath. Refusing deletion without -DiscardLastCopy."
        }
        $actual = (Get-FileHash -LiteralPath $filePath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -ne $parts[0]) {
            throw "SHA-256 mismatch on $filePath. Refusing deletion."
        }
    }
}

foreach ($item in $exportedRows) {
    $r = $item.Row
    $etag = if ($r.PSObject.Properties["odata.etag"] -and $r.'odata.etag') { $r.'odata.etag' } else { "*" }
    if ($PSCmdlet.ShouldProcess("$($item.Account)/$($item.Table)/$($r.PartitionKey)/$($r.RowKey)", "Delete expired row")) {
        az storage entity delete `
            --account-name $item.Account `
            --table-name $item.Table `
            --partition-key $r.PartitionKey `
            --row-key $r.RowKey `
            --if-match $etag `
            --auth-mode login | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Failed deleting $($item.Table)/$($r.PartitionKey)/$($r.RowKey)" }
    }
}
Write-Host "Retention purge completed ($($exportedRows.Count) table rows removed; cutoffEpoch=$cutoffEpoch; rg=$ResourceGroup)."
