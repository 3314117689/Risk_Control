param(
    [string]$ReleaseName = "fengkong-model",
    [string]$Namespace = "fengkong",
    [string]$ClusterName = "fengkong-dev",
    [switch]$Strict
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. "$PSScriptRoot/common.ps1"
Add-DevPath

$repoRoot = Split-Path $PSScriptRoot -Parent
Set-Location $repoRoot

$kind = Resolve-Tool -Command "kind" -Fallbacks @("D:\tools\bin\kind.exe")
$kubectl = Resolve-Tool -Command "kubectl" -Fallbacks @("D:\tools\bin\kubectl.exe", "C:\Program Files\Docker\Docker\resources\bin\kubectl.exe")
$helm = Resolve-Tool -Command "helm" -Fallbacks @("D:\tools\bin\helm.exe")

if (-not $kind) { throw "kind not found." }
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

$clusters = @(& $kind get clusters 2>$null)
if ($clusters -contains $ClusterName) {
    Write-Check -Name "kind-cluster" -Ok $true -Detail ("exists: " + $ClusterName)
} else {
    Write-Check -Name "kind-cluster" -Ok $false -Detail ("missing: " + $ClusterName)
    $issues += "kind-cluster"
}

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

$podName = ""
$readyPod = $false
if ($releaseFound) {
    $podsResp = Invoke-External -Command { & $kubectl get pods -n $Namespace -l "app.kubernetes.io/instance=$ReleaseName" -o json }
    if ($podsResp.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($podsResp.Output)) {
        try {
            $pods = @(($podsResp.Output | ConvertFrom-Json).items)
            if ($pods.Count -gt 0) {
                $podName = [string]$pods[0].metadata.name
                $conditions = @($pods[0].status.conditions)
                $readyCondition = @($conditions | Where-Object { $_.type -eq "Ready" -and $_.status -eq "True" })
                $readyPod = $readyCondition.Count -gt 0
                if ($readyPod) {
                    Write-Check -Name "k8s-pod-ready" -Ok $true -Detail $podName
                } else {
                    Write-Check -Name "k8s-pod-ready" -Ok $false -Detail ($podName + " not Ready")
                    $issues += "k8s-pod-ready"
                }
            } else {
                Write-Check -Name "k8s-pod-ready" -Ok $false -Detail "no pods found"
                $issues += "k8s-pod-ready"
            }
        } catch {
            Write-Check -Name "k8s-pod-ready" -Ok $false -Detail "failed to parse pod JSON"
            $issues += "k8s-pod-ready"
        }
    } else {
        Write-Check -Name "k8s-pod-ready" -Ok $false -Detail "kubectl get pods failed"
        $issues += "k8s-pod-ready"
    }
}

if ($readyPod -and $podName) {
    $tlsEnabled = $false
    $tlsResp = Invoke-External -Command { & $kubectl exec -n $Namespace $podName -- printenv MODEL_TLS_ENABLED }
    if ($tlsResp.ExitCode -eq 0 -and ($tlsResp.Output.Trim().ToLower() -eq "true")) {
        $tlsEnabled = $true
    }

    $scheme = $(if ($tlsEnabled) { "https" } else { "http" })
    if ($tlsEnabled) {
        $healthPy = "import ssl, urllib.request; ctx=ssl._create_unverified_context(); print(urllib.request.urlopen('${scheme}://127.0.0.1:8000/healthz', timeout=5, context=ctx).read().decode())"
    } else {
        $healthPy = "import urllib.request; print(urllib.request.urlopen('${scheme}://127.0.0.1:8000/healthz', timeout=5).read().decode())"
    }

    $modelApiKey = ""
    $apiKeyResp = Invoke-External -Command { & $kubectl exec -n $Namespace $podName -- printenv MODEL_API_KEY }
    if ($apiKeyResp.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($apiKeyResp.Output)) {
        $modelApiKey = [string]$apiKeyResp.Output
    }

    if ($modelApiKey) {
        $escaped = $modelApiKey.Replace("\", "\\").Replace("'", "\'")
        if ($tlsEnabled) {
            $predictPy = "import json, ssl, urllib.request; data=json.dumps({'features':[0.2,0.5,0.8]}).encode(); req=urllib.request.Request('${scheme}://127.0.0.1:8000/v1/predict', data=data, headers={'Content-Type':'application/json','x-api-key':'$escaped'}); ctx=ssl._create_unverified_context(); print(urllib.request.urlopen(req, timeout=5, context=ctx).read().decode())"
        } else {
            $predictPy = "import json, urllib.request; data=json.dumps({'features':[0.2,0.5,0.8]}).encode(); req=urllib.request.Request('${scheme}://127.0.0.1:8000/v1/predict', data=data, headers={'Content-Type':'application/json','x-api-key':'$escaped'}); print(urllib.request.urlopen(req, timeout=5).read().decode())"
        }
    } else {
        if ($tlsEnabled) {
            $predictPy = "import json, ssl, urllib.request; data=json.dumps({'features':[0.2,0.5,0.8]}).encode(); req=urllib.request.Request('${scheme}://127.0.0.1:8000/v1/predict', data=data, headers={'Content-Type':'application/json'}); ctx=ssl._create_unverified_context(); print(urllib.request.urlopen(req, timeout=5, context=ctx).read().decode())"
        } else {
            $predictPy = "import json, urllib.request; data=json.dumps({'features':[0.2,0.5,0.8]}).encode(); req=urllib.request.Request('${scheme}://127.0.0.1:8000/v1/predict', data=data, headers={'Content-Type':'application/json'}); print(urllib.request.urlopen(req, timeout=5).read().decode())"
        }
    }

    $healthResp = Invoke-External -Command { & $kubectl exec -n $Namespace $podName -- python3 -c $healthPy }
    if ($healthResp.ExitCode -eq 0) {
        try {
            $health = $healthResp.Output | ConvertFrom-Json
            if ($health.status -eq "ok") {
                Write-Check -Name "model-healthz" -Ok $true -Detail ("status=ok, version=" + $health.model_version)
            } else {
                Write-Check -Name "model-healthz" -Ok $false -Detail ("status=" + $health.status)
                $issues += "model-healthz"
            }
        } catch {
            Write-Check -Name "model-healthz" -Ok $false -Detail "invalid JSON response"
            $issues += "model-healthz"
        }
    } else {
        Write-Check -Name "model-healthz" -Ok $false -Detail ("kubectl exec failed: " + $healthResp.Output)
        $issues += "model-healthz"
    }

    $predictResp = Invoke-External -Command { & $kubectl exec -n $Namespace $podName -- python3 -c $predictPy }
    if ($predictResp.ExitCode -eq 0) {
        try {
            $predict = $predictResp.Output | ConvertFrom-Json
            $hasFields = ($null -ne $predict.score) -and ($null -ne $predict.risk_level) -and ($null -ne $predict.model_version)
            if ($hasFields) {
                $authMode = $(if ($modelApiKey) { "enabled" } else { "disabled" })
                $tlsMode = $(if ($tlsEnabled) { "https" } else { "http" })
                Write-Check -Name "model-predict" -Ok $true -Detail ("score=" + $predict.score + ", risk=" + $predict.risk_level + ", auth=" + $authMode + ", scheme=" + $tlsMode)
            } else {
                Write-Check -Name "model-predict" -Ok $false -Detail "missing required fields"
                $issues += "model-predict"
            }
        } catch {
            Write-Check -Name "model-predict" -Ok $false -Detail "invalid JSON response"
            $issues += "model-predict"
        }
    } else {
        Write-Check -Name "model-predict" -Ok $false -Detail ("kubectl exec failed: " + $predictResp.Output)
        $issues += "model-predict"
    }
}

if ($issues.Count -eq 0) {
    Write-Host "Result: READY"
    exit 0
}

Write-Host ("Result: PARTIAL (" + ($issues -join ",") + ")")
if ($Strict) {
    exit 1
}
exit 2
