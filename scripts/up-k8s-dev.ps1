param(
    [switch]$CreateKind,
    [switch]$BuildModelImage,
    [switch]$WithObservability,
    [string]$ModelApiKey = "",
    [switch]$ModelTlsEnabled,
    [string]$ModelTlsSecretName = "",
    [string]$ModelTlsVerify = "",
    [switch]$RunSmoke
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$scriptRoot = $PSScriptRoot

function Invoke-CheckWithRetry {
    param(
        [string]$ScriptPath,
        [string[]]$Arguments = @(),
        [int]$Retries = 5,
        [int]$SleepSeconds = 4
    )

    $psExe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    if (-not (Test-Path $psExe)) {
        $psExe = "powershell"
    }

    for ($i = 1; $i -le $Retries; $i++) {
        $invokeArgs = @("-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $ScriptPath) + $Arguments
        & $psExe @invokeArgs
        $code = $LASTEXITCODE
        if ($code -eq 0) {
            return
        }

        if ($i -lt $Retries) {
            Write-Warning ("Check failed, retrying in " + $SleepSeconds + "s: " + [System.IO.Path]::GetFileName($ScriptPath))
            Start-Sleep -Seconds $SleepSeconds
        }
    }

    throw ([System.IO.Path]::GetFileName($ScriptPath) + " failed after retries.")
}

Write-Host "Deploying model-service (Helm)..."
$modelArgs = @()
if ($CreateKind) { $modelArgs += "-CreateKind" }
if ($BuildModelImage) { $modelArgs += "-BuildImage" }
if ($ModelTlsEnabled) {
    if ([string]::IsNullOrWhiteSpace($ModelTlsSecretName)) {
        throw "ModelTlsSecretName is required when ModelTlsEnabled is set."
    }
    $modelArgs += @("-EnableTls", "-TlsSecretName", $ModelTlsSecretName)
    if ([string]::IsNullOrWhiteSpace($ModelTlsVerify)) {
        $ModelTlsVerify = "false"
    }
}
& (Join-Path $scriptRoot "helm-deploy-model.ps1") @modelArgs
if ($LASTEXITCODE -ne 0) { throw "helm-deploy-model failed." }

Write-Host "Deploying Kafka (Helm)..."
$kafkaArgs = @()
if ($CreateKind) { $kafkaArgs += "-CreateKind" }
& (Join-Path $scriptRoot "helm-deploy-kafka.ps1") @kafkaArgs
if ($LASTEXITCODE -ne 0) { throw "helm-deploy-kafka failed." }

Write-Host "Deploying Flink (Helm)..."
$flinkArgs = @()
if ($CreateKind) { $flinkArgs += "-CreateKind" }
& (Join-Path $scriptRoot "helm-deploy-flink.ps1") @flinkArgs
if ($LASTEXITCODE -ne 0) { throw "helm-deploy-flink failed." }

if ($WithObservability) {
    Write-Host "Deploying observability (Helm)..."
    $obsArgs = @()
    if ($CreateKind) { $obsArgs += "-CreateKind" }
    & (Join-Path $scriptRoot "helm-deploy-observability-k8s.ps1") @obsArgs
    if ($LASTEXITCODE -ne 0) { throw "helm-deploy-observability-k8s failed." }
}

Write-Host "Starting streaming job on k8s Flink..."
$modelUrl = "http://fengkong-model.fengkong.svc.cluster.local:8000/v1/predict"
if ($ModelTlsEnabled) {
    $modelUrl = "https://fengkong-model.fengkong.svc.cluster.local:8000/v1/predict"
}
& (Join-Path $scriptRoot "start-streaming-job-k8s.ps1") -ModelApiKey $ModelApiKey -ModelUrl $modelUrl -ModelTlsVerify $ModelTlsVerify
if ($LASTEXITCODE -ne 0) { throw "start-streaming-job-k8s failed." }

Write-Host "Running k8s checks..."
Invoke-CheckWithRetry -ScriptPath (Join-Path $scriptRoot "check-kafka-k8s.ps1") -Arguments @("-Strict")
Invoke-CheckWithRetry -ScriptPath (Join-Path $scriptRoot "check-flink-k8s.ps1") -Arguments @("-Strict")
Invoke-CheckWithRetry -ScriptPath (Join-Path $scriptRoot "check-k8s-rehearsal.ps1") -Arguments @("-Strict")
if ($WithObservability) {
    Invoke-CheckWithRetry -ScriptPath (Join-Path $scriptRoot "check-observability-k8s.ps1") -Arguments @("-Strict")
}

if ($RunSmoke) {
    Write-Host "Running k8s smoke..."
    & (Join-Path $scriptRoot "e2e-smoke-k8s.ps1") -Strict
    if ($LASTEXITCODE -ne 0) { throw "e2e-smoke-k8s failed." }
}

Write-Host ""
Write-Host "K8s dev stack is READY."
Write-Host "Model (port-forward): kubectl port-forward -n fengkong svc/fengkong-model 18000:8000"
Write-Host "Flink UI (port-forward): kubectl port-forward -n fengkong-stream svc/fengkong-flink-jobmanager 18081:8081"
if ($WithObservability) {
    Write-Host "Prometheus (port-forward): kubectl port-forward -n fengkong-monitoring svc/fengkong-observability 19090:9090"
}
