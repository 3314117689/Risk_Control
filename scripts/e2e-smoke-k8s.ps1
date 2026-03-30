param(
    [int]$TimeoutMs = 5000,
    [int]$WaitSeconds = 8,
    [string]$JobName = "pyflink-risk-scoring-k8s",
    [string]$FlinkReleaseName = "fengkong-flink",
    [string]$FlinkNamespace = "fengkong-stream",
    [string]$KafkaReleaseName = "fengkong-kafka",
    [string]$KafkaNamespace = "fengkong-stream",
    [string]$KafkaBootstrapServers = "",
    [switch]$NoEnsureJob,
    [switch]$Strict
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. "$PSScriptRoot/common.ps1"
Add-DevPath

if ($TimeoutMs -lt 1000) { throw "TimeoutMs must be >= 1000" }
if ($WaitSeconds -lt 1) { throw "WaitSeconds must be >= 1" }

$repoRoot = Split-Path $PSScriptRoot -Parent
Set-Location $repoRoot

$kubectl = Resolve-Tool -Command "kubectl" -Fallbacks @("D:\tools\bin\kubectl.exe", "C:\Program Files\Docker\Docker\resources\bin\kubectl.exe")
if (-not $kubectl) { throw "kubectl not found." }

if ([string]::IsNullOrWhiteSpace($KafkaBootstrapServers)) {
    $KafkaBootstrapServers = "$KafkaReleaseName.$KafkaNamespace.svc.cluster.local:9092"
}

function Write-Check {
    param([string]$Name, [bool]$Ok, [string]$Detail)
    if ($Ok) {
        Write-Host "[OK] ${Name}: $Detail"
    } else {
        Write-Host "[WARN] ${Name}: $Detail"
    }
}

function Find-ReadyPodName {
    param(
        [string]$Namespace,
        [string]$LabelSelector
    )

    $json = & $kubectl get pods -n $Namespace -l $LabelSelector -o json
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($json)) {
        return $null
    }

    try {
        $items = @(($json | ConvertFrom-Json).items | Sort-Object { $_.metadata.creationTimestamp } -Descending)
        foreach ($item in $items) {
            $deleting = $false
            $deletionProp = $item.metadata.PSObject.Properties["deletionTimestamp"]
            if ($deletionProp -and $deletionProp.Value) { $deleting = $true }
            if ($deleting) { continue }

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

function Invoke-KafkaCapture {
    param(
        [string]$KafkaPod,
        [string[]]$CommandArgs
    )

    $previousAction = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $raw = & $kubectl exec -n $KafkaNamespace $KafkaPod -- @CommandArgs 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousAction
    }

    $lines = @($raw | ForEach-Object { "$_".TrimEnd() } | Where-Object { $_ -ne "" })
    return [PSCustomObject]@{
        ExitCode = $exitCode
        Lines = $lines
    }
}

function Get-EndOffsets {
    param(
        [string]$KafkaPod,
        [string]$Topic
    )

    $lastError = "Failed to query end offsets for topic '$Topic'."
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        $resp = Invoke-KafkaCapture -KafkaPod $KafkaPod -CommandArgs @(
            "/opt/kafka/bin/kafka-get-offsets.sh",
            "--bootstrap-server", $KafkaBootstrapServers,
            "--topic", $Topic,
            "--time", "-1"
        )

        $offsets = @{}
        if ($resp.ExitCode -eq 0) {
            foreach ($line in $resp.Lines) {
                if ($line -match "^([^:]+):(\d+):(\d+)$") {
                    $offsets[[int]$Matches[2]] = [int64]$Matches[3]
                }
            }
        } else {
            $lastError = "Failed to query end offsets for topic '$Topic'."
        }

        if ($offsets.Count -gt 0) {
            return $offsets
        }

        if ($attempt -lt 4) {
            Start-Sleep -Seconds 2
        }
    }

    throw $lastError
}

function Consume-NewMessages {
    param(
        [string]$KafkaPod,
        [string]$Topic,
        [hashtable]$StartOffsets,
        [int]$TimeoutMs
    )

    $messageLines = New-Object System.Collections.Generic.List[string]

    foreach ($entry in $StartOffsets.GetEnumerator()) {
        $partition = [int]$entry.Key
        $offset = [int64]$entry.Value
        $resp = Invoke-KafkaCapture -KafkaPod $KafkaPod -CommandArgs @(
            "/opt/kafka/bin/kafka-console-consumer.sh",
            "--bootstrap-server", $KafkaBootstrapServers,
            "--topic", $Topic,
            "--partition", "$partition",
            "--offset", "$offset",
            "--max-messages", "100",
            "--timeout-ms", "$TimeoutMs"
        )

        $processedLine = $resp.Lines | Where-Object { $_ -match "^Processed a total of (\d+) messages$" } | Select-Object -Last 1
        $processedCount = -1
        if ($processedLine -and ($processedLine -match "^Processed a total of (\d+) messages$")) {
            $processedCount = [int]$Matches[1]
        }

        $hasConsoleConsumer = @($resp.Lines | Where-Object { $_ -match "ConsoleConsumer" }).Count -gt 0
        $hasTimeoutException = @($resp.Lines | Where-Object { $_ -match "TimeoutException" }).Count -gt 0
        $isExpectedTimeout = $hasConsoleConsumer -and $hasTimeoutException -and $processedCount -ge 0

        if ((-not $isExpectedTimeout) -and ($resp.ExitCode -ne 0)) {
            throw "Failed to consume topic '$Topic' partition '$partition'."
        }

        foreach ($line in $resp.Lines) {
            if ($line -match "^Processed a total of (\d+) messages$") { continue }
            if ($line -match "ConsoleConsumer") { continue }
            if ($line -match "TimeoutException") { continue }
            if ($line -match "^\[.*\]\s+ERROR\s+Error processing message, terminating consumer process:") { continue }
            $messageLines.Add($line)
        }
    }

    return @($messageLines)
}

$startJobScript = Join-Path $PSScriptRoot "start-streaming-job-k8s.ps1"

function Test-FlinkJobRunning {
    param(
        [string]$PodName
    )

    $overviewRaw = & $kubectl exec -n $FlinkNamespace $PodName -- curl -s http://127.0.0.1:8081/jobs/overview
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($overviewRaw)) {
        return $false
    }

    try {
        $overview = $overviewRaw | ConvertFrom-Json
        $running = @($overview.jobs | Where-Object { $_.name -eq $JobName -and $_.state -eq "RUNNING" })
        return ($running.Count -gt 0)
    } catch {
        return $false
    }
}

