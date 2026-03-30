param(
    [string]$AlertName = "ManualDrillAlert",
    [string]$Severity = "warning",
    [string]$Service = "drill",
    [string]$Summary = "Manual alert drill from script",
    [string]$Description = "Synthetic alert pushed to Alertmanager API for end-to-end channel validation.",
    [int]$DurationMinutes = 5
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ($DurationMinutes -lt 1) {
    throw "DurationMinutes must be >= 1"
}

$now = [DateTime]::UtcNow
$end = $now.AddMinutes($DurationMinutes)

$payload = @(
    @{
        labels = @{
            alertname = $AlertName
            severity = $Severity
            service = $Service
        }
        annotations = @{
            summary = $Summary
            description = $Description
        }
        startsAt = $now.ToString("o")
        endsAt = $end.ToString("o")
    }
)

$convertCmd = Get-Command ConvertTo-Json -ErrorAction SilentlyContinue
if ($convertCmd -and $convertCmd.Parameters.ContainsKey("AsArray")) {
    $body = $payload | ConvertTo-Json -Depth 10 -Compress -AsArray
} else {
    $itemJson = $payload[0] | ConvertTo-Json -Depth 10 -Compress
    $body = "[" + $itemJson + "]"
}

Invoke-RestMethod -Method Post -Uri "http://localhost:9093/api/v2/alerts" -ContentType "application/json" -Body $body | Out-Null

Write-Host "Drill alert submitted to Alertmanager."
Write-Host "alertname=$AlertName severity=$Severity service=$Service"
Write-Host "Tip: run .\\scripts\\read-alert-log.ps1 -Tail 20 to confirm delivery."
