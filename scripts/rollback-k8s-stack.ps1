param(
    [string]$ModelReleaseName = "fengkong-model",
    [string]$ModelNamespace = "fengkong",
    [int]$ModelRevision = 0,

    [string]$KafkaReleaseName = "fengkong-kafka",
    [string]$KafkaNamespace = "fengkong-stream",
    [int]$KafkaRevision = 0,

    [string]$FlinkReleaseName = "fengkong-flink",
    [string]$FlinkNamespace = "fengkong-stream",
    [int]$FlinkRevision = 0,

    [string]$ObservabilityReleaseName = "fengkong-observability",
    [string]$ObservabilityNamespace = "fengkong-monitoring",
    [int]$ObservabilityRevision = 0,

    [string]$StreamingJobName = "pyflink-risk-scoring-k8s",
    [string]$ModelApiKey = "",
    [switch]$ModelTlsEnabled,
    [string]$ModelTlsSecretName = "",
    [string]$ModelTlsVerify = "",
    [switch]$WithObservability,
    [switch]$EnsureStreamingJob,
    [switch]$SkipChecks,
    [int]$TimeoutSeconds = 300,
    [switch]$Strict
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. "$PSScriptRoot/common.ps1"
Add-DevPath

$repoRoot = Split-Path $PSScriptRoot -Parent
Set-Location $repoRoot

if ($TimeoutSeconds -lt 60) {
    throw "TimeoutSeconds must be >= 60."
}

$helm = Resolve-Tool -Command "helm" -Fallbacks @("D:\tools\bin\helm.exe")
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

function Invoke-HelmRollback {
    param(
        [string]$ReleaseName,
        [string]$Namespace,
        [int]$Revision
    )

    $historyResp = Invoke-External -Command { & $helm history $ReleaseName -n $Namespace -o json }
    if ($historyResp.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($historyResp.Output)) {
        Write-Check -Name ("rollback-" + $ReleaseName) -Ok $false -Detail "release not found"
        $script:issues += ("rollback-" + $ReleaseName)
        return
    }

    $history = @()
    try {
        $history = @($historyResp.Output | ConvertFrom-Json)
    } catch {
        Write-Check -Name ("rollback-" + $ReleaseName) -Ok $false -Detail "failed to parse history"
        $script:issues += ("rollback-" + $ReleaseName)
        return
    }

    if ($Revision -le 0 -and $history.Count -lt 2) {
        Write-Check -Name ("rollback-" + $ReleaseName) -Ok $false -Detail "no previous revision"
        $script:issues += ("rollback-" + $ReleaseName)
        return
    }

    if ($Revision -gt 0) {
        $exists = @($history | Where-Object { [int]$_.revision -eq $Revision }).Count -gt 0
        if (-not $exists) {
            Write-Check -Name ("rollback-" + $ReleaseName) -Ok $false -Detail ("revision " + $Revision + " not found")
            $script:issues += ("rollback-" + $ReleaseName)
            return
        }
    }

    $args = @("rollback", $ReleaseName)
    if ($Revision -gt 0) {
        $args += "$Revision"
    }
    $args += @(
        "--namespace", $Namespace,
        "--wait",
        "--timeout", ("{0}s" -f $TimeoutSeconds)
    )

    $rollbackResp = Invoke-External -Command { & $helm @args }
    $ok = $rollbackResp.ExitCode -eq 0
    Write-Check -Name ("rollback-" + $ReleaseName) -Ok $ok -Detail $(if ($Revision -gt 0) { "to revision $Revision" } else { "to previous revision" })
    if (-not $ok) {
        if (-not [string]::IsNullOrWhiteSpace($rollbackResp.Output)) {
            Write-Host $rollbackResp.Output
        }
        $script:issues += ("rollback-" + $ReleaseName)
    }
}

function Invoke-CheckScript {
    param(
        [string]$ScriptName,
        [string[]]$Arguments,
        [string]$IssueName
    )

    $scriptPath = Join-Path $PSScriptRoot $ScriptName
    $psExe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    if (-not (Test-Path $psExe)) {
        $psExe = "powershell"
    }

    $invokeArgs = @()
    if ($Arguments) {
        $invokeArgs += $Arguments
    }
    if ($Strict) {
        $invokeArgs += "-Strict"
    }

    $psArgs = @("-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $scriptPath) + $invokeArgs
    $resp = Invoke-External -Command { & $psExe @psArgs }
    if (-not [string]::IsNullOrWhiteSpace($resp.Output)) {
        Write-Host $resp.Output
    }

    $ok = ($resp.ExitCode -eq 0) -and ($resp.Output -match "Result:\s+READY")
    if (-not $ok) {
        $script:issues += $IssueName
    }
}

$issues = @()

if ($WithObservability) {
    Invoke-HelmRollback -ReleaseName $ObservabilityReleaseName -Namespace $ObservabilityNamespace -Revision $ObservabilityRevision
}
Invoke-HelmRollback -ReleaseName $FlinkReleaseName -Namespace $FlinkNamespace -Revision $FlinkRevision
Invoke-HelmRollback -ReleaseName $ModelReleaseName -Namespace $ModelNamespace -Revision $ModelRevision
Invoke-HelmRollback -ReleaseName $KafkaReleaseName -Namespace $KafkaNamespace -Revision $KafkaRevision

if ($EnsureStreamingJob) {
    Write-Host "Ensuring Flink streaming job is running after rollback..."
    if ([string]::IsNullOrWhiteSpace($ModelApiKey) -and $env:MODEL_API_KEY) {
        $ModelApiKey = [string]$env:MODEL_API_KEY
    }
    if ([string]::IsNullOrWhiteSpace($ModelTlsVerify) -and $env:MODEL_TLS_VERIFY) {
        $ModelTlsVerify = [string]$env:MODEL_TLS_VERIFY
    }
    if ($ModelTlsEnabled -and [string]::IsNullOrWhiteSpace($ModelTlsVerify)) {
        $ModelTlsVerify = "false"
    }
    if ([string]::IsNullOrWhiteSpace($ModelApiKey)) {
        Write-Warning "ModelApiKey is empty. If model auth is enabled, streaming job may degrade with 401."
    }

    $startResp = Invoke-External -Command {
        $startModelUrl = "http://$ModelReleaseName.$ModelNamespace.svc.cluster.local:8000/v1/predict"
        if ($ModelTlsEnabled) {
            $startModelUrl = "https://$ModelReleaseName.$ModelNamespace.svc.cluster.local:8000/v1/predict"
        }
        & (Join-Path $PSScriptRoot "start-streaming-job-k8s.ps1") `
            -JobName $StreamingJobName `
            -FlinkReleaseName $FlinkReleaseName `
            -FlinkNamespace $FlinkNamespace `
            -KafkaReleaseName $KafkaReleaseName `
            -KafkaNamespace $KafkaNamespace `
            -KafkaBootstrapServers "$KafkaReleaseName.$KafkaNamespace.svc.cluster.local:9092" `
            -ModelUrl $startModelUrl `
            -ModelApiKey $ModelApiKey `
            -ModelTlsVerify $ModelTlsVerify
    }
    if (-not [string]::IsNullOrWhiteSpace($startResp.Output)) {
        Write-Host $startResp.Output
    }
    $startOk = $startResp.ExitCode -eq 0
    Write-Check -Name "start-streaming-job-k8s" -Ok $startOk -Detail $(if ($startOk) { "ok" } else { "failed" })
    if (-not $startOk) {
        $issues += "start-streaming-job-k8s"
    }
}

if (-not $SkipChecks) {
    if ($ModelTlsEnabled) {
        if ([string]::IsNullOrWhiteSpace($ModelTlsSecretName)) {
            Write-Warning "ModelTlsEnabled is set but ModelTlsSecretName is empty. Skipping TLS secret check."
        } else {
            $tlsCheckResp = Invoke-External -Command { & (Join-Path $PSScriptRoot "check-model-tls-secret.ps1") -Namespace $ModelNamespace -SecretName $ModelTlsSecretName -WarningDays 30 }
            if (-not [string]::IsNullOrWhiteSpace($tlsCheckResp.Output)) {
                Write-Host $tlsCheckResp.Output
            }
            $tlsOk = ($tlsCheckResp.ExitCode -eq 0) -and ($tlsCheckResp.Output -match "Result:\s+READY")
            if (-not $tlsOk) {
                $issues += "check-model-tls-secret"
            }
        }
    }

    Invoke-CheckScript -ScriptName "check-kafka-k8s.ps1" -Arguments @("-ReleaseName", $KafkaReleaseName, "-Namespace", $KafkaNamespace) -IssueName "check-kafka-k8s"
    Invoke-CheckScript -ScriptName "check-flink-k8s.ps1" -Arguments @("-ReleaseName", $FlinkReleaseName, "-Namespace", $FlinkNamespace) -IssueName "check-flink-k8s"
    if ($WithObservability) {
        Invoke-CheckScript -ScriptName "check-observability-k8s.ps1" -Arguments @("-ReleaseName", $ObservabilityReleaseName, "-Namespace", $ObservabilityNamespace) -IssueName "check-observability-k8s"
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
