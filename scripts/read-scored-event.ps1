param(
    [int]$MaxMessages = 5,
    [switch]$FromBeginning,
    [int]$TimeoutMs = 15000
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

$args = @(
    "compose", "exec", "-T", "kafka",
    "/opt/kafka/bin/kafka-console-consumer.sh",
    "--bootstrap-server", "kafka:9092",
    "--topic", "risk.events.scored",
    "--max-messages", "$MaxMessages",
    "--timeout-ms", "$TimeoutMs"
)

if ($FromBeginning) {
    $args += "--from-beginning"
}

Write-Host "Reading up to $MaxMessages message(s) from risk.events.scored ..."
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

if ($isExpectedTimeout) {
    $messageLines = $lines | Where-Object {
        ($_ -notmatch "ConsoleConsumer") -and
        ($_ -notmatch "TimeoutException") -and
        ($_ -notmatch "^\[.*\]\s+ERROR\s+Error processing message, terminating consumer process:") -and
        ($_ -notmatch "^Processed a total of (\d+) messages$")
    }

    foreach ($line in $messageLines) {
        Write-Host $line
    }

    if ($processedCount -gt 0) {
        Write-Host "Processed a total of $processedCount messages"
    } else {
        Write-Host "No new messages within ${TimeoutMs}ms."
    }
    exit 0
}

foreach ($line in $lines) {
    Write-Host $line
}

if ($exitCode -ne 0) {
    throw "Failed to read scored events."
}
