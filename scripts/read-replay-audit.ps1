param(
    [string]$AuditFile = ".run\replay-dlq-audit.ndjson",
    [int]$Tail = 20
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path $PSScriptRoot -Parent
Set-Location $repoRoot

if ($Tail -lt 1) {
    throw "Tail must be >= 1"
}

$auditPath = $AuditFile
if (-not [System.IO.Path]::IsPathRooted($auditPath)) {
    $auditPath = Join-Path $repoRoot $auditPath
}

if (-not (Test-Path $auditPath)) {
    Write-Host "No replay audit file found: $auditPath"
    exit 0
}

$lines = @(Get-Content -Path $auditPath -ErrorAction Stop)
if ($lines.Count -eq 0) {
    Write-Host "Replay audit file is empty."
    exit 0
}

$rows = @()
foreach ($line in ($lines | Select-Object -Last $Tail)) {
    try {
        $obj = $line | ConvertFrom-Json
        $rows += [PSCustomObject]@{
            ts        = $obj.ts
            status    = $obj.status
            consumed  = $obj.consumed
            replayed  = $obj.replayed
            skipped   = $obj.skipped
            filtered  = $obj.filtered
            repaired  = $obj.repaired
            regex     = $obj.reason_regex
        }
    } catch {
        $rows += [PSCustomObject]@{
            ts        = "<parse_error>"
            status    = "invalid_line"
            consumed  = 0
            replayed  = 0
            skipped   = 0
            filtered  = 0
            repaired  = 0
            regex     = ""
        }
    }
}

$rows | Format-Table -AutoSize
