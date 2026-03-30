param(
    [int]$Count = 1,
    [switch]$Invalid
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

if ($Count -lt 1) {
    throw "Count must be >= 1"
}

$messages = New-Object System.Collections.Generic.List[string]
for ($i = 0; $i -lt $Count; $i++) {
    $eventId = [guid]::NewGuid().ToString()
    $payload = @{
        event_id = $eventId
        ts = [DateTime]::UtcNow.ToString("o")
        user_id = "user-$((Get-Random -Minimum 1000 -Maximum 9999))"
        features = @(
            [math]::Round((Get-Random -Minimum 0 -Maximum 100) / 100.0, 3),
            [math]::Round((Get-Random -Minimum 0 -Maximum 100) / 50.0, 3),
            [math]::Round((Get-Random -Minimum 0 -Maximum 100) / 33.0, 3)
        )
        meta = @{
            source = "manual-test"
        }
    }

    if ($Invalid) {
        $payload.Remove("features") | Out-Null
    }

    $messages.Add(($payload | ConvertTo-Json -Compress))
}

$bulk = $messages -join "`n"

Write-Host "Sending $Count event(s) to risk.events.raw ..."
$bulk | & $docker compose exec -T kafka /opt/kafka/bin/kafka-console-producer.sh --bootstrap-server kafka:9092 --topic risk.events.raw | Out-Null

if ($LASTEXITCODE -ne 0) {
    throw "Failed to send events."
}

Write-Host "Done."
