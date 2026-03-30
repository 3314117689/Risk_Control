param(
    [string]$JobName = "pyflink-risk-scoring-k8s",
    [string]$FlinkReleaseName = "fengkong-flink",
    [string]$FlinkNamespace = "fengkong-stream",
    [string]$KafkaReleaseName = "fengkong-kafka",
    [string]$KafkaNamespace = "fengkong-stream",
    [string]$KafkaBootstrapServers = "",
    [string]$ModelUrl = "http://fengkong-model.fengkong.svc.cluster.local:8000/v1/predict",
    [string]$ModelApiKey = "",
    [string]$ModelTlsVerify = "",
    [string]$ModelCaCert = "",
    [string]$RawTopic = "risk.events.raw",
    [string]$ScoredTopic = "risk.events.scored",
    [string]$DlqTopic = "risk.events.dlq",
    [switch]$SkipTopicEnsure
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

if ([string]::IsNullOrWhiteSpace($KafkaBootstrapServers)) {
    $KafkaBootstrapServers = "$KafkaReleaseName.$KafkaNamespace.svc.cluster.local:9092"
}
if ([string]::IsNullOrWhiteSpace($ModelApiKey) -and $env:MODEL_API_KEY) {
    $ModelApiKey = [string]$env:MODEL_API_KEY
}
if ([string]::IsNullOrWhiteSpace($ModelTlsVerify) -and $env:MODEL_TLS_VERIFY) {
    $ModelTlsVerify = [string]$env:MODEL_TLS_VERIFY
}
if ([string]::IsNullOrWhiteSpace($ModelCaCert) -and $env:MODEL_CA_CERT) {
    $ModelCaCert = [string]$env:MODEL_CA_CERT
}

$jobFile = Join-Path $repoRoot ".run\streaming-job-k8s.id"
if (-not (Test-Path (Split-Path $jobFile -Parent))) {
    New-Item -ItemType Directory -Path (Split-Path $jobFile -Parent) | Out-Null
}

function Find-ReadyPodName {
    param(
        [string]$Namespace,
        [string]$LabelSelector
    )

    $json = & $kubectl get pods -n $Namespace -l $LabelSelector -o json
    if ($LASTEXITCODE -ne 0) {
        return $null
    }

    try {
        $items = @(($json | ConvertFrom-Json).items | Sort-Object { $_.metadata.creationTimestamp } -Descending)
        foreach ($item in $items) {
            $deleting = $false
            $deletionProp = $item.metadata.PSObject.Properties["deletionTimestamp"]
            if ($deletionProp -and $deletionProp.Value) {
                $deleting = $true
            }
            if ($deleting) {
                continue
            }
            $conditions = @($item.status.conditions)
            $ready = @($conditions | Where-Object { $_.type -eq "Ready" -and $_.status -eq "True" }).Count -gt 0
            if ($ready) {
                return [string]$item.metadata.name
            }
        }
    } catch {
        return $null
    }

    return $null
}

$jobManagerPod = Find-ReadyPodName -Namespace $FlinkNamespace -LabelSelector "app.kubernetes.io/instance=$FlinkReleaseName,app.kubernetes.io/component=jobmanager"
if (-not $jobManagerPod) {
    throw "No ready Flink jobmanager pod found for release '$FlinkReleaseName' in namespace '$FlinkNamespace'."
}

$overviewRaw = & $kubectl exec -n $FlinkNamespace $jobManagerPod -- curl -s http://127.0.0.1:8081/jobs/overview
if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($overviewRaw)) {
    try {
        $overview = $overviewRaw | ConvertFrom-Json
        $existing = @($overview.jobs | Where-Object { $_.name -eq $JobName -and $_.state -eq "RUNNING" })
        if ($existing.Count -gt 0) {
            $existingId = [string]$existing[0].jid
            Set-Content -Path $jobFile -Value $existingId -Encoding ascii
            Write-Host "Job is already running: $existingId"
            exit 0
        }
    } catch {
        # continue and submit a new job
    }
}

