param(
    [int]$TimeoutMs = 5000,
    [int]$WaitSeconds = 8,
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

$docker = Resolve-Tool -Command "docker" -Fallbacks @("C:\Program Files\Docker\Docker\resources\bin\docker.exe")
if (-not $docker) { throw "docker not found." }

function Write-Check {
    param([string]$Name, [bool]$Ok, [string]$Detail)
    if ($Ok) {
        Write-Host "[OK] ${Name}: $Detail"
    } else {
        Write-Host "[WARN] ${Name}: $Detail"
    }
}

function Invoke-DockerCapture {
    param([string[]]$CommandArgs)
    $previousAction = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $raw = & $docker @CommandArgs 2>&1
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
    param([string]$Topic)
    $commandArgs = @(
        "compose", "exec", "-T", "kafka",
        "/opt/kafka/bin/kafka-get-offsets.sh",
        "--bootstrap-server", "kafka:9092",
        "--topic", $Topic,
        "--time", "-1"
    )
    $resp = Invoke-DockerCapture -CommandArgs $commandArgs
    if ($resp.ExitCode -ne 0) {
        throw "Failed to query end offsets for topic '$Topic'."
    }

    $offsets = @{}
    foreach ($line in $resp.Lines) {
        if ($line -match "^([^:]+):(\d+):(\d+)$") {
            $partition = [int]$Matches[2]
            $offset = [int64]$Matches[3]
            $offsets[$partition] = $offset
        }
    }
    if ($offsets.Count -eq 0) {
        throw "No offsets parsed for topic '$Topic'."
    }
    return $offsets
}

function Consume-NewMessages {
    param(
        [string]$Topic,
        [hashtable]$StartOffsets,
        [int]$TimeoutMs
    )

    $messageLines = New-Object System.Collections.Generic.List[string]

    foreach ($entry in $StartOffsets.GetEnumerator()) {
        $partition = [int]$entry.Key
        $offset = [int64]$entry.Value

        $commandArgs = @(
            "compose", "exec", "-T", "kafka",
            "/opt/kafka/bin/kafka-console-consumer.sh",
            "--bootstrap-server", "kafka:9092",
            "--topic", $Topic,
            "--partition", "$partition",
            "--offset", "$offset",
            "--max-messages", "100",
            "--timeout-ms", "$TimeoutMs"
        )

        $resp = Invoke-DockerCapture -CommandArgs $commandArgs

        $processedLine = $resp.Lines | Where-Object { $_ -match "^Processed a total of (\d+) messages$" } | Select-Object -Last 1
        $processedCount = -1
        if ($processedLine -and ($processedLine -match "^Processed a total of (\d+) messages$")) {
            $processedCount = [int]$Matches[1]
        }

        $hasConsoleConsumer = @($resp.Lines | Where-Object { $_ -match "ConsoleConsumer" }).Count -gt 0
        $hasTimeoutException = @($resp.Lines | Where-Object { $_ -match "TimeoutException" }).Count -gt 0
        $isExpectedTimeout = $hasConsoleConsumer -and $hasTimeoutException -and $processedCount -ge 0

        if ((-not $isExpectedTimeout) -and ($resp.ExitCode -ne 0)) {
            throw "Failed to consume new messages from topic '$Topic' partition '$partition'."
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

$issues = @()

try {
    $scoredOffsets = Get-EndOffsets -Topic "risk.events.scored"
    $dlqOffsets = Get-EndOffsets -Topic "risk.events.dlq"
    Write-Check -Name "offset-snapshot" -Ok $true -Detail "captured scored/dlq end offsets"
} catch {
    Write-Check -Name "offset-snapshot" -Ok $false -Detail $_.Exception.Message
    $issues += "offset-snapshot"
}

if ($issues.Count -eq 0) {
    $validId = "smoke-valid-" + [guid]::NewGuid().ToString("N")
    $invalidId = "smoke-invalid-" + [guid]::NewGuid().ToString("N")

    $validPayload = @{
        event_id = $validId
        ts = [DateTime]::UtcNow.ToString("o")
        user_id = "smoke-user-valid"
        features = @(0.1, 0.4, 0.7)
        meta = @{ source = "smoke-test" }
    }

    $invalidPayload = @{
        event_id = $invalidId
        ts = [DateTime]::UtcNow.ToString("o")
        user_id = "smoke-user-invalid"
        meta = @{ source = "smoke-test" }
    }

    $bulk = @(
        ($validPayload | ConvertTo-Json -Compress),
        ($invalidPayload | ConvertTo-Json -Compress)
    ) -join "`n"

    Write-Host "Sending smoke events ..."
    $producerArgs = @(
        "compose", "exec", "-T", "kafka",
        "/opt/kafka/bin/kafka-console-producer.sh",
        "--bootstrap-server", "kafka:9092",
        "--topic", "risk.events.raw"
    )

    $previousAction = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $bulk | & $docker @producerArgs | Out-Null
        $producerExit = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousAction
    }

    if ($producerExit -eq 0) {
        Write-Check -Name "produce-raw" -Ok $true -Detail ("valid=" + $validId + ", invalid=" + $invalidId)
    } else {
        Write-Check -Name "produce-raw" -Ok $false -Detail "producer failed"
        $issues += "produce-raw"
    }

    if ($issues.Count -eq 0) {
        Start-Sleep -Seconds $WaitSeconds

        try {
            $scoredLines = Consume-NewMessages -Topic "risk.events.scored" -StartOffsets $scoredOffsets -TimeoutMs $TimeoutMs
            $dlqLines = Consume-NewMessages -Topic "risk.events.dlq" -StartOffsets $dlqOffsets -TimeoutMs $TimeoutMs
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
                $ok = (($validScored.degraded -eq $false) -and ($null -ne $validScored.score) -and ($null -ne $validScored.risk_level))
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
if ($Strict) {
    exit 1
}
exit 2
