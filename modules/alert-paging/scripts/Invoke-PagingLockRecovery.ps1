<#
.SYNOPSIS
Break-glass IncidentLocks recovery: archives a stuck active lock to history (dead_letter) and ETag-deletes active.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string]$HubStorageAccount,
    [Parameter(Mandatory)] [string]$DedupKey,
    [string]$Reason = "dead_letter"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$entity = az storage entity show `
    --account-name $HubStorageAccount `
    --table-name "IncidentLocks" `
    --partition-key "active" `
    --row-key $DedupKey `
    --auth-mode login -o json | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or -not $entity) {
    throw "Active lock not found for dedupKey=$DedupKey."
}

$instanceId = $entity.instanceId
$etag = if ($entity.'odata.etag') { $entity.'odata.etag' } else { "*" }
$now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$historyRowKey = "${DedupKey}_${instanceId}"
$at = "@"
$typeKey = "archivedAtUtc${at}odata.type=Edm.Int64"

if ($PSCmdlet.ShouldProcess("IncidentLocks/history/$historyRowKey", "Archive stuck lock and delete active row")) {
    az storage entity insert `
        --account-name $HubStorageAccount `
        --table-name "IncidentLocks" `
        --if-exists merge `
        --auth-mode login `
        --entity "PartitionKey=history" "RowKey=$historyRowKey" "dedupKey=$DedupKey" "instanceId=$instanceId" "reason=$Reason" "previousState=$($entity.state)" "archivedAtUtc=$now" $typeKey | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed archiving history row $historyRowKey." }

    az storage entity delete `
        --account-name $HubStorageAccount `
        --table-name "IncidentLocks" `
        --partition-key "active" `
        --row-key $DedupKey `
        --if-match $etag `
        --auth-mode login | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed deleting active lock $DedupKey." }
}
Write-Host "Archived stuck lock $historyRowKey and removed active row."
