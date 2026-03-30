param(
    [switch]$Strict
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. "$PSScriptRoot/common.ps1"
Add-DevPath

$tools = @(
    @{
        Name = "docker"
        Command = "docker"
        Fallbacks = @("C:\Program Files\Docker\Docker\resources\bin\docker.exe")
        Args = @("--version")
        Critical = $true
    },
    @{
        Name = "kubectl"
        Command = "kubectl"
        Fallbacks = @("D:\tools\bin\kubectl.exe", "C:\Program Files\Docker\Docker\resources\bin\kubectl.exe")
        Args = @("version", "--client", "--output=yaml")
        Critical = $true
    },
    @{
        Name = "kind"
        Command = "kind"
        Fallbacks = @("D:\tools\bin\kind.exe")
        Args = @("--version")
        Critical = $true
    },
    @{
        Name = "helm"
        Command = "helm"
        Fallbacks = @("D:\tools\bin\helm.exe")
        Args = @("version", "--short")
        Critical = $true
    },
    @{
        Name = "maven"
        Command = "mvn"
        Fallbacks = @("D:\tools\apache-maven-3.9.11\bin\mvn.cmd")
        Args = @("-version")
        Critical = $true
    },
    @{
        Name = "java"
        Command = "java"
        Fallbacks = @("C:\Program Files\Eclipse Adoptium\jdk-17.0.18.8-hotspot\bin\java.exe")
        Args = @("-version")
        Critical = $true
    }
)

$missingCritical = @()
$runtimeIssues = @()

Write-Host "== Toolchain =="
foreach ($t in $tools) {
    $path = Resolve-Tool -Command $t.Command -Fallbacks $t.Fallbacks
    if (-not $path) {
        Write-Host "[MISSING] $($t.Name)"
        if ($t.Critical) { $missingCritical += $t.Name }
        continue
    }

    $result = Invoke-ToolVersion -Name $t.Name -Path $path -Args $t.Args
    if ($result.Ok) {
        $firstLine = ($result.Output -split "`r?`n" | Where-Object { $_.Trim() -ne "" } | Select-Object -First 1)
        Write-Host "[OK] $($t.Name): $firstLine"
    } else {
        Write-Host "[ERROR] $($t.Name): $($result.Output)"
        if ($t.Critical) { $missingCritical += $t.Name }
    }
}

Write-Host "`n== Runtime =="
try {
    $docker = Resolve-Tool -Command "docker" -Fallbacks @("C:\Program Files\Docker\Docker\resources\bin\docker.exe")
    if ($docker) {
        $dockerInfo = & $docker info 2>&1
        if ($LASTEXITCODE -eq 0) {
            Write-Host "[OK] Docker daemon is running."
        } else {
            Write-Host "[WARN] Docker daemon not ready."
            Write-Host ($dockerInfo -join "`n")
            $runtimeIssues += "docker-daemon"
        }
    }
} catch {
    Write-Host "[WARN] Docker daemon not ready: $($_.Exception.Message)"
    $runtimeIssues += "docker-daemon"
}

try {
    $wslOutput = & wsl -l -v 2>&1
    if ($LASTEXITCODE -eq 0) {
        Write-Host "[OK] WSL installed."
        Write-Host ($wslOutput -join "`n")
    } else {
        Write-Host "[WARN] WSL not ready."
        $firstLine = ($wslOutput -split "`r?`n" | Select-Object -First 1)
        if ($firstLine) {
            Write-Host $firstLine
        }
        $runtimeIssues += "wsl"
    }
} catch {
    Write-Host "[WARN] WSL check failed: $($_.Exception.Message)"
    $runtimeIssues += "wsl"
}

if (Test-Path ".\.venv\Scripts\python.exe") {
    Write-Host "[OK] Python venv exists at .\.venv"
} else {
    Write-Host "[WARN] Python venv missing (.venv)."
}

if ($Strict -and $missingCritical.Count -gt 0) {
    Write-Error "Missing critical tools: $($missingCritical -join ', ')"
    exit 1
}

if ($missingCritical.Count -gt 0 -or $runtimeIssues.Count -gt 0) {
    $issues = @()
    if ($missingCritical.Count -gt 0) {
        $issues += "tools=$($missingCritical -join ',')"
    }
    if ($runtimeIssues.Count -gt 0) {
        $issues += "runtime=$($runtimeIssues -join ',')"
    }

    Write-Host "`nResult: PARTIAL ($($issues -join '; '))"
    exit 2
}

Write-Host "`nResult: READY"
exit 0
