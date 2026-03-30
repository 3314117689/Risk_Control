param(
    [string]$ReleaseName = "fengkong-observability",
    [string]$Namespace = "fengkong-monitoring",
    [int]$LocalPort = 19090,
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

$promPodReady = $false
if ($releaseFound) {
    $podsResp = Invoke-External -Command { & $kubectl get pods -n $Namespace -l "app.kubernetes.io/instance=$ReleaseName" -o json }
    if ($podsResp.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($podsResp.Output)) {
        try {
            $pods = @(($podsResp.Output | ConvertFrom-Json).items)
            if ($pods.Count -gt 0) {
                $conditions = @($pods[0].status.conditions)
                $promPodReady = @($conditions | Where-Object { $_.type -eq "Ready" -and $_.status -eq "True" }).Count -gt 0
            }
        } catch {
            $promPodReady = $false
        }
    }
    Write-Check -Name "prometheus-pod-ready" -Ok $promPodReady -Detail $(if ($promPodReady) { "ready" } else { "not ready" })
    if (-not $promPodReady) { $issues += "prometheus-pod-ready" }
}

$pfProc = $null
try {
    if ($issues.Count -eq 0) {
        $runDir = Join-Path $repoRoot ".run"
        if (-not (Test-Path $runDir)) {
            New-Item -ItemType Directory -Path $runDir | Out-Null
        }
        $pfOut = Join-Path $runDir "pf-observability-k8s.out.log"
        $pfErr = Join-Path $runDir "pf-observability-k8s.err.log"
        foreach ($f in @($pfOut, $pfErr)) {
            if (Test-Path $f) {
                Remove-Item $f -Force -ErrorAction SilentlyContinue
            }
        }

        $portForwardArg = "{0}:9090" -f $LocalPort
        $pfProc = Start-Process -FilePath $kubectl -ArgumentList @("port-forward", "-n", $Namespace, "svc/$ReleaseName", $portForwardArg) -PassThru -RedirectStandardOutput $pfOut -RedirectStandardError $pfErr

        $promReady = $false
        for ($i = 0; $i -lt 20; $i++) {
            Start-Sleep -Milliseconds 700
            try {
                $resp = Invoke-WebRequest -Uri ("http://localhost:" + $LocalPort + "/-/ready") -UseBasicParsing -TimeoutSec 2
                if ($resp.StatusCode -eq 200) {
                    $promReady = $true
                    break
                }
            } catch {
                # retry
            }
        }

        Write-Check -Name "prometheus-ready-endpoint" -Ok $promReady -Detail $(if ($promReady) { "up" } else { "not reachable" })
        if (-not $promReady) {
            $issues += "prometheus-ready-endpoint"
        }

        if ($promReady) {
            $targetsResp = Invoke-RestMethod -Uri ("http://localhost:" + $LocalPort + "/api/v1/targets") -TimeoutSec 5
            $required = @("model-service-k8s", "flink-jobmanager-k8s", "flink-taskmanager-k8s")
            foreach ($name in $required) {
                $matched = @($targetsResp.data.activeTargets | Where-Object { $_.scrapePool -eq $name })
                if ($matched.Count -eq 0) {
                    Write-Check -Name ("prom-target-" + $name) -Ok $false -Detail "missing"
                    $issues += ("prom-target-" + $name)
                    continue
                }
                $healthy = @($matched | Where-Object { $_.health -eq "up" }).Count -gt 0
                Write-Check -Name ("prom-target-" + $name) -Ok $healthy -Detail $(if ($healthy) { "up" } else { "not up" })
                if (-not $healthy) { $issues += ("prom-target-" + $name) }
            }

            $rulesResp = Invoke-RestMethod -Uri ("http://localhost:" + $LocalPort + "/api/v1/rules") -TimeoutSec 5
            $ruleNames = @()
            foreach ($group in $rulesResp.data.groups) {
                foreach ($rule in $group.rules) {
                    $ruleNames += [string]$rule.name
                }
            }
            foreach ($ruleName in @("FlinkTaskmanagerDownK8s", "ModelServiceDownK8s", "DlqSpikeK8s")) {
                $exists = $ruleNames -contains $ruleName
                Write-Check -Name ("prom-rule-" + $ruleName) -Ok $exists -Detail $(if ($exists) { "loaded" } else { "missing" })
                if (-not $exists) { $issues += ("prom-rule-" + $ruleName) }
            }
        }
    }
}
finally {
    if ($pfProc -and -not $pfProc.HasExited) {
        Stop-Process -Id $pfProc.Id -Force -ErrorAction SilentlyContinue
    }
}

if ($issues.Count -eq 0) {
    Write-Host "Result: READY"
    exit 0
}

Write-Host ("Result: PARTIAL (" + ($issues -join ",") + ")")
if ($Strict) { exit 1 }
exit 2
