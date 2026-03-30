param(
    [int]$Cpus = 4,
    [int]$MemoryMiB = 8192,
    [int]$DiskSizeMiB = 61440
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$settingsPath = Join-Path $env:APPDATA "Docker\settings-store.json"
if (-not (Test-Path $settingsPath)) {
    throw "Docker settings file not found: $settingsPath"
}

$json = Get-Content $settingsPath -Raw | ConvertFrom-Json
$json | Add-Member -NotePropertyName cpus -NotePropertyValue $Cpus -Force
$json | Add-Member -NotePropertyName memoryMiB -NotePropertyValue $MemoryMiB -Force
$json | Add-Member -NotePropertyName diskSizeMiB -NotePropertyValue $DiskSizeMiB -Force

$json | ConvertTo-Json -Depth 32 | Set-Content -Path $settingsPath -Encoding UTF8

Write-Host "Docker resource defaults updated in $settingsPath"
Write-Host "cpus=$Cpus memoryMiB=$MemoryMiB diskSizeMiB=$DiskSizeMiB"
Write-Host "Restart Docker Desktop to apply."
