param(
    [string]$Namespace = "fengkong",
    [string]$SecretName = "model-service-tls",
    [int]$WarningDays = 30,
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

$secretResp = Invoke-External -Command { & $kubectl get secret $SecretName -n $Namespace -o json }
if ($secretResp.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($secretResp.Output)) {
    Write-Check -Name "secret-exists" -Ok $false -Detail ("not found: " + $Namespace + "/" + $SecretName)
    $issues += "secret-exists"
} else {
    try {
        $secret = $secretResp.Output | ConvertFrom-Json

        $isTls = ([string]$secret.type -eq "kubernetes.io/tls")
        Write-Check -Name "secret-type" -Ok $isTls -Detail ("type=" + [string]$secret.type)
        if (-not $isTls) {
            $issues += "secret-type"
        }

        $crtB64 = [string]$secret.data."tls.crt"
        $keyB64 = [string]$secret.data."tls.key"
        $hasPair = (-not [string]::IsNullOrWhiteSpace($crtB64)) -and (-not [string]::IsNullOrWhiteSpace($keyB64))
        Write-Check -Name "secret-keys" -Ok $hasPair -Detail $(if ($hasPair) { "tls.crt/tls.key present" } else { "missing tls.crt or tls.key" })
        if (-not $hasPair) {
            $issues += "secret-keys"
        }

        if ($hasPair) {
            $rawBytes = [System.Convert]::FromBase64String($crtB64)
            $pemText = [System.Text.Encoding]::UTF8.GetString($rawBytes)

            $cert = $null
            if ($pemText -match "BEGIN CERTIFICATE") {
                $body = ($pemText -replace "-----BEGIN CERTIFICATE-----", "" -replace "-----END CERTIFICATE-----", "" -replace "\s", "")
                $der = [System.Convert]::FromBase64String($body)
                $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (, $der)
            } else {
                $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (, $rawBytes)
            }

            $now = Get-Date
            $notAfter = $cert.NotAfter
            $remainingDays = [math]::Floor(($notAfter - $now).TotalDays)
            $subject = [string]$cert.Subject

            $notExpired = $remainingDays -ge 0
            Write-Check -Name "cert-validity" -Ok $notExpired -Detail ("subject=" + $subject + ", notAfter=" + $notAfter.ToString("s"))
            if (-not $notExpired) {
                $issues += "cert-expired"
            }

            $notExpiringSoon = $remainingDays -ge $WarningDays
            Write-Check -Name "cert-expiry-window" -Ok $notExpiringSoon -Detail ("remaining_days=" + $remainingDays + ", warning_days=" + $WarningDays)
            if (-not $notExpiringSoon) {
                $issues += "cert-expiring-soon"
            }
        }
    } catch {
        Write-Check -Name "secret-parse" -Ok $false -Detail $_.Exception.Message
        $issues += "secret-parse"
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
