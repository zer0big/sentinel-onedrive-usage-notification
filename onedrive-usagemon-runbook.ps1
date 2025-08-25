# OneDrive quota -> Logs Ingestion (PS7.2)
# Prereqs: MI + Graph (User.Read.All, Sites.Read.All), RBAC on DCR (Monitoring Metrics Publisher)
param([int] $TopUsers = 0)  # 0=all, N=top N

# === EDIT THESE ===
$dceUri         = " "  # <- Your DCE ingest endpoint
$dcrImmutableId = " "  # <- Your DCR immutableId
$streamName     = "Custom-OneDriveUsageLogs_CL"
# ===================

$ErrorActionPreference = "Stop"
$ingestApi = "2023-01-01"

function Get-GraphToken   { (Get-AzAccessToken -ResourceUrl "https://graph.microsoft.com").Token }
function Get-MonitorToken { (Get-AzAccessToken -ResourceUrl "https://monitor.azure.com").Token }
function Invoke-GraphGetJson([string]$Uri, [hashtable]$Headers) {
    try { Invoke-RestMethod -Method GET -Uri $Uri -Headers $Headers -TimeoutSec 120 -ErrorAction Stop }
    catch { Write-Warning ("Graph call failed: " + $Uri + " => " + $_.Exception.Message); $null }
}

Write-Output "Login with Managed Identity..."
Connect-AzAccount -Identity | Out-Null

# 1) SharePoint-licensed member users
$graphToken = Get-GraphToken
$gHeaders   = @{ Authorization = "Bearer $graphToken" }

$raw = New-Object System.Collections.Generic.List[object]
$url = "https://graph.microsoft.com/v1.0/users?`$filter=userType eq 'Member'&`$select=id,displayName,userPrincipalName,assignedPlans&`$top=999"
do {
    $resp = Invoke-GraphGetJson $url $gHeaders
    if ($resp -and $resp.value) { $raw.AddRange($resp.value) }
    $url = $resp.'@odata.nextLink'
} while ($url)

$licensed = $raw | Where-Object {
    $_.assignedPlans -and ($_.assignedPlans | Where-Object { $_.service -eq 'SharePoint' -and $_.capabilityStatus -eq 'Enabled' })
}
if ($TopUsers -gt 0) { $licensed = $licensed | Select-Object -First $TopUsers }
Write-Output ("Filter: SharePoint-licensed users -> " + ($licensed | Measure-Object).Count)

# 2) Collect quotas (skip 404)
$rows = New-Object System.Collections.Generic.List[object]
$ok = 0; $noDrive = 0; $err = 0
foreach ($u in $licensed) {
    try {
        $drive = Invoke-RestMethod -Method GET -Uri ("https://graph.microsoft.com/v1.0/users/{0}/drive" -f $u.id) -Headers $gHeaders -TimeoutSec 120 -ErrorAction Stop
        $q = $drive.quota
        if ($null -ne $q) {
            $usedBytes  = [int64]$q.used
            $totalBytes = [int64]$q.total
            $usedGb  = [Math]::Round(($usedBytes  / 1GB), 2)
            $totalGb = [Math]::Round(($totalBytes / 1GB), 2)
            $pct = 0.0; if ($totalBytes -gt 0) { $pct = [Math]::Round(($usedBytes / $totalBytes) * 100, 2) }
            $now = (Get-Date).ToUniversalTime().ToString("o")
            $rows.Add([pscustomobject]@{
                TimeGenerated     = $now
                UserPrincipalName = $u.userPrincipalName
                DisplayName       = $u.displayName
                UserId            = $u.id
                UsedBytes         = $usedBytes
                TotalBytes        = $totalBytes
                UsedGB            = $usedGb
                TotalGB           = $totalGb
                UsagePercent      = $pct
            })
            $ok++
        }
    }
    catch {
        $code = $null; try { $code = $_.Exception.Response.StatusCode.value__ } catch {}
        if ($code -eq 404) { Write-Warning ("No OneDrive (404): " + $u.userPrincipalName); $noDrive++ }
        else { Write-Warning ("Drive error ("+$code+"): " + $u.userPrincipalName + " - " + $_.Exception.Message); $err++ }
    }
}
Write-Output ("Records prepared: {0} (ok={1}, noDrive={2}, err={3})" -f $rows.Count,$ok,$noDrive,$err)
if ($rows.Count -eq 0) { Write-Output "No data to send."; return }

# 3) Ingest
$ingestUri = "{0}/dataCollectionRules/{1}/streams/{2}?api-version={3}" -f $dceUri,$dcrImmutableId,$streamName,$ingestApi
Write-Output ("Ingest URI: " + $ingestUri)

function Send-Batch([object[]] $batch) {
    $body    = $batch | ConvertTo-Json -Compress -Depth 5
    $token   = Get-MonitorToken
    $headers = @{ "Authorization" = "Bearer $token"; "Content-Type" = "application/json" }
    Invoke-RestMethod -Uri $ingestUri -Method POST -Headers $headers -Body $body -ErrorAction Stop | Out-Null
    Write-Output ("Batch sent: " + $batch.Count)
}
$size = 200
for ($i = 0; $i -lt $rows.Count; $i += $size) {
    $end = [Math]::Min($i + $size - 1, $rows.Count - 1)
    Send-Batch -batch $rows[$i..$end]
    Start-Sleep -Milliseconds 200
}
Write-Output ("Sent {0} rows -> {1}" -f $rows.Count,$streamName)
