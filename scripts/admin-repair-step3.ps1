param(
    [switch]$RebootAfter
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$logDir = "D:\trae\item\fengkong\logs"
if (-not (Test-Path $logDir)) {
    New-Item -Path $logDir -ItemType Directory | Out-Null
}

$logFile = Join-Path $logDir "admin-repair-step3.log"
Start-Transcript -Path $logFile -Append | Out-Null

try {
    Write-Host "Enable WSL feature..."
    dism.exe /online /enable-feature /featurename:Microsoft-Windows-Subsystem-Linux /all /norestart

    Write-Host "Enable VirtualMachinePlatform feature..."
    dism.exe /online /enable-feature /featurename:VirtualMachinePlatform /all /norestart

    Write-Host "Enable hypervisor launch..."
    bcdedit /set hypervisorlaunchtype auto

    Write-Host "Update WSL..."
    wsl --update

    Write-Host "Set WSL default version to 2..."
    wsl --set-default-version 2

    Write-Host "Install Ubuntu distro..."
    wsl --install -d Ubuntu

    if ($RebootAfter) {
        Write-Host "Rebooting now..."
        shutdown /r /t 0
    } else {
        Write-Host "Repair commands completed. Reboot is required."
    }
}
finally {
    Stop-Transcript | Out-Null
}
