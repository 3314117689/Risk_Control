param(
    [string]$OutDir = ".run",
    [int]$Tail = 20,
    [switch]$RequireK8s,
    [switch]$RunKafkaK8sCheck,
    [switch]$RequireKafkaK8s,
    [switch]$RunFlinkK8sCheck,
    [switch]$RequireFlinkK8s,
    [switch]$RunObservabilityK8sCheck,
    [switch]$RequireObservabilityK8s,
    [switch]$RunSecurityBaselineCheck,
    [switch]$RequireSecurityBaseline,
    [switch]$RunSmoke,
    [switch]$RequireSmoke,
    [switch]$RunK8sSmoke,
    [switch]$RequireK8sSmoke,
    [switch]$Strict
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. "$PSScriptRoot/common.ps1"
Add-DevPath

if ($Tail -lt 1) {
    throw "Tail must be >= 1"
}

$repoRoot = Split-Path $PSScriptRoot -Parent
Set-Location $repoRoot

function Resolve-PowerShellExe {
    $candidates = @(
        "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    )

    $pwsh = Get-Command pwsh -ErrorAction SilentlyContinue
    if ($pwsh) {
        $candidates += $pwsh.Source
    }

    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path $candidate)) {
            return $candidate
        }
    }

    return $null
}

function Invoke-PowerShellScriptCapture {
    param(
        [Parameter(Mandatory = $true)][string]$ScriptRelativePath,
        [string[]]$Arguments = @()
    )

    $scriptPath = Join-Path $repoRoot $ScriptRelativePath
    if (-not (Test-Path $scriptPath)) {
        return [PSCustomObject]@{
            ExitCode = 127
            Output = "Script not found: $ScriptRelativePath"
        }
    }

    $args = @("-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $scriptPath) + $Arguments

    $previousAction = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $raw = & $powerShellExe @args 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousAction
    }

    $lines = @($raw | ForEach-Object { "$_".TrimEnd() })
    return [PSCustomObject]@{
        ExitCode = $exitCode
        Output = (($lines -join "`n").Trim())
    }
}

function Invoke-CommandCapture {
    param([scriptblock]$Command)

    $previousAction = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $raw = & $Command 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousAction
    }

    $lines = @($raw | ForEach-Object { "$_".TrimEnd() })
    return [PSCustomObject]@{
        ExitCode = $exitCode
        Output = (($lines -join "`n").Trim())
    }
}

function Append-CodeSection {
    param(
        [Parameter(Mandatory = $true)][System.Text.StringBuilder]$Builder,
        [Parameter(Mandatory = $true)][string]$Title,
        [Parameter(Mandatory = $true)][string]$Body
    )

    [void]$Builder.AppendLine("## $Title")
    [void]$Builder.AppendLine('```text')
    if ([string]::IsNullOrWhiteSpace($Body)) {
        [void]$Builder.AppendLine("<empty>")
    } else {
        [void]$Builder.AppendLine($Body)
    }
    [void]$Builder.AppendLine('```')
    [void]$Builder.AppendLine("")
}

$powerShellExe = Resolve-PowerShellExe
if (-not $powerShellExe) {
    throw "No PowerShell executable found."
}

$docker = Resolve-Tool -Command "docker" -Fallbacks @("C:\Program Files\Docker\Docker\resources\bin\docker.exe")

$resolvedOutDir = $OutDir
if (-not [System.IO.Path]::IsPathRooted($resolvedOutDir)) {
    $resolvedOutDir = Join-Path $repoRoot $resolvedOutDir
}
if (-not (Test-Path $resolvedOutDir)) {
    New-Item -ItemType Directory -Path $resolvedOutDir -Force | Out-Null
}

$timestamp = Get-Date -Format "yyyyMMdd-HHmmss"
$reportMdPath = Join-Path $resolvedOutDir ("acceptance-report-" + $timestamp + ".md")
$reportJsonPath = Join-Path $resolvedOutDir ("acceptance-report-" + $timestamp + ".json")

$criticalFailures = New-Object System.Collections.Generic.List[string]

$envCheck = Invoke-PowerShellScriptCapture -ScriptRelativePath "scripts/env-check.ps1"
$envReady = ($envCheck.ExitCode -eq 0) -and ($envCheck.Output -match "Result:\s+READY")
if (-not $envReady) {
    $criticalFailures.Add("env-check not READY")
}

