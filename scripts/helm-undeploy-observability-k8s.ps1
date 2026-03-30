param(
    [string]$ReleaseName = "fengkong-observability",
    [string]$Namespace = "fengkong-monitoring",
    [switch]$DeleteNamespace
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. "$PSScriptRoot/common.ps1"
Add-DevPath

$repoRoot = Split-Path $PSScriptRoot -Parent
Set-Location $repoRoot

$helm = Resolve-Tool -Command "helm" -Fallbacks @("D:\tools\bin\helm.exe")
$kubectl = Resolve-Tool -Command "kubectl" -Fallbacks @("D:\tools\bin\kubectl.exe", "C:\Program Files\Docker\Docker\resources\bin\kubectl.exe")

if (-not $helm) { throw "helm not found." }
if (-not $kubectl) { throw "kubectl not found." }

Write-Host "Uninstalling Helm release '$ReleaseName' from namespace '$Namespace' ..."
$previousAction = $ErrorActionPreference
$ErrorActionPreference = "Continue"
try {
    & $helm uninstall $ReleaseName -n $Namespace
    $uninstallCode = $LASTEXITCODE
} finally {
    $ErrorActionPreference = $previousAction
}

if ($uninstallCode -ne 0) {
    Write-Host "Release may not exist or uninstall returned non-zero."
} else {
    Write-Host "Release uninstalled."
}

if ($DeleteNamespace) {
    Write-Host "Deleting namespace '$Namespace' ..."
    & $kubectl delete namespace $Namespace --ignore-not-found=true
}
