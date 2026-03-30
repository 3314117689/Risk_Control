param(
    [switch]$WithObservability,
    [switch]$CreateKind,
    [string]$ModelApiKey = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. "$PSScriptRoot/common.ps1"
Add-DevPath

$repoRoot = Split-Path $PSScriptRoot -Parent
Set-Location $repoRoot

$docker = Resolve-Tool -Command "docker" -Fallbacks @("C:\Program Files\Docker\Docker\resources\bin\docker.exe")
$kind = Resolve-Tool -Command "kind" -Fallbacks @("D:\tools\bin\kind.exe")
$kubectl = Resolve-Tool -Command "kubectl" -Fallbacks @("D:\tools\bin\kubectl.exe", "C:\Program Files\Docker\Docker\resources\bin\kubectl.exe")

if (-not $docker) {
    throw "docker not found."
}

Write-Host "Checking Docker daemon..."
$prevAction = $ErrorActionPreference
$ErrorActionPreference = "Continue"
& $docker info *> $null
$dockerExit = $LASTEXITCODE
$ErrorActionPreference = $prevAction
if ($dockerExit -ne 0) {
    throw "Docker daemon is not ready. Start Docker Desktop first."
}

$profiles = @("--profile", "core")
if ($WithObservability) {
    $profiles += @("--profile", "observability")
}

Write-Host "Starting containers..."
& $docker compose @profiles up -d
if ($LASTEXITCODE -ne 0) {
    throw "docker compose up failed."
}

Write-Host "Waiting for Kafka health..."
$kafkaHealthy = $false
for ($i = 0; $i -lt 30; $i++) {
    $prevAction = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $state = & $docker inspect --format "{{.State.Health.Status}}" fengkong-kafka 2>$null
    $ErrorActionPreference = $prevAction

    if (($state -join "").Trim() -eq "healthy") {
        $kafkaHealthy = $true
        break
    }
    Start-Sleep -Seconds 4
}

if (-not $kafkaHealthy) {
    throw "Kafka did not become healthy in time."
}

Write-Host "Ensuring Kafka topics..."
& $docker compose exec -T kafka /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka:9092 --create --if-not-exists --topic risk.events.raw --partitions 3 --replication-factor 1
& $docker compose exec -T kafka /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka:9092 --create --if-not-exists --topic risk.events.scored --partitions 3 --replication-factor 1
& $docker compose exec -T kafka /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka:9092 --create --if-not-exists --topic risk.events.dlq --partitions 3 --replication-factor 1

Write-Host "Ensuring local model service..."
$runDir = Join-Path $repoRoot ".run"
$pidFile = Join-Path $runDir "model-service.pid"
$venvPython = Join-Path $repoRoot ".venv\Scripts\python.exe"
$modelWorkDir = Join-Path $repoRoot "model-service"

if (-not (Test-Path $runDir)) {
    New-Item -ItemType Directory -Path $runDir | Out-Null
}

$modelReady = $false
try {
    $health = Invoke-RestMethod -Uri "http://localhost:8000/healthz" -TimeoutSec 2
    if ($health.status -eq "ok") {
        $modelReady = $true
    }
} catch {
    $modelReady = $false
}

if (-not $modelReady) {
    if (-not (Test-Path $venvPython)) {
        throw "Local model-service requires $venvPython, but it does not exist."
    }

    $shouldStart = $true
    if (Test-Path $pidFile) {
        $modelPid = (Get-Content $pidFile -ErrorAction SilentlyContinue | Select-Object -First 1)
        if ($modelPid) {
            $existing = Get-Process -Id $modelPid -ErrorAction SilentlyContinue
            if ($existing) {
                $shouldStart = $false
            }
        }
    }

    if ($shouldStart) {
        if (-not [string]::IsNullOrWhiteSpace($ModelApiKey)) {
            $env:MODEL_API_KEY = $ModelApiKey
        }
        $proc = Start-Process -FilePath $venvPython -ArgumentList @("-m", "uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000") -WorkingDirectory $modelWorkDir -PassThru
        Set-Content -Path $pidFile -Value $proc.Id -Encoding ascii
    }
}

Write-Host "Waiting for model service..."
$modelReady = $false
for ($i = 0; $i -lt 60; $i++) {
    try {
        $health = Invoke-RestMethod -Uri "http://localhost:8000/healthz" -TimeoutSec 2
        if ($health.status -eq "ok") {
            $modelReady = $true
            break
        }
    } catch {
        Start-Sleep -Seconds 2
    }
}

if (-not $modelReady) {
    Write-Warning "Model service did not report healthy within the expected time."
}

$finalModelHealth = $null
try {
    $finalModelHealth = Invoke-RestMethod -Uri "http://localhost:8000/healthz" -TimeoutSec 2
} catch {
    $finalModelHealth = $null
}
if ($finalModelHealth -and $finalModelHealth.status -eq "ok" -and (-not [string]::IsNullOrWhiteSpace($ModelApiKey)) -and (-not $finalModelHealth.auth_enabled)) {
    Write-Warning "ModelApiKey was provided but running model-service reports auth disabled. Restart model-service to apply new auth env."
}

# On Windows, uvicorn may re-spawn and the listening process can differ from Start-Process PID.
$ownerPid = $null
try {
    $ownerPid = Get-NetTCPConnection -LocalPort 8000 -State Listen -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty OwningProcess
} catch {
    $ownerPid = $null
}

if ($ownerPid) {
    Set-Content -Path $pidFile -Value $ownerPid -Encoding ascii
}

if ($WithObservability) {
    Write-Host "Ensuring local alert receiver..."
    & (Join-Path $PSScriptRoot "start-alert-receiver.ps1")
}

if ($CreateKind) {
    if (-not $kind) {
        throw "kind not found."
    }
    if (-not $kubectl) {
        throw "kubectl not found."
    }

    $exists = & $kind get clusters | Select-String "^fengkong-dev$" -Quiet
    if (-not $exists) {
        Write-Host "Creating kind cluster fengkong-dev..."
        & $kind create cluster --name fengkong-dev --wait 120s
    } else {
        Write-Host "kind cluster fengkong-dev already exists."
    }

    Write-Host "Kubernetes nodes:"
    & $kubectl get nodes
}

Write-Host ""
Write-Host "Started successfully."
Write-Host "Flink UI:      http://localhost:8081"
Write-Host "Model service: http://localhost:8000/healthz"
Write-Host "Neo4j:         bolt://localhost:7687 (neo4j/password)"
if ($WithObservability) {
    Write-Host "Prometheus:    http://localhost:9090"
    Write-Host "Alertmanager:  http://localhost:9093"
    Write-Host "Grafana:       http://localhost:3000 (admin/admin123)"
    Write-Host "Alert receiver: http://localhost:8010/healthz"
}
