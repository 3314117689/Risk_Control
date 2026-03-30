Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

Write-Host "This script should be run in an elevated PowerShell (Run as Administrator)."

winget install --id Docker.DockerDesktop -e --accept-package-agreements --accept-source-agreements
winget install --id Kubernetes.kubectl -e --accept-package-agreements --accept-source-agreements
winget install --id Kubernetes.kind -e --accept-package-agreements --accept-source-agreements
winget install --id Helm.Helm -e --version 3.20.0 --accept-package-agreements --accept-source-agreements
winget install --id EclipseAdoptium.Temurin.17.JDK -e --accept-package-agreements --accept-source-agreements

Write-Host "Installing WSL Ubuntu..."
wsl --install -d Ubuntu

Write-Host "Download Maven 3.9.11..."
$zip = "$env:TEMP\apache-maven-3.9.11-bin.zip"
Invoke-WebRequest -Uri "https://archive.apache.org/dist/maven/maven-3/3.9.11/binaries/apache-maven-3.9.11-bin.zip" -OutFile $zip
if (-not (Test-Path "D:\tools")) { New-Item -ItemType Directory -Path "D:\tools" | Out-Null }
Expand-Archive -Path $zip -DestinationPath "D:\tools" -Force

Write-Host "Download portable kubectl/kind/helm to D:\tools\bin..."
if (-not (Test-Path "D:\tools\bin")) { New-Item -ItemType Directory -Path "D:\tools\bin" | Out-Null }
Invoke-WebRequest -Uri "https://dl.k8s.io/release/v1.35.3/bin/windows/amd64/kubectl.exe" -OutFile "D:\tools\bin\kubectl.exe"
Invoke-WebRequest -Uri "https://github.com/kubernetes-sigs/kind/releases/download/v0.31.0/kind-windows-amd64" -OutFile "D:\tools\bin\kind.exe"
$helmZip = "$env:TEMP\helm-v3.20.0-windows-amd64.zip"
Invoke-WebRequest -Uri "https://get.helm.sh/helm-v3.20.0-windows-amd64.zip" -OutFile $helmZip
Expand-Archive -Path $helmZip -DestinationPath "$env:TEMP\helm-v3.20.0" -Force
Copy-Item "$env:TEMP\helm-v3.20.0\windows-amd64\helm.exe" "D:\tools\bin\helm.exe" -Force

[Environment]::SetEnvironmentVariable("JAVA_HOME", "C:\Program Files\Eclipse Adoptium\jdk-17.0.18.8-hotspot", "User")
[Environment]::SetEnvironmentVariable("MAVEN_HOME", "D:\tools\apache-maven-3.9.11", "User")

$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
$newPrefix = "C:\Program Files\Docker\Docker\resources\bin;D:\tools\bin;D:\tools\apache-maven-3.9.11\bin;C:\Program Files\Eclipse Adoptium\jdk-17.0.18.8-hotspot\bin"
if (-not $userPath) {
    [Environment]::SetEnvironmentVariable("Path", $newPrefix, "User")
} elseif ($userPath -notlike "*D:\tools\bin*") {
    [Environment]::SetEnvironmentVariable("Path", "$newPrefix;$userPath", "User")
}

Write-Host "Done. Reboot is recommended."

$settingsPath = Join-Path $env:APPDATA "Docker\settings-store.json"
if (Test-Path $settingsPath) {
    $json = Get-Content $settingsPath -Raw | ConvertFrom-Json
    $json | Add-Member -NotePropertyName cpus -NotePropertyValue 4 -Force
    $json | Add-Member -NotePropertyName memoryMiB -NotePropertyValue 8192 -Force
    $json | Add-Member -NotePropertyName diskSizeMiB -NotePropertyValue 61440 -Force
    $json | ConvertTo-Json -Depth 32 | Set-Content -Path $settingsPath -Encoding UTF8
    Write-Host "Docker resources set to 4 CPU / 8 GiB RAM / 60 GiB disk."
}