$issues = @()

$jobManagerPod = Find-ReadyPodName -Namespace $FlinkNamespace -LabelSelector "app.kubernetes.io/instance=$FlinkReleaseName,app.kubernetes.io/component=jobmanager"
if (-not $jobManagerPod) {
    Write-Check -Name "flink-jobmanager" -Ok $false -Detail "not ready"
    $issues += "flink-jobmanager"
}

$kafkaPod = Find-ReadyPodName -Namespace $KafkaNamespace -LabelSelector "app.kubernetes.io/instance=$KafkaReleaseName,app.kubernetes.io/component=kafka"
if (-not $kafkaPod) {
    Write-Check -Name "kafka-pod" -Ok $false -Detail "not ready"
    $issues += "kafka-pod"
}

if ($issues.Count -eq 0) {
    $jobRunning = Test-FlinkJobRunning -PodName $jobManagerPod
    if ((-not $jobRunning) -and (-not $NoEnsureJob)) {
        if (-not (Test-Path $startJobScript)) {
            Write-Check -Name "flink-job-autostart" -Ok $false -Detail "script missing: $startJobScript"
        } else {
            Write-Host "Flink job not running, auto-starting..."
            $previousAction = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            try {
                & $startJobScript `
                    -JobName $JobName `
                    -FlinkReleaseName $FlinkReleaseName `
                    -FlinkNamespace $FlinkNamespace `
                    -KafkaReleaseName $KafkaReleaseName `
                    -KafkaNamespace $KafkaNamespace `
                    -KafkaBootstrapServers $KafkaBootstrapServers
                $startCode = $LASTEXITCODE
            } finally {
                $ErrorActionPreference = $previousAction
            }

            if ($startCode -ne 0) {
                Write-Check -Name "flink-job-autostart" -Ok $false -Detail "start-streaming-job-k8s failed"
            } else {
                Start-Sleep -Seconds 4
                $jobRunning = Test-FlinkJobRunning -PodName $jobManagerPod
                Write-Check -Name "flink-job-autostart" -Ok $jobRunning -Detail $(if ($jobRunning) { "started" } else { "still not running" })
            }
        }
    }

    Write-Check -Name "flink-job" -Ok $jobRunning -Detail $(if ($jobRunning) { "running" } else { "not running" })
    if (-not $jobRunning) {
        $issues += "flink-job"
    }
}

if ($issues.Count -eq 0) {
    foreach ($topic in @("risk.events.raw", "risk.events.scored", "risk.events.dlq")) {
        $createResp = Invoke-KafkaCapture -KafkaPod $kafkaPod -CommandArgs @(
            "/opt/kafka/bin/kafka-topics.sh",
            "--bootstrap-server", $KafkaBootstrapServers,
            "--create",
            "--if-not-exists",
            "--topic", $topic,
            "--partitions", "3",
            "--replication-factor", "1"
        )
        if ($createResp.ExitCode -ne 0) {
            Write-Check -Name "ensure-topic-$topic" -Ok $false -Detail "failed"
            $issues += "ensure-topic"
            break
        }
    }
}

