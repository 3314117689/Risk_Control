param(
    [string]$ReleaseName = "fengkong-kafka",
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
    $deployCheck = Invoke-External -Command { & $kubectl get deployment $ReleaseName -n $Namespace -o name }
    if ($deployCheck.ExitCode -eq 0 -and ($deployCheck.Output -match "deployment")) {
        $releaseFound = $true
        Write-Check -Name "helm-release" -Ok $true -Detail ("fallback by deployment: " + $ReleaseName)
    } else {
        Write-Check -Name "helm-release" -Ok $false -Detail ("not found in namespace " + $Namespace)
        $issues += "helm-release"
    }
}

$kafkaReady = $false
$kafkaPod = ""
if ($releaseFound) {
    $podsResp = Invoke-External -Command { & $kubectl get pods -n $Namespace -l "app.kubernetes.io/instance=$ReleaseName,app.kubernetes.io/component=kafka" -o json }
    if ($podsResp.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($podsResp.Output)) {
        try {
            $pods = @(($podsResp.Output | ConvertFrom-Json).items)
            if ($pods.Count -gt 0) {
                $kafkaPod = [string]$pods[0].metadata.name
                $cond = @($pods[0].status.conditions | Where-Object { $_.type -eq "Ready" -and $_.status -eq "True" })
                $kafkaReady = $cond.Count -gt 0
            }
        } catch {
            $kafkaReady = $false
        }
    }

    Write-Check -Name "kafka-pod-ready" -Ok $kafkaReady -Detail $(if ($kafkaReady) { $kafkaPod } else { "not ready" })
    if (-not $kafkaReady) { $issues += "kafka-pod-ready" }
}

if ($kafkaReady -and $kafkaPod) {
    $bootstrap = "$ReleaseName.$Namespace.svc.cluster.local:9092"
    $topicResp = Invoke-External -Command { & $kubectl exec -n $Namespace $kafkaPod -- /opt/kafka/bin/kafka-topics.sh --bootstrap-server $bootstrap --list }
    if ($topicResp.ExitCode -eq 0) {
        $topicCount = 0
        if (-not [string]::IsNullOrWhiteSpace($topicResp.Output)) {
            $topicCount = @($topicResp.Output -split "`n" | Where-Object { $_ -ne "" }).Count
        }
        Write-Check -Name "kafka-cli" -Ok $true -Detail ("topic_count=" + $topicCount)
    } else {
        Write-Check -Name "kafka-cli" -Ok $false -Detail "failed to list topics"
        $issues += "kafka-cli"
    }
}

if ($issues.Count -eq 0) {
    Write-Host "Result: READY"
    exit 0
}

Write-Host ("Result: PARTIAL (" + ($issues -join ",") + ")")
if ($Strict) { exit 1 }
exit 2