if (-not $SkipTopicEnsure) {
    $kafkaPod = Find-ReadyPodName -Namespace $KafkaNamespace -LabelSelector "app.kubernetes.io/instance=$KafkaReleaseName,app.kubernetes.io/component=kafka"
    if (-not $kafkaPod) {
        throw "No ready Kafka pod found for release '$KafkaReleaseName' in namespace '$KafkaNamespace'."
    }

    Write-Host "Ensuring Kafka topics in k8s Kafka..."
    & $kubectl exec -n $KafkaNamespace $kafkaPod -- /opt/kafka/bin/kafka-topics.sh --bootstrap-server $KafkaBootstrapServers --create --if-not-exists --topic $RawTopic --partitions 3 --replication-factor 1 | Out-Null
    & $kubectl exec -n $KafkaNamespace $kafkaPod -- /opt/kafka/bin/kafka-topics.sh --bootstrap-server $KafkaBootstrapServers --create --if-not-exists --topic $ScoredTopic --partitions 3 --replication-factor 1 | Out-Null
    & $kubectl exec -n $KafkaNamespace $kafkaPod -- /opt/kafka/bin/kafka-topics.sh --bootstrap-server $KafkaBootstrapServers --create --if-not-exists --topic $DlqTopic --partitions 3 --replication-factor 1 | Out-Null
}

$localJobFile = "streaming/pyflink_job.py"
$localJobFileAbs = Join-Path $repoRoot "streaming\pyflink_job.py"
if (-not (Test-Path $localJobFileAbs)) {
    throw "Job file not found: $localJobFileAbs"
}

Write-Host "Copying job file to jobmanager pod..."
$podDest = "{0}/{1}:{2}" -f $FlinkNamespace, $jobManagerPod, "/tmp/pyflink_job.py"
& $kubectl cp $localJobFile $podDest
if ($LASTEXITCODE -ne 0) {
    throw "Failed to copy pyflink job file to pod."
}

$envAssignments = @(
    "BOOTSTRAP_SERVERS=$KafkaBootstrapServers",
    "MODEL_URL=$ModelUrl",
    "FLINK_JOB_NAME=$JobName",
    "RAW_TOPIC=$RawTopic",
    "SCORED_TOPIC=$ScoredTopic",
    "DLQ_TOPIC=$DlqTopic"
)
if (-not [string]::IsNullOrWhiteSpace($ModelApiKey)) {
    $envAssignments += "MODEL_API_KEY=$ModelApiKey"
}
if (-not [string]::IsNullOrWhiteSpace($ModelTlsVerify)) {
    $envAssignments += "MODEL_TLS_VERIFY=$ModelTlsVerify"
}
if (-not [string]::IsNullOrWhiteSpace($ModelCaCert)) {
    $envAssignments += "MODEL_CA_CERT=$ModelCaCert"
}

$submitArgs = @("exec", "-n", $FlinkNamespace, $jobManagerPod, "--", "env") + $envAssignments + @(
    "flink",
    "run",
    "-d",
    "-py",
    "/tmp/pyflink_job.py",
    "-pyclientexec",
    "python3",
    "-pyexec",
    "python3"
)
Write-Host "Submitting k8s PyFlink job..."
$submitOutput = & $kubectl @submitArgs
if ($LASTEXITCODE -ne 0) {
    throw "Failed to submit k8s PyFlink job."
}

$submitText = $submitOutput -join "`n"
$match = [regex]::Match($submitText, "Job has been submitted with JobID ([a-fA-F0-9]+)")
if (-not $match.Success) {
    Write-Host $submitText
    throw "Job submitted but JobID was not found in output."
}

$jobId = $match.Groups[1].Value.ToLower()
Set-Content -Path $jobFile -Value $jobId -Encoding ascii

Write-Host "Submitted k8s job: $jobId"
Write-Host "Saved job id: $jobFile"