$healthCheck = Invoke-PowerShellScriptCapture -ScriptRelativePath "scripts/check-streaming-health.ps1"
$healthReady = ($healthCheck.ExitCode -eq 0) -and ($healthCheck.Output -match "Result:\s+READY")
if (-not $healthReady) {
    $isTransient = ($healthCheck.Output -match "The operation has timed out") -or ($healthCheck.Output -match "Result:\s+PARTIAL \(flink-job\)")
    if ($isTransient) {
        Start-Sleep -Seconds 3
        $healthCheck = Invoke-PowerShellScriptCapture -ScriptRelativePath "scripts/check-streaming-health.ps1"
    }
}

$healthReady = ($healthCheck.ExitCode -eq 0) -and ($healthCheck.Output -match "Result:\s+READY")
if (-not $healthReady) {
    $criticalFailures.Add("check-streaming-health not READY")
}

$composePs = [PSCustomObject]@{
    ExitCode = 127
    Output = "docker not found"
}
if ($docker) {
    $composePs = Invoke-CommandCapture -Command { & $docker compose ps }
} else {
    $criticalFailures.Add("docker not found")
}
if ($composePs.ExitCode -ne 0) {
    $criticalFailures.Add("docker compose ps failed")
}

$flinkJobsOutput = ""
$flinkJobsCount = 0
$flinkRunningCount = 0
try {
    $flinkJobs = Invoke-RestMethod -Uri "http://localhost:8081/jobs/overview" -TimeoutSec 5
    $jobs = @($flinkJobs.jobs)
    $flinkJobsCount = $jobs.Count
    $flinkRunningCount = @($jobs | Where-Object { $_.state -eq "RUNNING" }).Count
    if ($jobs.Count -eq 0) {
        $flinkJobsOutput = "No jobs returned by Flink."
        $criticalFailures.Add("flink jobs empty")
    } else {
        $flinkJobsOutput = ($jobs | Select-Object jid, name, state, start-time, end-time | Format-Table -AutoSize | Out-String).Trim()
    }
} catch {
    $flinkJobsOutput = $_.Exception.Message
    $criticalFailures.Add("flink jobs API failed")
}

$requiredTargets = @("flink-jobmanager", "flink-taskmanager", "model-service", "alertmanager")
$promTargetsOutput = ""
$promTargetsUp = @{}
$promTargetsMissing = @()
$promTargetsDown = @()
try {
    $targetsResp = Invoke-RestMethod -Uri "http://localhost:9090/api/v1/targets" -TimeoutSec 5
    $activeTargets = @($targetsResp.data.activeTargets)
    $targetRows = @()
    foreach ($name in $requiredTargets) {
        $matched = @($activeTargets | Where-Object { $_.scrapePool -eq $name })
        if ($matched.Count -eq 0) {
            $promTargetsUp[$name] = $false
            $promTargetsMissing += $name
            $targetRows += [PSCustomObject]@{
                job = $name
                status = "missing"
                endpoint = ""
            }
            continue
        }

        $upCount = @($matched | Where-Object { $_.health -eq "up" }).Count
        $allUp = $upCount -gt 0
        $promTargetsUp[$name] = $allUp
        if (-not $allUp) {
            $promTargetsDown += $name
        }

        $endpoint = [string]$matched[0].discoveredLabels.__address__
        $targetRows += [PSCustomObject]@{
            job = $name
            status = ($(if ($allUp) { "up" } else { "down" }))
            endpoint = $endpoint
        }
    }

    $promTargetsOutput = ($targetRows | Format-Table -AutoSize | Out-String).Trim()
} catch {
    $promTargetsOutput = $_.Exception.Message
    $criticalFailures.Add("prometheus targets API failed")
}

if ($promTargetsMissing.Count -gt 0) {
    $criticalFailures.Add("prometheus required targets missing: " + ($promTargetsMissing -join ","))
}
if ($promTargetsDown.Count -gt 0) {
    $criticalFailures.Add("prometheus required targets not up: " + ($promTargetsDown -join ","))
}

