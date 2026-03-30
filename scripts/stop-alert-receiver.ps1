Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path $PSScriptRoot -Parent
Set-Location $repoRoot

$pidFile = Join-Path $repoRoot ".run\alert-receiver.pid"

if (Test-Path $pidFile) {
    $receiverPid = Get-Content $pidFile -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($receiverPid) {
        $proc = Get-Process -Id $receiverPid -ErrorAction SilentlyContinue
        if ($proc) {
            & taskkill /PID $receiverPid /T /F | Out-Null
        }
    }
    Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
}

try {
    $ownerPid = Get-NetTCPConnection -LocalPort 8010 -State Listen -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty OwningProcess
    if ($ownerPid) {
        $ownerProc = Get-CimInstance Win32_Process -Filter "ProcessId = $ownerPid" -ErrorAction SilentlyContinue
        if ($ownerProc -and $ownerProc.CommandLine -match "uvicorn\s+app.main:app" -and $ownerProc.CommandLine -match "--port\s+8010") {
            & taskkill /PID $ownerPid /T /F | Out-Null
        }
    }
} catch {
    # Keep stop operation idempotent.
}

Write-Host "Alert receiver stopped."
