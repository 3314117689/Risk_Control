param(
    [string]$Namespace = "fengkong",
    [string]$SecretName = "model-service-env",
    [string]$ModelApiKey = "",
    [switch]$Strict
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

if ([string]::IsNullOrWhiteSpace($ModelApiKey) -and (-not [string]::IsNullOrWhiteSpace($env:MODEL_API_KEY))) {
    $ModelApiKey = [string]$env:MODEL_API_KEY
}

if ([string]::IsNullOrWhiteSpace($ModelApiKey)) {
    throw "ModelApiKey is required (or set env MODEL_API_KEY)."
}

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

$nsResp = Invoke-External -Command { & $kubectl create namespace $Namespace --dry-run=client -o yaml | & $kubectl apply -f - }
$nsOk = $nsResp.ExitCode -eq 0
Write-Check -Name "namespace-ready" -Ok $nsOk -Detail $Namespace
if (-not $nsOk) {
    if (-not [string]::IsNullOrWhiteSpace($nsResp.Output)) {
        Write-Host $nsResp.Output
    }
    $issues += "namespace-ready"
}

if ($issues.Count -eq 0) {
    $applyResp = Invoke-External -Command {
        & $kubectl create secret generic $SecretName -n $Namespace --from-literal=("MODEL_API_KEY=" + $ModelApiKey) --dry-run=client -o yaml | & $kubectl apply -f -
    }
    $applyOk = $applyResp.ExitCode -eq 0
    Write-Check -Name "secret-apply" -Ok $applyOk -Detail ("updated: " + $Namespace + "/" + $SecretName)
    if (-not $applyOk) {
        if (-not [string]::IsNullOrWhiteSpace($applyResp.Output)) {
            Write-Host $applyResp.Output
        }
        $issues += "secret-apply"
    }
}

if ($issues.Count -eq 0) {
    $verifyResp = Invoke-External -Command { & $kubectl get secret $SecretName -n $Namespace -o jsonpath="{.data.MODEL_API_KEY}" }
    $verifyOk = ($verifyResp.ExitCode -eq 0) -and (-not [string]::IsNullOrWhiteSpace($verifyResp.Output))
    Write-Check -Name "secret-has-model-api-key" -Ok $verifyOk -Detail $(if ($verifyOk) { "present" } else { "missing" })
    if (-not $verifyOk) {
        if (-not [string]::IsNullOrWhiteSpace($verifyResp.Output)) {
            Write-Host $verifyResp.Output
        }
        $issues += "secret-has-model-api-key"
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
