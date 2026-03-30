param(
    [switch]$SkipPowerShellParse,
    [switch]$SkipSchemaTests,
    [switch]$SkipHelmLint,
    [switch]$SkipSecurityBaselineCheck
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. "$PSScriptRoot/common.ps1"
Add-DevPath

$repoRoot = Split-Path $PSScriptRoot -Parent
Set-Location $repoRoot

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

if (-not $SkipPowerShellParse) {
    $psFiles = @(Get-ChildItem -Path (Join-Path $repoRoot "scripts") -Filter "*.ps1" -File -Recurse)
    $parseErrors = New-Object System.Collections.Generic.List[string]
    foreach ($file in $psFiles) {
        try {
            [void][scriptblock]::Create((Get-Content $file.FullName -Raw))
        } catch {
            $parseErrors.Add($file.FullName)
        }
    }

    $ok = ($parseErrors.Count -eq 0)
    Write-Check -Name "powershell-parse" -Ok $ok -Detail ("checked " + $psFiles.Count + " files")
    if (-not $ok) {
        foreach ($path in $parseErrors) {
            Write-Host ("  parse error: " + $path)
        }
        $issues += "powershell-parse"
    }
}

if (-not $SkipSchemaTests) {
    $pythonCandidates = @(
        (Join-Path $repoRoot ".venv\Scripts\python.exe"),
        (Join-Path $repoRoot ".venv\bin\python")
    )
    $python = $null
    foreach ($candidate in $pythonCandidates) {
        if ($candidate -and (Test-Path $candidate)) {
            $python = $candidate
            break
        }
    }
    if (-not $python) {
        $python = Resolve-Tool -Command "python" -Fallbacks @()
    }

    if (-not $python) {
        Write-Check -Name "schema-contract-tests" -Ok $false -Detail "python not found"
        $issues += "schema-contract-tests"
    } else {
        $depCheck = Invoke-External -Command { & $python -c "import jsonschema, referencing" }
        if ($depCheck.ExitCode -ne 0) {
            Write-Host "Installing schema test dependency: jsonschema"
            $pipInstall = Invoke-External -Command { & $python -m pip install jsonschema }
            if ($pipInstall.ExitCode -ne 0) {
                Write-Check -Name "schema-contract-tests" -Ok $false -Detail "failed to install jsonschema"
                if (-not [string]::IsNullOrWhiteSpace($pipInstall.Output)) {
                    Write-Host $pipInstall.Output
                }
                $issues += "schema-contract-tests"
                $python = $null
            }
        }
    }

    if ($python) {
        $resp = Invoke-External -Command { & $python (Join-Path $repoRoot "scripts\contract-tests.py") }
        $ok = ($resp.ExitCode -eq 0) -and ($resp.Output -match "Result:\s+READY")
        Write-Check -Name "schema-contract-tests" -Ok $ok -Detail $(if ($ok) { "passed" } else { "failed" })
        if (-not $ok) {
            if (-not [string]::IsNullOrWhiteSpace($resp.Output)) {
                Write-Host $resp.Output
            }
            $issues += "schema-contract-tests"
        }
    }
}

if (-not $SkipHelmLint) {
    $helm = Resolve-Tool -Command "helm" -Fallbacks @("D:\tools\bin\helm.exe")
    if (-not $helm) {
        Write-Check -Name "helm-lint" -Ok $false -Detail "helm not found"
        $issues += "helm-lint"
    } else {
        $charts = @(
            "deploy/helm/fengkong-model",
            "deploy/helm/fengkong-kafka",
            "deploy/helm/fengkong-flink",
            "deploy/helm/fengkong-observability"
        )

        $lintFailed = New-Object System.Collections.Generic.List[string]
        foreach ($chart in $charts) {
            $lint = Invoke-External -Command { & $helm lint $chart }
            if ($lint.ExitCode -ne 0) {
                $lintFailed.Add($chart)
                if (-not [string]::IsNullOrWhiteSpace($lint.Output)) {
                    Write-Host $lint.Output
                }
            }
        }

        $ok = ($lintFailed.Count -eq 0)
        Write-Check -Name "helm-lint" -Ok $ok -Detail ("checked " + $charts.Count + " charts")
        if (-not $ok) {
            foreach ($chart in $lintFailed) {
                Write-Host ("  lint failed: " + $chart)
            }
            $issues += "helm-lint"
        }
    }
}

if (-not $SkipSecurityBaselineCheck) {
    $psExe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    if (-not (Test-Path $psExe)) {
        $psExe = "powershell"
    }
    & $psExe -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "check-security-baseline.ps1")
    $ok = ($LASTEXITCODE -eq 0)
    Write-Check -Name "security-baseline-check" -Ok $ok -Detail $(if ($ok) { "passed" } else { "failed" })
    if (-not $ok) {
        $issues += "security-baseline-check"
    }
}

if ($issues.Count -eq 0) {
    Write-Host "Result: READY"
    exit 0
}

Write-Host ("Result: PARTIAL (" + ($issues -join ",") + ")")
exit 1
