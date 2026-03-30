param(
    [string]$ReleaseName = "fengkong-flink",
    [string]$Namespace = "fengkong-stream",
    [switch]$Strict
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. "$PSScriptRoot/common.ps1"
Add-DevPath

$repoRoot = Split-Path $PSScriptRoot -Parent
Set-Location $repoRoot

$kubectl = Resolve-Tool -Command "kubectl" -Fallbacks @("D:\tools\bin\kubectl.exe", "C:\Program Files\Docker\Docker\resources\bin\kubectl.exe")
$helm = Resolve-Tool -Command "helm" -Fallbacks @("D:\tools\bin\helm.exe")

if (-not $kubectl) { throw "kubectl not found." }
if (-not $helm) { throw "helm not found." }

function Write-Check {
    param([string]$Name, [bool]$Ok, [string]$Detail)
    if ($Ok) {
        Write-Host "[OK] ${Name}: $Detail"
    } else {
        Write-Host "[WARN] ${Name}: $Detail"
    }
}

function Invoke-External {
    param([scriptblock]$Command)
    $previousAction = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $raw = & $Command 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousAction
    }
    return [PSCustomObject]@{
        ExitCode = $code
        Output = (@($raw | ForEach-Object { "$_".TrimEnd() }) -join "`n").Trim()
    }
}

$issues = @()

$releaseFound = $false
$releaseList = Invoke-External -Command { & $helm ls -n $Namespace -o json }
if ($releaseList.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($releaseList.Output)) {
    try {
        $releases = @($releaseList.Output | ConvertFrom-Json)
        $target = @($releases | Where-Object { $_.name -eq $ReleaseName })
        if ($target.Count -gt 0) {
            $releaseFound = $true
            Write-Check -Name "helm-release" -Ok $true -Detail ("deployed: " + $ReleaseName)
        }
    } catch {
        $releaseFound = $false
    }
}
if (-not $releaseFound) {
    Write-Check -Name "helm-release" -Ok $false -Detail ("not found in namespace " + $Namespace)
    $issues += "helm-release"
}

$jobmanagerReady = $false
$taskmanagerReady = $false
$jobmanagerPod = ""

if ($releaseFound) {
    $podsResp = Invoke-External -Command { & $kubectl get pods -n $Namespace -l "app.kubernetes.io/instance=$ReleaseName" -o json }
    if ($podsResp.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($podsResp.Output)) {
        try {
            $pods = @(($podsResp.Output | ConvertFrom-Json).items)
            $jm = @($pods | Where-Object { $_.metadata.name -like "*-jobmanager-*" } | Select-Object -First 1)
            $tm = @($pods | Where-Object { $_.metadata.name -like "*-taskmanager-*" } | Select-Object -First 1)

            if ($jm.Count -gt 0) {
                $jobmanagerPod = [string]$jm[0].metadata.name
                $cond = @($jm[0].status.conditions | Where-Object { $_.type -eq "Ready" -and $_.status -eq "True" })
                $jobmanagerReady = $cond.Count -gt 0
            }

            if ($tm.Count -gt 0) {
                $condTm = @($tm[0].status.conditions | Where-Object { $_.type -eq "Ready" -and $_.status -eq "True" })
                $taskmanagerReady = $condTm.Count -gt 0
            }
        } catch {
            $jobmanagerReady = $false
            $taskmanagerReady = $false
        }
    }

    Write-Check -Name "jobmanager-ready" -Ok $jobmanagerReady -Detail $(if ($jobmanagerReady) { $jobmanagerPod } else { "not ready" })
    if (-not $jobmanagerReady) { $issues += "jobmanager-ready" }

    Write-Check -Name "taskmanager-ready" -Ok $taskmanagerReady -Detail $(if ($taskmanagerReady) { "ready" } else { "not ready" })
    if (-not $taskmanagerReady) { $issues += "taskmanager-ready" }
}

if ($jobmanagerReady -and $jobmanagerPod) {
    $overviewResp = Invoke-External -Command { & $kubectl exec -n $Namespace $jobmanagerPod -- curl -s http://127.0.0.1:8081/overview }
    if ($overviewResp.ExitCode -eq 0) {
        try {
            $ov = $overviewResp.Output | ConvertFrom-Json
            $tmCount = [int]$ov.taskmanagers
            $slotsTotal = [int]$ov.'slots-total'
            $ok = $tmCount -ge 1
            Write-Check -Name "flink-overview" -Ok $ok -Detail ("taskmanagers=" + $tmCount + ", slots_total=" + $slotsTotal)
            if (-not $ok) { $issues += "flink-overview" }
        } catch {
            Write-Check -Name "flink-overview" -Ok $false -Detail "invalid JSON"
            $issues += "flink-overview"
        }
    } else {
        Write-Check -Name "flink-overview" -Ok $false -Detail "kubectl exec failed"
        $issues += "flink-overview"
    }
}

if ($issues.Count -eq 0) {
    Write-Host "Result: READY"
    exit 0
}

Write-Host ("Result: PARTIAL (" + ($issues -join ",") + ")")
if ($Strict) { exit 1 }
exit 2
