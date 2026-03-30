param(
    [int]$MaxMessages = 200,
    [switch]$FromBeginning,
    [int]$TimeoutMs = 10000,
    [string]$ReasonRegex = "^model_error:",
    [int]$Top = 20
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
if ($Top -lt 1) {
    throw "Top must be >= 1"
}

$args = @(
    "compose", "exec", "-T", "kafka",
    "/opt/kafka/bin/kafka-console-consumer.sh",
    "--bootstrap-server", "kafka:9092",
    "--topic", "risk.events.dlq",
    "--max-messages", "$MaxMessages",
    "--timeout-ms", "$TimeoutMs"
)

if ($FromBeginning) {
    $args += "--from-beginning"
}

Write-Host "Scanning up to $MaxMessages DLQ message(s) ..."
$previousActionPreference = $ErrorActionPreference
$ErrorActionPreference = "Continue"
try {
    $rawOutput = & $docker @args 2>&1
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
    Write-Host "No DLQ messages in the sampled window."
    exit 0
}

$reasonCounts = @{}
$replayableByDefault = 0
$parseError = 0

foreach ($line in $messageLines) {
    try {
        $obj = $line | ConvertFrom-Json
        $reason = [string]$obj.error_reason
        if ([string]::IsNullOrWhiteSpace($reason)) {
            $reason = "unknown"
        }

        if (-not $reasonCounts.ContainsKey($reason)) {
            $reasonCounts[$reason] = 0
        }
        $reasonCounts[$reason]++

        if ($reason -match $ReasonRegex) {
            $replayableByDefault++
        }
    } catch {
        $parseError++
        $reason = "parse_error"
        if (-not $reasonCounts.ContainsKey($reason)) {
            $reasonCounts[$reason] = 0
        }
        $reasonCounts[$reason]++
    }
}

$rows = $reasonCounts.GetEnumerator() |
Sort-Object -Property Value -Descending |
Select-Object -First $Top |
ForEach-Object {
    [PSCustomObject]@{
        ErrorReason = $_.Key
        Count = $_.Value
        ReplayableByDefault = ($_.Key -match $ReasonRegex)
    }
}

$consumed = $messageLines.Count
$ratio = 0.0
if ($consumed -gt 0) {
    $ratio = [math]::Round(($replayableByDefault / $consumed) * 100.0, 2)
}

Write-Host ""
Write-Host "DLQ Summary: sampled=$consumed replayable_by_default=$replayableByDefault (${ratio}%) parse_error=$parseError"
$rows | Format-Table -AutoSize