$requiredRules = @(
    "FlinkTaskmanagerDown",
    "ModelServiceDown",
    "DlqSpike",
    "HighDegradedRatio"
)
$promRulesOutput = ""
$missingRules = @()
try {
    $rulesResp = Invoke-RestMethod -Uri "http://localhost:9090/api/v1/rules" -TimeoutSec 5
    $ruleNames = @()
    foreach ($group in $rulesResp.data.groups) {
        foreach ($rule in $group.rules) {
            $ruleNames += [string]$rule.name
        }
    }

    $ruleRows = @()
    foreach ($ruleName in $requiredRules) {
        $exists = $ruleNames -contains $ruleName
        if (-not $exists) {
            $missingRules += $ruleName
        }
        $ruleRows += [PSCustomObject]@{
            rule = $ruleName
            loaded = $(if ($exists) { "yes" } else { "no" })
        }
    }
    $promRulesOutput = ($ruleRows | Format-Table -AutoSize | Out-String).Trim()
} catch {
    $promRulesOutput = $_.Exception.Message
    $criticalFailures.Add("prometheus rules API failed")
}
if ($missingRules.Count -gt 0) {
    $criticalFailures.Add("prometheus required rules missing: " + ($missingRules -join ","))
}

$dlqStats = Invoke-PowerShellScriptCapture -ScriptRelativePath "scripts/dlq-stats.ps1" -Arguments @("-MaxMessages", "200", "-Top", "10")
$replayAudit = Invoke-PowerShellScriptCapture -ScriptRelativePath "scripts/read-replay-audit.ps1" -Arguments @("-Tail", "$Tail")
$alertLog = Invoke-PowerShellScriptCapture -ScriptRelativePath "scripts/read-alert-log.ps1" -Arguments @("-Tail", "$Tail")
$k8sRehearsal = Invoke-PowerShellScriptCapture -ScriptRelativePath "scripts/check-k8s-rehearsal.ps1"
$k8sReady = ($k8sRehearsal.ExitCode -eq 0) -and ($k8sRehearsal.Output -match "Result:\s+READY")
if ($RequireK8s -and (-not $k8sReady)) {
    $criticalFailures.Add("k8s rehearsal not READY")
}

if ($RequireKafkaK8s) {
    $RunKafkaK8sCheck = $true
}

$kafkaK8s = $null
$kafkaK8sReady = $null
if ($RunKafkaK8sCheck) {
    $kafkaK8s = Invoke-PowerShellScriptCapture -ScriptRelativePath "scripts/check-kafka-k8s.ps1"
    $kafkaK8sReady = ($kafkaK8s.ExitCode -eq 0) -and ($kafkaK8s.Output -match "Result:\s+READY")
    if ($RequireKafkaK8s -and (-not $kafkaK8sReady)) {
        $criticalFailures.Add("kafka k8s not READY")
    }
}

if ($RequireFlinkK8s) {
    $RunFlinkK8sCheck = $true
}

$flinkK8s = $null
$flinkK8sReady = $null
if ($RunFlinkK8sCheck) {
    $flinkK8s = Invoke-PowerShellScriptCapture -ScriptRelativePath "scripts/check-flink-k8s.ps1"
    $flinkK8sReady = ($flinkK8s.ExitCode -eq 0) -and ($flinkK8s.Output -match "Result:\s+READY")
    if ($RequireFlinkK8s -and (-not $flinkK8sReady)) {
        $criticalFailures.Add("flink k8s not READY")
    }
}

if ($RequireObservabilityK8s) {
    $RunObservabilityK8sCheck = $true
}

$observabilityK8s = $null
$observabilityK8sReady = $null
if ($RunObservabilityK8sCheck) {
    $observabilityK8s = Invoke-PowerShellScriptCapture -ScriptRelativePath "scripts/check-observability-k8s.ps1"
    $observabilityK8sReady = ($observabilityK8s.ExitCode -eq 0) -and ($observabilityK8s.Output -match "Result:\s+READY")
    if ($RequireObservabilityK8s -and (-not $observabilityK8sReady)) {
        $criticalFailures.Add("observability k8s not READY")
    }
}

if ($RequireSecurityBaseline) {
    $RunSecurityBaselineCheck = $true
}

$securityBaseline = $null
$securityBaselineReady = $null
if ($RunSecurityBaselineCheck) {
    $securityBaseline = Invoke-PowerShellScriptCapture -ScriptRelativePath "scripts/check-security-baseline.ps1"
    $securityBaselineReady = ($securityBaseline.ExitCode -eq 0) -and ($securityBaseline.Output -match "Result:\s+READY")
    if ($RequireSecurityBaseline -and (-not $securityBaselineReady)) {
        $criticalFailures.Add("security baseline not READY")
    }
}

