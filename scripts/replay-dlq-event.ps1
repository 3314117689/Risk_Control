param(
    [int]$MaxMessages = 20,
    [switch]$FromBeginning,
    [int]$TimeoutMs = 10000,
    [string]$ReasonRegex = "^model_error:",
    [switch]$IncludeAllReasons,
    [switch]$RepairMissingFeatures,
    [double[]]$DefaultFeatures = @(0.1, 0.1, 0.1),
    [string]$AuditFile = ".run\replay-dlq-audit.ndjson",
    [switch]$NoAudit
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. "$PSScriptRoot/common.ps1"
Add-DevPath

$repoRoot = Split-Path $PSScriptRoot -Parent
Set-Location $repoRoot

$docker = Resolve-Tool -Command "docker" -Fallbacks @("C:\Program Files\Docker\Docker\resources\bin\docker.exe")
if (-not $docker) {
    throw "docker not found."
}

if ($MaxMessages -lt 1) {
    throw "MaxMessages must be >= 1"
}
if ($TimeoutMs -lt 1) {
    throw "TimeoutMs must be >= 1"
}
if ($DefaultFeatures.Count -lt 1) {
    throw "DefaultFeatures must contain at least one value"
}

$auditPath = $AuditFile
if (-not [System.IO.Path]::IsPathRooted($auditPath)) {
    $auditPath = Join-Path $repoRoot $auditPath
}

$consumeArgs = @(
    "compose", "exec", "-T", "kafka",
    "/opt/kafka/bin/kafka-console-consumer.sh",
    "--bootstrap-server", "kafka:9092",
    "--topic", "risk.events.dlq",
    "--max-messages", "$MaxMessages",
    "--timeout-ms", "$TimeoutMs"
)

if ($FromBeginning) {
    $consumeArgs += "--from-beginning"
}

Write-Host "Reading up to $MaxMessages DLQ message(s) for replay ..."
$previousActionPreference = $ErrorActionPreference
$ErrorActionPreference = "Continue"
try {
    $rawOutput = & $docker @consumeArgs 2>&1
    $exitCode = $LASTEXITCODE
} finally {
    $ErrorActionPreference = $previousActionPreference
}

$lines = @($rawOutput | ForEach-Object { "$_".TrimEnd() } | Where-Object { $_ -ne "" })

$processedLine = $lines | Where-Object { $_ -match "^Processed a total of (\d+) messages$" } | Select-Object -Last 1
$processedCount = -1
if ($processedLine -and ($processedLine -match "^Processed a total of (\d+) messages$")) {
    $processedCount = [int]$Matches[1]
}

$hasConsoleConsumer = @($lines | Where-Object { $_ -match "ConsoleConsumer" }).Count -gt 0
$hasTimeoutException = @($lines | Where-Object { $_ -match "TimeoutException" }).Count -gt 0
$isExpectedTimeout = $hasConsoleConsumer -and $hasTimeoutException -and $processedCount -ge 0

$messageLines = @()
if ($isExpectedTimeout) {
    $messageLines = @($lines | Where-Object {
            ($_ -notmatch "ConsoleConsumer") -and
            ($_ -notmatch "TimeoutException") -and
            ($_ -notmatch "^\[.*\]\s+ERROR\s+Error processing message, terminating consumer process:") -and
            ($_ -notmatch "^Processed a total of (\d+) messages$")
        })
} else {
    if ($exitCode -ne 0) {
        foreach ($line in $lines) {
            Write-Host $line
        }
        throw "Failed to consume DLQ messages."
    }
    $messageLines = @($lines | Where-Object { $_ -notmatch "^Processed a total of (\d+) messages$" })
}

if ($messageLines.Count -eq 0) {
    Write-Host "No DLQ messages available for replay."
    if (-not $NoAudit) {
        $auditDir = Split-Path $auditPath -Parent
        if ($auditDir -and -not (Test-Path $auditDir)) {
            New-Item -ItemType Directory -Path $auditDir | Out-Null
        }
        $record = [ordered]@{
            ts                     = [DateTime]::UtcNow.ToString("o")
            status                 = "empty"
            consumed               = 0
            replayed               = 0
            skipped                = 0
            filtered               = 0
            repaired               = 0
            parse_error            = 0
            invalid_after_repair   = 0
            duplicate              = 0
            reason_regex           = $ReasonRegex
            include_all_reasons    = [bool]$IncludeAllReasons
            repair_missing_features = [bool]$RepairMissingFeatures
            default_features       = $DefaultFeatures
            max_messages           = $MaxMessages
            timeout_ms             = $TimeoutMs
        }
        Add-Content -Path $auditPath -Value (($record | ConvertTo-Json -Compress -Depth 10)) -Encoding utf8
    }
    exit 0
}

function Ensure-Property {
    param(
        [Parameter(Mandatory = $true)][object]$Obj,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][object]$Value
    )

    if ($null -eq $Obj.PSObject.Properties[$Name]) {
        $Obj | Add-Member -NotePropertyName $Name -NotePropertyValue $Value
    } else {
        $Obj.$Name = $Value
    }
}

function Test-ReplayEvent {
    param([Parameter(Mandatory = $true)][object]$Event)

    if ($null -eq $Event.PSObject.Properties["event_id"] -or [string]::IsNullOrWhiteSpace([string]$Event.event_id)) {
        return $false
    }
    if ($null -eq $Event.PSObject.Properties["ts"] -or [string]::IsNullOrWhiteSpace([string]$Event.ts)) {
        return $false
    }
    if ($null -eq $Event.PSObject.Properties["user_id"] -or [string]::IsNullOrWhiteSpace([string]$Event.user_id)) {
        return $false
    }
    if ($null -eq $Event.PSObject.Properties["features"]) {
        return $false
    }

    $features = @($Event.features)
    if ($features.Count -lt 1) {
        return $false
    }

    foreach ($item in $features) {
        if (($item -isnot [int]) -and ($item -isnot [long]) -and ($item -isnot [float]) -and ($item -isnot [double]) -and ($item -isnot [decimal])) {
            return $false
        }
    }

    return $true
}

