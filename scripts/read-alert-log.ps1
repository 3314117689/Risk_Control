param(
    [string]$LogFile = ".run\alert-receiver-events.ndjson",
    [int]$Tail = 20
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path $PSScriptRoot -Parent
Set-Location $repoRoot

if ($Tail -lt 1) {
    throw "Tail must be >= 1"
}

$logPath = $LogFile
if (-not [System.IO.Path]::IsPathRooted($logPath)) {
    $logPath = Join-Path $repoRoot $logPath
}

if (-not (Test-Path $logPath)) {
    Write-Host "No alert log found: $logPath"
    exit 0
}

$lines = @(Get-Content -Path $logPath -ErrorAction Stop)
if ($lines.Count -eq 0) {
    Write-Host "Alert log is empty."
    exit 0
}

$rows = @()
foreach ($line in ($lines | Select-Object -Last $Tail)) {
    try {
        $record = $line | ConvertFrom-Json
        $payload = $record.alert
        $status = [string]$payload.status
        $alerts = @($payload.alerts)
        if ($alerts.Count -eq 0) {
            $rows += [PSCustomObject]@{
                received_at = $record.received_at
                status      = $status
                alertname   = "<none>"
                severity    = "<none>"
                summary     = "<none>"
            }
            continue
        }

        foreach ($a in $alerts) {
            $rows += [PSCustomObject]@{
                received_at = $record.received_at
                status      = $status
                alertname   = [string]$a.labels.alertname
                severity    = [string]$a.labels.severity
                summary     = [string]$a.annotations.summary
            }
        }
    } catch {
        $rows += [PSCustomObject]@{
            received_at = "<parse_error>"
            status      = "invalid_line"
            alertname   = ""
            severity    = ""
            summary     = ""
        }
    }
}

$rows | Format-Table -AutoSize