if ($RequireSmoke) {
    $RunSmoke = $true
}

$smoke = $null
$smokeReady = $null
if ($RunSmoke) {
    $smoke = Invoke-PowerShellScriptCapture -ScriptRelativePath "scripts/e2e-smoke.ps1"
    $smokeReady = ($smoke.ExitCode -eq 0) -and ($smoke.Output -match "Result:\s+READY")
    if ($RequireSmoke -and (-not $smokeReady)) {
        $criticalFailures.Add("e2e smoke not READY")
    }
}

if ($RequireK8sSmoke) {
    $RunK8sSmoke = $true
}

$k8sSmoke = $null
$k8sSmokeReady = $null
if ($RunK8sSmoke) {
    $k8sSmoke = Invoke-PowerShellScriptCapture -ScriptRelativePath "scripts/e2e-smoke-k8s.ps1"
    $k8sSmokeReady = ($k8sSmoke.ExitCode -eq 0) -and ($k8sSmoke.Output -match "Result:\s+READY")
    if ($RequireK8sSmoke -and (-not $k8sSmokeReady)) {
        $criticalFailures.Add("e2e k8s smoke not READY")
    }
}

$resultLabel = "READY"
if ($criticalFailures.Count -gt 0) {
    $resultLabel = "PARTIAL"
}

$summary = [ordered]@{
    generated_at = (Get-Date).ToString("s")
    strict = [bool]$Strict
    require_k8s = [bool]$RequireK8s
    run_kafka_k8s_check = [bool]$RunKafkaK8sCheck
    require_kafka_k8s = [bool]$RequireKafkaK8s
    run_flink_k8s_check = [bool]$RunFlinkK8sCheck
    require_flink_k8s = [bool]$RequireFlinkK8s
    run_observability_k8s_check = [bool]$RunObservabilityK8sCheck
    require_observability_k8s = [bool]$RequireObservabilityK8s
    run_security_baseline_check = [bool]$RunSecurityBaselineCheck
    require_security_baseline = [bool]$RequireSecurityBaseline
    run_smoke = [bool]$RunSmoke
    require_smoke = [bool]$RequireSmoke
    run_k8s_smoke = [bool]$RunK8sSmoke
    require_k8s_smoke = [bool]$RequireK8sSmoke
    result = $resultLabel
    env_ready = $envReady
    health_ready = $healthReady
    k8s_rehearsal_ready = $k8sReady
    kafka_k8s_ready = $kafkaK8sReady
    flink_k8s_ready = $flinkK8sReady
    observability_k8s_ready = $observabilityK8sReady
    security_baseline_ready = $securityBaselineReady
    e2e_smoke_ready = $smokeReady
    e2e_k8s_smoke_ready = $k8sSmokeReady
    docker_compose_ok = ($composePs.ExitCode -eq 0)
    flink_jobs = $flinkJobsCount
    flink_jobs_running = $flinkRunningCount
    prometheus_targets_missing = $promTargetsMissing
    prometheus_targets_not_up = $promTargetsDown
    prometheus_rules_missing = $missingRules
    critical_failures = @($criticalFailures)
}

$builder = [System.Text.StringBuilder]::new()
[void]$builder.AppendLine("# Fengkong Acceptance Report")
[void]$builder.AppendLine("")
[void]$builder.AppendLine("- GeneratedAt: $($summary.generated_at)")
[void]$builder.AppendLine("- Result: $resultLabel")
[void]$builder.AppendLine("- StrictMode: $([bool]$Strict)")
[void]$builder.AppendLine("- RequireK8s: $([bool]$RequireK8s)")
[void]$builder.AppendLine("- RunKafkaK8sCheck: $([bool]$RunKafkaK8sCheck)")
[void]$builder.AppendLine("- RequireKafkaK8s: $([bool]$RequireKafkaK8s)")
[void]$builder.AppendLine("- RunFlinkK8sCheck: $([bool]$RunFlinkK8sCheck)")
[void]$builder.AppendLine("- RequireFlinkK8s: $([bool]$RequireFlinkK8s)")
[void]$builder.AppendLine("- RunObservabilityK8sCheck: $([bool]$RunObservabilityK8sCheck)")
[void]$builder.AppendLine("- RequireObservabilityK8s: $([bool]$RequireObservabilityK8s)")
[void]$builder.AppendLine("- RunSecurityBaselineCheck: $([bool]$RunSecurityBaselineCheck)")
[void]$builder.AppendLine("- RequireSecurityBaseline: $([bool]$RequireSecurityBaseline)")
[void]$builder.AppendLine("- RunSmoke: $([bool]$RunSmoke)")
[void]$builder.AppendLine("- RequireSmoke: $([bool]$RequireSmoke)")
[void]$builder.AppendLine("- RunK8sSmoke: $([bool]$RunK8sSmoke)")
[void]$builder.AppendLine("- RequireK8sSmoke: $([bool]$RequireK8sSmoke)")
[void]$builder.AppendLine("- CriticalFailures: $($criticalFailures.Count)")
[void]$builder.AppendLine("")

