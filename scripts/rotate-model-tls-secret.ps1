param(
    [string]$Namespace = "fengkong",
    [string]$ReleaseName = "fengkong-model",
    [string]$SecretName = "model-service-tls",
    [Parameter(Mandatory = $true)][string]$CertFile,
    [Parameter(Mandatory = $true)][string]$KeyFile,
    [int]$WarningDays = 30,
    [switch]$NoRestart,
    [switch]$RunRehearsalCheck,
    [switch]$Strict
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. "$PSScriptRoot/common.ps1"
Add-DevPath

if ($WarningDays -lt 1) {
    throw "WarningDays must be >= 1"
}

$repoRoot = Split-Path $PSScriptRoot -Parent
Set-Location $repoRoot

$kubectl = Resolve-Tool -Command "kubectl" -Fallbacks @("D:\tools\bin\kubectl.exe", "C:\Program Files\Docker\Docker\resources\bin\kubectl.exe")
if (-not $kubectl) {
    throw "kubectl not found."
}

if (-not (Test-Path $CertFile)) {
    throw "CertFile not found: $CertFile"
}
if (-not (Test-Path $KeyFile)) {
    throw "KeyFile not found: $KeyFile"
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

Write-Host "Applying TLS secret..."
$applyResp = Invoke-External -Command {
    & $kubectl create secret tls $SecretName -n $Namespace --cert $CertFile --key $KeyFile --dry-run=client -o yaml | & $kubectl apply -f -
}
if ($applyResp.ExitCode -eq 0) {
    Write-Check -Name "secret-apply" -Ok $true -Detail ("updated: " + $Namespace + "/" + $SecretName)
} else {
    Write-Check -Name "secret-apply" -Ok $false -Detail "failed"
    if (-not [string]::IsNullOrWhiteSpace($applyResp.Output)) {
        Write-Host $applyResp.Output
    }
    $issues += "secret-apply"
}

if ($issues.Count -eq 0 -and (-not $NoRestart)) {
    Write-Host "Restarting model deployment..."
    $restartResp = Invoke-External -Command { & $kubectl rollout restart ("deployment/" + $ReleaseName) -n $Namespace }
    if ($restartResp.ExitCode -ne 0) {
        Write-Check -Name "rollout-restart" -Ok $false -Detail "failed"
        if ($restartResp.Output) { Write-Host $restartResp.Output }
        $issues += "rollout-restart"
    } else {
        Write-Check -Name "rollout-restart" -Ok $true -Detail "triggered"
    }

    if ($issues.Count -eq 0) {
        $waitResp = Invoke-External -Command { & $kubectl rollout status ("deployment/" + $ReleaseName) -n $Namespace --timeout 240s }
        $ok = $waitResp.ExitCode -eq 0
        Write-Check -Name "rollout-status" -Ok $ok -Detail $(if ($ok) { "ready" } else { "failed" })
        if (-not $ok) {
            if ($waitResp.Output) { Write-Host $waitResp.Output }
            $issues += "rollout-status"
        }
    }
}

if ($issues.Count -eq 0) {
    $checkResp = Invoke-External -Command { & (Join-Path $PSScriptRoot "check-model-tls-secret.ps1") -Namespace $Namespace -SecretName $SecretName -WarningDays $WarningDays }
    if (-not [string]::IsNullOrWhiteSpace($checkResp.Output)) {
        Write-Host $checkResp.Output
    }
    $ok = ($checkResp.ExitCode -eq 0) -and ($checkResp.Output -match "Result:\s+READY")
    if (-not $ok) {
        $issues += "check-model-tls-secret"
    }
}

if ($issues.Count -eq 0 -and $RunRehearsalCheck) {
    $rehearsalResp = Invoke-External -Command { & (Join-Path $PSScriptRoot "check-k8s-rehearsal.ps1") -ReleaseName $ReleaseName -Namespace $Namespace }
    if (-not [string]::IsNullOrWhiteSpace($rehearsalResp.Output)) {
        Write-Host $rehearsalResp.Output
    }
    $ok = ($rehearsalResp.ExitCode -eq 0) -and ($rehearsalResp.Output -match "Result:\s+READY")
    if (-not $ok) {
        $issues += "check-k8s-rehearsal"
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
