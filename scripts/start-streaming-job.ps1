param(
    [string]$JobName = "pyflink-risk-scoring",
    [string]$ModelApiKey = "",
    [string]$ModelTlsVerify = "",
    [string]$ModelCaCert = ""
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

$runDir = Join-Path $repoRoot ".run"
if (-not (Test-Path $runDir)) {
    New-Item -ItemType Directory -Path $runDir | Out-Null
}
$jobFile = Join-Path $runDir "streaming-job.id"

if ([string]::IsNullOrWhiteSpace($ModelApiKey) -and $env:MODEL_API_KEY) {
    $ModelApiKey = [string]$env:MODEL_API_KEY
}
if ([string]::IsNullOrWhiteSpace($ModelTlsVerify) -and $env:MODEL_TLS_VERIFY) {
    $ModelTlsVerify = [string]$env:MODEL_TLS_VERIFY
}
if ([string]::IsNullOrWhiteSpace($ModelCaCert) -and $env:MODEL_CA_CERT) {
    $ModelCaCert = [string]$env:MODEL_CA_CERT
}

Write-Host "Checking Docker daemon..."
& $docker info *> $null
if ($LASTEXITCODE -ne 0) {
    throw "Docker daemon is not ready."
}

Write-Host "Checking Flink cluster..."
$jobManagerStatus = & $docker compose ps --services --filter "status=running" | Select-String "^jobmanager$" -Quiet
$taskManagerStatus = & $docker compose ps --services --filter "status=running" | Select-String "^taskmanager$" -Quiet
if (-not $jobManagerStatus -or -not $taskManagerStatus) {
    throw "Flink jobmanager/taskmanager is not running. Run .\scripts\up-dev.ps1 first."
}

Write-Host "Checking existing job..."
$overview = Invoke-RestMethod -Uri "http://localhost:8081/jobs/overview" -TimeoutSec 10
$existing = @($overview.jobs | Where-Object { $_.name -eq $JobName -and $_.state -eq "RUNNING" })
if ($existing.Count -gt 0) {
    $existingId = $existing[0].jid
    Set-Content -Path $jobFile -Value $existingId -Encoding ascii
    Write-Host "Job is already running: $existingId"
    exit 0
}

Write-Host "Submitting PyFlink job..."
$previousActionPreference = $ErrorActionPreference
$ErrorActionPreference = "Continue"

try {
    $execArgs = @("compose", "exec", "-T")
    if (-not [string]::IsNullOrWhiteSpace($ModelApiKey)) {
        $execArgs += @("-e", ("MODEL_API_KEY=" + $ModelApiKey))
    }
    if (-not [string]::IsNullOrWhiteSpace($ModelTlsVerify)) {
        $execArgs += @("-e", ("MODEL_TLS_VERIFY=" + $ModelTlsVerify))
    }
    if (-not [string]::IsNullOrWhiteSpace($ModelCaCert)) {
        $execArgs += @("-e", ("MODEL_CA_CERT=" + $ModelCaCert))
    }
    $execArgs += @("jobmanager", "flink", "run", "-d", "-py", "/opt/fengkong/streaming/pyflink_job.py", "-pyclientexec", "python3", "-pyexec", "python3")
    $submitOutput = & $docker @execArgs 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Host ($submitOutput -join "`n")
        throw "Failed to submit PyFlink job."
    }
} finally {
    $ErrorActionPreference = $previousActionPreference
}

$submitText = $submitOutput -join "`n"
$match = [regex]::Match($submitText, "Job has been submitted with JobID ([a-fA-F0-9]+)")
if (-not $match.Success) {
    Write-Host $submitText
    throw "Job submitted but JobID was not found in output."
}

$jobId = $match.Groups[1].Value.ToLower()
Set-Content -Path $jobFile -Value $jobId -Encoding ascii

Write-Host "Submitted job: $jobId"
Write-Host "Saved job id: $jobFile"