if ($criticalFailures.Count -gt 0) {
    [void]$builder.AppendLine("## Critical Failures")
    foreach ($failure in $criticalFailures) {
        [void]$builder.AppendLine("- $failure")
    }
    [void]$builder.AppendLine("")
}

Append-CodeSection -Builder $builder -Title "env-check.ps1 (exit=$($envCheck.ExitCode))" -Body $envCheck.Output
Append-CodeSection -Builder $builder -Title "check-streaming-health.ps1 (exit=$($healthCheck.ExitCode))" -Body $healthCheck.Output
Append-CodeSection -Builder $builder -Title "docker compose ps (exit=$($composePs.ExitCode))" -Body $composePs.Output
Append-CodeSection -Builder $builder -Title "Flink Jobs Overview" -Body $flinkJobsOutput
Append-CodeSection -Builder $builder -Title "Prometheus Targets Summary" -Body $promTargetsOutput
Append-CodeSection -Builder $builder -Title "Prometheus Rules Summary" -Body $promRulesOutput
Append-CodeSection -Builder $builder -Title "dlq-stats.ps1 (exit=$($dlqStats.ExitCode))" -Body $dlqStats.Output
Append-CodeSection -Builder $builder -Title "read-replay-audit.ps1 (exit=$($replayAudit.ExitCode))" -Body $replayAudit.Output
Append-CodeSection -Builder $builder -Title "read-alert-log.ps1 (exit=$($alertLog.ExitCode))" -Body $alertLog.Output
Append-CodeSection -Builder $builder -Title "check-k8s-rehearsal.ps1 (exit=$($k8sRehearsal.ExitCode))" -Body $k8sRehearsal.Output
if ($RunKafkaK8sCheck -and $kafkaK8s) {
    Append-CodeSection -Builder $builder -Title "check-kafka-k8s.ps1 (exit=$($kafkaK8s.ExitCode))" -Body $kafkaK8s.Output
}
if ($RunFlinkK8sCheck -and $flinkK8s) {
    Append-CodeSection -Builder $builder -Title "check-flink-k8s.ps1 (exit=$($flinkK8s.ExitCode))" -Body $flinkK8s.Output
}
if ($RunObservabilityK8sCheck -and $observabilityK8s) {
    Append-CodeSection -Builder $builder -Title "check-observability-k8s.ps1 (exit=$($observabilityK8s.ExitCode))" -Body $observabilityK8s.Output
}
if ($RunSecurityBaselineCheck -and $securityBaseline) {
    Append-CodeSection -Builder $builder -Title "check-security-baseline.ps1 (exit=$($securityBaseline.ExitCode))" -Body $securityBaseline.Output
}
if ($RunSmoke -and $smoke) {
    Append-CodeSection -Builder $builder -Title "e2e-smoke.ps1 (exit=$($smoke.ExitCode))" -Body $smoke.Output
}
if ($RunK8sSmoke -and $k8sSmoke) {
    Append-CodeSection -Builder $builder -Title "e2e-smoke-k8s.ps1 (exit=$($k8sSmoke.ExitCode))" -Body $k8sSmoke.Output
}

$summaryJson = $summary | ConvertTo-Json -Depth 8
Set-Content -Path $reportMdPath -Value $builder.ToString() -Encoding UTF8
Set-Content -Path $reportJsonPath -Value $summaryJson -Encoding UTF8

Write-Host "Acceptance report written:"
Write-Host "  $reportMdPath"
Write-Host "  $reportJsonPath"
Write-Host "Result: $resultLabel"

if ($Strict -and $criticalFailures.Count -gt 0) {
    exit 1
}

exit 0
