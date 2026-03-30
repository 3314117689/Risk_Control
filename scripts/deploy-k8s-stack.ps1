param(
    [string]$ModelReleaseName = "fengkong-model",
    [string]$ModelNamespace = "fengkong",
    [string]$ModelImageRepository = "fengkong/model-service",
    [string]$ModelImageTag = "dev",
    [string]$ModelSecretName = "",
    [string]$ModelApiKey = "",
    [switch]$ModelTlsEnabled,
    [string]$ModelTlsSecretName = "",
    [string]$ModelTlsVerify = "",

    [string]$KafkaReleaseName = "fengkong-kafka",
    [string]$KafkaNamespace = "fengkong-stream",
    [string]$KafkaImageRepository = "apache/kafka",
    [string]$KafkaImageTag = "3.8.0",

    [string]$FlinkReleaseName = "fengkong-flink",
    [string]$FlinkNamespace = "fengkong-stream",
    [string]$FlinkImageRepository = "fengkong/flink-py",
    [string]$FlinkImageTag = "1.17.2",

    [string]$ObservabilityReleaseName = "fengkong-observability",
    [string]$ObservabilityNamespace = "fengkong-monitoring",
    [string]$ObservabilityImageRepository = "prom/prometheus",
    [string]$ObservabilityImageTag = "v2.54.1",

    [string]$StreamingJobName = "pyflink-risk-scoring-k8s",
    [switch]$WithObservability,
    [switch]$EnableNetworkPolicy,
    [switch]$SkipStartStreamingJob,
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
$kubectl = Resolve-Tool -Command "kubectl" -Fallbacks @("D:\tools\bin\kubectl.exe", "C:\Program Files\Docker\Docker\resources\bin\kubectl.exe")

if (-not $helm) { throw "helm not found." }
if (-not $kubectl) { throw "kubectl not found." }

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

function Invoke-HelmUpgrade {
    param(
        [string]$ReleaseName,
        [string]$Namespace,
        [string]$ChartPath,
        [string[]]$SetValues
    )

    if (-not (Test-Path $ChartPath)) {
        throw "Helm chart not found: $ChartPath"
    }

    $args = @(
        "upgrade", "--install", $ReleaseName, $ChartPath,
        "--namespace", $Namespace,
        "--create-namespace",
        "--wait",
        "--atomic",
        "--timeout", ("{0}s" -f $TimeoutSeconds)
    )
    foreach ($setValue in $SetValues) {
        $args += @("--set", $setValue)
    }

    $resp = Invoke-External -Command { & $helm @args }
    if ($resp.ExitCode -ne 0) {
        throw ("helm upgrade failed for " + $ReleaseName + ":" + [Environment]::NewLine + $resp.Output)
    }
}

function Test-ReadyPodByInstance {
    param(
        [string]$Namespace,
        [string]$Instance
    )

    $resp = Invoke-External -Command { & $kubectl get pods -n $Namespace -l ("app.kubernetes.io/instance=" + $Instance) -o json }
    if ($resp.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($resp.Output)) {
        return $false
    }

    try {
        $items = @(($resp.Output | ConvertFrom-Json).items)
        foreach ($item in $items) {
            $conditions = @($item.status.conditions)
            $ready = @($conditions | Where-Object { $_.type -eq "Ready" -and $_.status -eq "True" }).Count -gt 0
            if ($ready) {
                return $true
            }
        }
    } catch {
        return $false
    }

    return $false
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

$kafkaChart = Join-Path $repoRoot "deploy\helm\fengkong-kafka"
$modelChart = Join-Path $repoRoot "deploy\helm\fengkong-model"
$flinkChart = Join-Path $repoRoot "deploy\helm\fengkong-flink"
$obsChart = Join-Path $repoRoot "deploy\helm\fengkong-observability"

Write-Host "Deploying Kafka..."
 $kafkaSetValues = @(
    "image.repository=$KafkaImageRepository",
    "image.tag=$KafkaImageTag",
    "image.pullPolicy=IfNotPresent"
)
if ($EnableNetworkPolicy) {
    $kafkaSetValues += "networkPolicy.enabled=true"
}
Invoke-HelmUpgrade -ReleaseName $KafkaReleaseName -Namespace $KafkaNamespace -ChartPath $kafkaChart -SetValues $kafkaSetValues

Write-Host "Deploying model-service..."
$modelSetValues = @(
    "image.repository=$ModelImageRepository",
    "image.tag=$ModelImageTag",
    "image.pullPolicy=IfNotPresent"
)
if (-not [string]::IsNullOrWhiteSpace($ModelSecretName)) {
    $modelSetValues += "secretEnv.enabled=true"
    $modelSetValues += "secretEnv.create=false"
    $modelSetValues += "secretEnv.name=$ModelSecretName"
}
if ($ModelTlsEnabled) {
    $modelSetValues += "tls.enabled=true"
    $modelSetValues += "tls.secretName=$ModelTlsSecretName"
    if ([string]::IsNullOrWhiteSpace($ModelTlsVerify)) {
        $ModelTlsVerify = "false"
    }
}
if ((-not [string]::IsNullOrWhiteSpace($ModelApiKey)) -and [string]::IsNullOrWhiteSpace($ModelSecretName)) {
    Write-Warning "ModelApiKey is set but ModelSecretName is empty; model-service may still run without auth."
}
if ($ModelTlsEnabled -and [string]::IsNullOrWhiteSpace($ModelTlsSecretName)) {
    throw "ModelTlsSecretName is required when ModelTlsEnabled is set."
}
if ($EnableNetworkPolicy) {
    $modelSetValues += "networkPolicy.enabled=true"
    $modelSetValues += "networkPolicy.allowedIngressNamespaces[0]=$FlinkNamespace"
}
Invoke-HelmUpgrade -ReleaseName $ModelReleaseName -Namespace $ModelNamespace -ChartPath $modelChart -SetValues $modelSetValues

Write-Host "Deploying Flink..."
$flinkSetValues = @(
    "image.repository=$FlinkImageRepository",
    "image.tag=$FlinkImageTag",
    "image.pullPolicy=IfNotPresent"
)
if ($EnableNetworkPolicy) {
    $flinkSetValues += "networkPolicy.enabled=true"
    if ($WithObservability) {
        $flinkSetValues += "networkPolicy.allowedIngressNamespaces[0]=$ObservabilityNamespace"
    }
}
Invoke-HelmUpgrade -ReleaseName $FlinkReleaseName -Namespace $FlinkNamespace -ChartPath $flinkChart -SetValues $flinkSetValues

if ($WithObservability) {
    $modelTarget = "$ModelReleaseName.$ModelNamespace.svc.cluster.local:8000"
    $jobmanagerTarget = "$FlinkReleaseName-jobmanager.$FlinkNamespace.svc.cluster.local:9249"
    $taskmanagerTarget = "$FlinkReleaseName-taskmanager-metrics.$FlinkNamespace.svc.cluster.local:9249"

    Write-Host "Deploying observability..."
    $obsSetValues = @(
        "image.repository=$ObservabilityImageRepository",
        "image.tag=$ObservabilityImageTag",
        "image.pullPolicy=IfNotPresent",
        "targets.modelService=$modelTarget",
        "targets.flinkJobmanager=$jobmanagerTarget",
        "targets.flinkTaskmanager=$taskmanagerTarget"
    )
    if ($EnableNetworkPolicy) {
        $obsSetValues += "networkPolicy.enabled=true"
    }
    Invoke-HelmUpgrade -ReleaseName $ObservabilityReleaseName -Namespace $ObservabilityNamespace -ChartPath $obsChart -SetValues $obsSetValues
}

if (-not $SkipStartStreamingJob) {
    Write-Host "Ensuring Flink streaming job is running..."
    if ([string]::IsNullOrWhiteSpace($ModelApiKey) -and $env:MODEL_API_KEY) {
        $ModelApiKey = [string]$env:MODEL_API_KEY
    }
    if ((-not [string]::IsNullOrWhiteSpace($ModelSecretName)) -and [string]::IsNullOrWhiteSpace($ModelApiKey)) {
        Write-Warning "ModelSecretName is set but ModelApiKey is empty. Streaming job may degrade with 401 if model auth is enabled."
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
    $modelReady = Test-ReadyPodByInstance -Namespace $ModelNamespace -Instance $ModelReleaseName
    Write-Check -Name "model-pod-ready" -Ok $modelReady -Detail $(if ($modelReady) { "ready" } else { "not ready" })
    if (-not $modelReady) {
        $issues += "model-pod-ready"
    }

    if ($ModelTlsEnabled) {
        $tlsCheckResp = Invoke-External -Command { & (Join-Path $PSScriptRoot "check-model-tls-secret.ps1") -Namespace $ModelNamespace -SecretName $ModelTlsSecretName -WarningDays 30 }
        if (-not [string]::IsNullOrWhiteSpace($tlsCheckResp.Output)) {
            Write-Host $tlsCheckResp.Output
        }
        $tlsOk = ($tlsCheckResp.ExitCode -eq 0) -and ($tlsCheckResp.Output -match "Result:\s+READY")
        if (-not $tlsOk) {
            $issues += "check-model-tls-secret"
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
