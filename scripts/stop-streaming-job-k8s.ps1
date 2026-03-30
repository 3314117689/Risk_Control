param(
    [string]$JobId,
    [string]$JobName = "pyflink-risk-scoring-k8s",
    [string]$FlinkReleaseName = "fengkong-flink",
    [string]$FlinkNamespace = "fengkong-stream"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. "$PSScriptRoot/common.ps1"
Add-DevPath

$repoRoot = Split-Path $PSScriptRoot -Parent
Set-Location $repoRoot

$kubectl = Resolve-Tool -Command "kubectl" -Fallbacks @("D:\tools\bin\kubectl.exe", "C:\Program Files\Docker\Docker\resources\bin\kubectl.exe")
if (-not $kubectl) {
    throw "kubectl not found."
}

$jobFile = Join-Path $repoRoot ".run\streaming-job-k8s.id"
if (-not $JobId -and (Test-Path $jobFile)) {
    $JobId = (Get-Content $jobFile -ErrorAction SilentlyContinue | Select-Object -First 1)
}

$jobManagerPod = $null
$json = & $kubectl get pods -n $FlinkNamespace -l "app.kubernetes.io/instance=$FlinkReleaseName,app.kubernetes.io/component=jobmanager" -o json
if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($json)) {
    try {
        $items = @(($json | ConvertFrom-Json).items | Sort-Object { $_.metadata.creationTimestamp } -Descending)
        foreach ($item in $items) {
            $deleting = $false
            $deletionProp = $item.metadata.PSObject.Properties["deletionTimestamp"]
            if ($deletionProp -and $deletionProp.Value) {
                $deleting = $true
            }
            if ($deleting) {
                continue
            }
            $conditions = @($item.status.conditions)
            $ready = @($conditions | Where-Object { $_.type -eq "Ready" -and $_.status -eq "True" }).Count -gt 0
            if ($ready) {
                $jobManagerPod = [string]$item.metadata.name
                break
            }
        }
    } catch {
        $jobManagerPod = $null
    }
}

if (-not $jobManagerPod) {
    throw "No ready Flink jobmanager pod found for release '$FlinkReleaseName' in namespace '$FlinkNamespace'."
}

if (-not $JobId) {
    $overviewRaw = & $kubectl exec -n $FlinkNamespace $jobManagerPod -- curl -s http://127.0.0.1:8081/jobs/overview
    if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($overviewRaw)) {
        try {
            $overview = $overviewRaw | ConvertFrom-Json
            $running = @($overview.jobs | Where-Object { $_.name -eq $JobName -and $_.state -eq "RUNNING" })
            if ($running.Count -gt 0) {
                $JobId = [string]$running[0].jid
            }
        } catch {
            $JobId = $null
        }
    }
}

if (-not $JobId) {
    Write-Host "No running k8s job found for name=$JobName"
    exit 0
}

Write-Host "Cancelling k8s job $JobId ..."
& $kubectl exec -n $FlinkNamespace $jobManagerPod -- flink cancel $JobId
if ($LASTEXITCODE -ne 0) {
    throw "Failed to cancel k8s job: $JobId"
}

if (Test-Path $jobFile) {
    Remove-Item $jobFile -Force -ErrorAction SilentlyContinue
}

Write-Host "Job cancelled: $JobId"
