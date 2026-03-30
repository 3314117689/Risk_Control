param(
    [switch]$WithObservability,
    [switch]$PurgeData
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. "$PSScriptRoot/common.ps1"
Add-DevPath

$repoRoot = Split-Path $PSScriptRoot -Parent
Set-Location $repoRoot

$docker = Resolve-Tool -Command "docker" -Fallbacks @("C:\Program Files\Docker\Docker\resources\bin\docker.exe")
if (-not $docker) {
    throw "docker not found."
}

$profiles = @("--profile", "core")
if ($WithObservability) {
    $profiles += @("--profile", "observability")
}

$args = @("compose") + $profiles + @("down", "--remove-orphans")
if ($PurgeData) {
    $args += "-v"
}

& $docker @args
if ($LASTEXITCODE -ne 0) {
    throw "docker compose down failed."
}

if ($WithObservability) {
    & (Join-Path $PSScriptRoot "stop-alert-receiver.ps1")
}

Write-Host "Stopping local model service..."
$pidFile = Join-Path $repoRoot ".run\model-service.pid"
if (Test-Path $pidFile) {
    $modelPid = Get-Content $pidFile -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($modelPid) {
        $proc = Get-Process -Id $modelPid -ErrorAction SilentlyContinue
        if ($proc) {
            & taskkill /PID $modelPid /T /F | Out-Null
        }
    }
    Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
}

# Fallback: ensure no stale local uvicorn model-service process remains on port 8000.
try {
    $ownerPid = Get-NetTCPConnection -LocalPort 8000 -State Listen -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty OwningProcess
    if ($ownerPid) {
        $ownerProc = Get-CimInstance Win32_Process -Filter "ProcessId = $ownerPid" -ErrorAction SilentlyContinue
        if ($ownerProc -and $ownerProc.CommandLine -match "uvicorn\s+app.main:app" -and $ownerProc.CommandLine -match "--port\s+8000") {
            & taskkill /PID $ownerPid /T /F | Out-Null
        }
    }
} catch {
    # Ignore fallback failures and keep shutdown flow idempotent.
}

Write-Host "Environment stopped."
