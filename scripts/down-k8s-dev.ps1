param(
    [switch]$WithObservability,
    [switch]$DeleteNamespaces
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$scriptRoot = $PSScriptRoot

Write-Host "Stopping k8s streaming job..."
& (Join-Path $scriptRoot "stop-streaming-job-k8s.ps1")

if ($WithObservability) {
    Write-Host "Undeploying observability..."
    $obsArgs = @()
    if ($DeleteNamespaces) { $obsArgs += "-DeleteNamespace" }
    & (Join-Path $scriptRoot "helm-undeploy-observability-k8s.ps1") @obsArgs
}

Write-Host "Undeploying Flink..."
$flinkArgs = @()
if ($DeleteNamespaces) { $flinkArgs += "-DeleteNamespace" }
& (Join-Path $scriptRoot "helm-undeploy-flink.ps1") @flinkArgs

Write-Host "Undeploying Kafka..."
$kafkaArgs = @()
if ($DeleteNamespaces) { $kafkaArgs += "-DeleteNamespace" }
& (Join-Path $scriptRoot "helm-undeploy-kafka.ps1") @kafkaArgs

Write-Host "Undeploying model-service..."
$modelArgs = @()
if ($DeleteNamespaces) { $modelArgs += "-DeleteNamespace" }
& (Join-Path $scriptRoot "helm-undeploy-model.ps1") @modelArgs

Write-Host ""
Write-Host "K8s dev stack is down."
