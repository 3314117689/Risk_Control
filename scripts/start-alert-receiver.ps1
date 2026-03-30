Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. "$PSScriptRoot/common.ps1"
Add-DevPath

$repoRoot = Split-Path $PSScriptRoot -Parent
Set-Location $repoRoot

$runDir = Join-Path $repoRoot ".run"
if (-not (Test-Path $runDir)) {
    New-Item -ItemType Directory -Path $runDir | Out-Null
}

$pidFile = Join-Path $runDir "alert-receiver.pid"
$logFile = Join-Path $runDir "alert-receiver-events.ndjson"
$venvPython = Join-Path $repoRoot ".venv\Scripts\python.exe"
$workDir = Join-Path $repoRoot "alert-receiver"

if (-not (Test-Path $venvPython)) {
    throw "Alert receiver requires $venvPython, but it does not exist."
}

$ready = $false
try {
    $health = Invoke-RestMethod -Uri "http://localhost:8010/healthz" -TimeoutSec 2
    if ($health.status -eq "ok") {
        $ready = $true
    }
} catch {
    $ready = $false
}

if (-not $ready) {
    $previousLogPath = $env:ALERT_LOG_PATH
    $env:ALERT_LOG_PATH = $logFile
    try {
        $proc = Start-Process -FilePath $venvPython -ArgumentList @("-m", "uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8010") -WorkingDirectory $workDir -PassThru
        Set-Content -Path $pidFile -Value $proc.Id -Encoding ascii
    } finally {
        if ($null -eq $previousLogPath) {
            Remove-Item Env:ALERT_LOG_PATH -ErrorAction SilentlyContinue
        } else {
            $env:ALERT_LOG_PATH = $previousLogPath
        }
    }
}

for ($i = 0; $i -lt 90; $i++) {
    try {
        $health = Invoke-RestMethod -Uri "http://localhost:8010/healthz" -TimeoutSec 2
        if ($health.status -eq "ok") {
            $ready = $true
            break
        }
    } catch {
        Start-Sleep -Seconds 1
    }
}

if (-not $ready) {
    try {
        $portOwner = Get-NetTCPConnection -LocalPort 8010 -State Listen -ErrorAction SilentlyContinue |
            Select-Object -First 1 -ExpandProperty OwningProcess
        if ($portOwner) {
            $ready = $true
        }
    } catch {
        $ready = $false
    }
}

if (-not $ready) {
    throw "Alert receiver did not become healthy in time."
}

try {
    $ownerPid = Get-NetTCPConnection -LocalPort 8010 -State Listen -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty OwningProcess
    if ($ownerPid) {
        Set-Content -Path $pidFile -Value $ownerPid -Encoding ascii
    }
} catch {
    # Ignore owner pid fallback failures.
}

Write-Host "Alert receiver is ready: http://localhost:8010/healthz"
Write-Host "Alert log: $logFile"