if ($issues.Count -eq 0) {
    try {
        $scoredOffsets = Get-EndOffsets -KafkaPod $kafkaPod -Topic "risk.events.scored"
        $dlqOffsets = Get-EndOffsets -KafkaPod $kafkaPod -Topic "risk.events.dlq"
        Write-Check -Name "offset-snapshot" -Ok $true -Detail "captured scored/dlq offsets"
    } catch {
        Write-Check -Name "offset-snapshot" -Ok $false -Detail $_.Exception.Message
        $issues += "offset-snapshot"
    }
}

if ($issues.Count -eq 0) {
    $validId = "smoke-k8s-valid-" + [guid]::NewGuid().ToString("N")
    $invalidId = "smoke-k8s-invalid-" + [guid]::NewGuid().ToString("N")

    $validPayload = @{
        event_id = $validId
        ts = [DateTime]::UtcNow.ToString("o")
        user_id = "smoke-k8s-valid"
        features = @(0.2, 0.5, 0.8)
        meta = @{ source = "smoke-k8s" }
    }

    $invalidPayload = @{
        event_id = $invalidId
        ts = [DateTime]::UtcNow.ToString("o")
        user_id = "smoke-k8s-invalid"
        meta = @{ source = "smoke-k8s" }
    }

    $bulk = @(
        ($validPayload | ConvertTo-Json -Compress),
        ($invalidPayload | ConvertTo-Json -Compress)
    ) -join "`n"

    Write-Host "Sending smoke events to k8s Kafka..."
    $previousAction = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $bulk | & $kubectl exec -n $KafkaNamespace -i $kafkaPod -- /opt/kafka/bin/kafka-console-producer.sh --bootstrap-server $KafkaBootstrapServers --topic risk.events.raw | Out-Null
        $produceCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousAction
    }

    if ($produceCode -ne 0) {
        Write-Check -Name "produce-raw" -Ok $false -Detail "producer failed"
        $issues += "produce-raw"
    } else {
        Write-Check -Name "produce-raw" -Ok $true -Detail ("valid=" + $validId + ", invalid=" + $invalidId)
    }

    if ($issues.Count -eq 0) {
        Start-Sleep -Seconds $WaitSeconds

        try {
            $scoredLines = Consume-NewMessages -KafkaPod $kafkaPod -Topic "risk.events.scored" -StartOffsets $scoredOffsets -TimeoutMs $TimeoutMs
            $dlqLines = Consume-NewMessages -KafkaPod $kafkaPod -Topic "risk.events.dlq" -StartOffsets $dlqOffsets -TimeoutMs $TimeoutMs
        } catch {
            Write-Check -Name "consume-topics" -Ok $false -Detail $_.Exception.Message
            $issues += "consume-topics"
            $scoredLines = @()
            $dlqLines = @()
        }

        if ($issues.Count -eq 0) {
            $scoredEvents = @()
            foreach ($line in $scoredLines) {
                try { $scoredEvents += ($line | ConvertFrom-Json) } catch { }
            }

            $dlqEvents = @()
            foreach ($line in $dlqLines) {
                try { $dlqEvents += ($line | ConvertFrom-Json) } catch { }
            }

            $validScored = @($scoredEvents | Where-Object { $_.event_id -eq $validId }) | Select-Object -First 1
            $invalidScored = @($scoredEvents | Where-Object { $_.event_id -eq $invalidId }) | Select-Object -First 1
            $invalidDlq = @($dlqEvents | Where-Object { $_.event_id -eq $invalidId }) | Select-Object -First 1

            if ($validScored) {
                $ok = (($validScored.degraded -eq $false) -and ($null -ne $validScored.score))
                Write-Check -Name "scored-valid" -Ok $ok -Detail ("degraded=" + $validScored.degraded + ", score=" + $validScored.score)
                if (-not $ok) { $issues += "scored-valid" }
            } else {
                Write-Check -Name "scored-valid" -Ok $false -Detail "missing"
                $issues += "scored-valid"
            }

            if ($invalidScored) {
                $reason = [string]$invalidScored.error_reason
                $ok = (($invalidScored.degraded -eq $true) -and ($reason -like "schema_invalid:*"))
                Write-Check -Name "scored-invalid" -Ok $ok -Detail ("degraded=" + $invalidScored.degraded + ", reason=" + $reason)
                if (-not $ok) { $issues += "scored-invalid" }
            } else {
                Write-Check -Name "scored-invalid" -Ok $false -Detail "missing"
                $issues += "scored-invalid"
            }

            if ($invalidDlq) {
                $reason = [string]$invalidDlq.error_reason
                $ok = ($reason -like "schema_invalid:*")
                Write-Check -Name "dlq-invalid" -Ok $ok -Detail ("reason=" + $reason)
                if (-not $ok) { $issues += "dlq-invalid" }
            } else {
                Write-Check -Name "dlq-invalid" -Ok $false -Detail "missing"
                $issues += "dlq-invalid"
            }
        }
    }
}

if ($issues.Count -eq 0) {
    Write-Host "Result: READY"
    exit 0
}

Write-Host ("Result: PARTIAL (" + ($issues -join ",") + ")")
if ($Strict) { exit 1 }
exit 2
