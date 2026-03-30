param(
    [switch]$Strict
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. "$PSScriptRoot/common.ps1"
Add-DevPath

$repoRoot = Split-Path $PSScriptRoot -Parent
Set-Location $repoRoot

$helm = Resolve-Tool -Command "helm" -Fallbacks @("D:\tools\bin\helm.exe")
if (-not $helm) {
    throw "helm not found."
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

$charts = @(
    @{ Name = "model"; Path = "deploy/helm/fengkong-model" },
    @{ Name = "kafka"; Path = "deploy/helm/fengkong-kafka" },
    @{ Name = "flink"; Path = "deploy/helm/fengkong-flink" },
    @{ Name = "observability"; Path = "deploy/helm/fengkong-observability" }
)

foreach ($chart in $charts) {
    $render = Invoke-External -Command { & $helm template "security-check" $chart.Path --set "networkPolicy.enabled=true" }
    if ($render.ExitCode -ne 0) {
        Write-Check -Name ("render-" + $chart.Name) -Ok $false -Detail "helm template failed"
        $issues += ("render-" + $chart.Name)
        continue
    }

    $yaml = $render.Output

    $hasContainerHardening = $yaml -match "allowPrivilegeEscalation:\s*false"
    Write-Check -Name ("container-security-" + $chart.Name) -Ok $hasContainerHardening -Detail $(if ($hasContainerHardening) { "allowPrivilegeEscalation=false" } else { "missing" })
    if (-not $hasContainerHardening) {
        $issues += ("container-security-" + $chart.Name)
    }

    $hasSeccomp = $yaml -match "seccompProfile:\s*\r?\n\s*type:\s*RuntimeDefault"
    Write-Check -Name ("pod-security-" + $chart.Name) -Ok $hasSeccomp -Detail $(if ($hasSeccomp) { "seccompProfile=RuntimeDefault" } else { "missing" })
    if (-not $hasSeccomp) {
        $issues += ("pod-security-" + $chart.Name)
    }

    $hasServiceAccount = $yaml -match "(?m)^kind:\s*ServiceAccount$"
    Write-Check -Name ("serviceaccount-" + $chart.Name) -Ok $hasServiceAccount -Detail $(if ($hasServiceAccount) { "rendered" } else { "missing" })
    if (-not $hasServiceAccount) {
        $issues += ("serviceaccount-" + $chart.Name)
    }

    $hasServiceAccountName = $yaml -match "serviceAccountName:\s*(?!default\b)\S+"
    Write-Check -Name ("serviceaccountname-" + $chart.Name) -Ok $hasServiceAccountName -Detail $(if ($hasServiceAccountName) { "non-default" } else { "missing or default" })
    if (-not $hasServiceAccountName) {
        $issues += ("serviceaccountname-" + $chart.Name)
    }

    $hasNetworkPolicy = $yaml -match "(?m)^kind:\s*NetworkPolicy$"
    Write-Check -Name ("networkpolicy-" + $chart.Name) -Ok $hasNetworkPolicy -Detail $(if ($hasNetworkPolicy) { "rendered" } else { "missing" })
    if (-not $hasNetworkPolicy) {
        $issues += ("networkpolicy-" + $chart.Name)
    }
}

$modelSecretRender = Invoke-External -Command { & $helm template "security-check-model-secret" "deploy/helm/fengkong-model" --set "secretEnv.enabled=true" --set "secretEnv.create=true" --set-string "secretEnv.data.TEST_KEY=test-value" }
if ($modelSecretRender.ExitCode -ne 0) {
    Write-Check -Name "model-secret-render" -Ok $false -Detail "helm template failed"
    $issues += "model-secret-render"
} else {
    $modelYaml = $modelSecretRender.Output
    $hasModelSecret = $modelYaml -match "(?m)^kind:\s*Secret$"
    Write-Check -Name "model-secret-resource" -Ok $hasModelSecret -Detail $(if ($hasModelSecret) { "rendered" } else { "missing" })
    if (-not $hasModelSecret) {
        $issues += "model-secret-resource"
    }

    $hasModelSecretEnvFrom = $modelYaml -match "envFrom:\s*\r?\n\s*-\s*secretRef:\s*\r?\n\s*name:\s*\S+"
    Write-Check -Name "model-secret-envfrom" -Ok $hasModelSecretEnvFrom -Detail $(if ($hasModelSecretEnvFrom) { "wired" } else { "missing" })
    if (-not $hasModelSecretEnvFrom) {
        $issues += "model-secret-envfrom"
    }
}

$modelTlsRender = Invoke-External -Command { & $helm template "security-check-model-tls" "deploy/helm/fengkong-model" --set "tls.enabled=true" --set "tls.secretName=model-service-tls" }
if ($modelTlsRender.ExitCode -ne 0) {
    Write-Check -Name "model-tls-render" -Ok $false -Detail "helm template failed"
    $issues += "model-tls-render"
} else {
    $modelTlsYaml = $modelTlsRender.Output
    $hasHttpsProbe = $modelTlsYaml -match "scheme:\s*HTTPS"
    Write-Check -Name "model-tls-probe-scheme" -Ok $hasHttpsProbe -Detail $(if ($hasHttpsProbe) { "https" } else { "missing" })
    if (-not $hasHttpsProbe) {
        $issues += "model-tls-probe-scheme"
    }

    $hasTlsVolume = $modelTlsYaml -match "secretName:\s*model-service-tls"
    Write-Check -Name "model-tls-secret-mount" -Ok $hasTlsVolume -Detail $(if ($hasTlsVolume) { "mounted" } else { "missing" })
    if (-not $hasTlsVolume) {
        $issues += "model-tls-secret-mount"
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