$replayPayloads = New-Object System.Collections.Generic.List[string]
$skipped = 0
$filtered = 0
$repaired = 0
$parseError = 0
$invalidAfterRepair = 0
$duplicate = 0
$seenEventIds = New-Object 'System.Collections.Generic.HashSet[string]'

foreach ($line in $messageLines) {
    try {
        $dlq = $line | ConvertFrom-Json
        $errorReason = [string]$dlq.error_reason

        if (-not $IncludeAllReasons -and ($errorReason -notmatch $ReasonRegex)) {
            $filtered++
            $skipped++
            continue
        }

        $event = $null
        if ($null -ne $dlq.raw_event) {
            $event = $dlq.raw_event
        } elseif ($dlq.raw_payload) {
            try {
                $event = $dlq.raw_payload | ConvertFrom-Json
            } catch {
                $skipped++
                $parseError++
                continue
            }
        }

        if ($null -eq $event) {
            $skipped++
            continue
        }

        if (
            $RepairMissingFeatures -and
            ($errorReason -match "^schema_invalid:features") -and
            (
                ($null -eq $event.PSObject.Properties["features"]) -or
                (@($event.features).Count -eq 0)
            )
        ) {
            Ensure-Property -Obj $event -Name "features" -Value $DefaultFeatures
            if ($null -eq $event.PSObject.Properties["meta"]) {
                Ensure-Property -Obj $event -Name "meta" -Value @{}
            }
            $repaired++
        }

        if (-not (Test-ReplayEvent -Event $event)) {
            $skipped++
            $invalidAfterRepair++
            continue
        }

        $eventId = [string]$event.event_id
        if (-not $seenEventIds.Add($eventId)) {
            $duplicate++
            $skipped++
            continue
        }

        $replayPayloads.Add(($event | ConvertTo-Json -Compress -Depth 20))
    } catch {
        $skipped++
        $parseError++
    }
}

if ($replayPayloads.Count -eq 0) {
    Write-Host "No replayable payload found in consumed DLQ messages."
    Write-Host "Summary: consumed=$($messageLines.Count) replayed=0 skipped=$skipped filtered=$filtered repaired=$repaired parse_error=$parseError invalid_after_repair=$invalidAfterRepair duplicate=$duplicate"
    if (-not $NoAudit) {
        $auditDir = Split-Path $auditPath -Parent
        if ($auditDir -and -not (Test-Path $auditDir)) {
            New-Item -ItemType Directory -Path $auditDir | Out-Null
        }
        $record = [ordered]@{
            ts                     = [DateTime]::UtcNow.ToString("o")
            status                 = "no_replayable"
            consumed               = $messageLines.Count
            replayed               = 0
            skipped                = $skipped
            filtered               = $filtered
            repaired               = $repaired
            parse_error            = $parseError
            invalid_after_repair   = $invalidAfterRepair
            duplicate              = $duplicate
            reason_regex           = $ReasonRegex
            include_all_reasons    = [bool]$IncludeAllReasons
            repair_missing_features = [bool]$RepairMissingFeatures
            default_features       = $DefaultFeatures
            max_messages           = $MaxMessages
            timeout_ms             = $TimeoutMs
        }
        Add-Content -Path $auditPath -Value (($record | ConvertTo-Json -Compress -Depth 10)) -Encoding utf8
    }
    exit 0
}

$bulk = $replayPayloads -join "`n"

Write-Host "Replaying $($replayPayloads.Count) event(s) to risk.events.raw ..."
$bulk | & $docker compose exec -T kafka /opt/kafka/bin/kafka-console-producer.sh --bootstrap-server kafka:9092 --topic risk.events.raw | Out-Null

if ($LASTEXITCODE -ne 0) {
    throw "Failed to replay events to risk.events.raw."
}

Write-Host "Replay finished."
Write-Host "Summary: consumed=$($messageLines.Count) replayed=$($replayPayloads.Count) skipped=$skipped filtered=$filtered repaired=$repaired parse_error=$parseError invalid_after_repair=$invalidAfterRepair duplicate=$duplicate"
if (-not $NoAudit) {
    $auditDir = Split-Path $auditPath -Parent
    if ($auditDir -and -not (Test-Path $auditDir)) {
        New-Item -ItemType Directory -Path $auditDir | Out-Null
    }
    $record = [ordered]@{
        ts                     = [DateTime]::UtcNow.ToString("o")
        status                 = "replayed"
        consumed               = $messageLines.Count
        replayed               = $replayPayloads.Count
        skipped                = $skipped
        filtered               = $filtered
        repaired               = $repaired
        parse_error            = $parseError
        invalid_after_repair   = $invalidAfterRepair
        duplicate              = $duplicate
        reason_regex           = $ReasonRegex
        include_all_reasons    = [bool]$IncludeAllReasons
        repair_missing_features = [bool]$RepairMissingFeatures
        default_features       = $DefaultFeatures
        max_messages           = $MaxMessages
        timeout_ms             = $TimeoutMs
    }
    Add-Content -Path $auditPath -Value (($record | ConvertTo-Json -Compress -Depth 10)) -Encoding utf8
}
