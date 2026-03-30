param(
    [string]$JobId,
    [string]$JobName = "pyflink-risk-scoring"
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

$jobFile = Join-Path $repoRoot ".run\streaming-job.id"

if (-not $JobId -and (Test-Path $jobFile)) {
    $JobId = (Get-Content $jobFile -ErrorAction SilentlyContinue | Select-Object -First 1)
}

if (-not $JobId) {
    $overview = Invoke-RestMethod -Uri "http://localhost:8081/jobs/overview" -TimeoutSec 10
    $running = @($overview.jobs | Where-Object { $_.name -eq $JobName -and $_.state -eq "RUNNING" })
    if ($running.Count -gt 0) {
        $JobId = $running[0].jid
    }
}

if (-not $JobId) {
    Write-Host "No running job found for name=$JobName"
    exit 0
}

Write-Host "Cancelling job $JobId ..."
& $docker compose exec -T jobmanager flink cancel $JobId
if ($LASTEXITCODE -ne 0) {
    throw "Failed to cancel job: $JobId"
}

if (Test-Path $jobFile) {
    Remove-Item $jobFile -Force -ErrorAction SilentlyContinue
}

Write-Host "Job cancelled: $JobId"
