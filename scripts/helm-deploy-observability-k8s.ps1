param(
    [string]$ReleaseName = "fengkong-observability",
    [string]$Namespace = "fengkong-monitoring",
    [string]$ClusterName = "fengkong-dev",
    [string]$ImageRepository = "prom/prometheus",
    [string]$ImageTag = "v2.54.1",
    [switch]$CreateKind,
    [switch]$SkipKindLoad,
    [switch]$NoWait
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. "$PSScriptRoot/common.ps1"
Add-DevPath

$repoRoot = Split-Path $PSScriptRoot -Parent
Set-Location $repoRoot

$docker = Resolve-Tool -Command "docker" -Fallbacks @("C:\Program Files\Docker\Docker\resources\bin\docker.exe")
$kind = Resolve-Tool -Command "kind" -Fallbacks @("D:\tools\bin\kind.exe")
$kubectl = Resolve-Tool -Command "kubectl" -Fallbacks @("D:\tools\bin\kubectl.exe", "C:\Program Files\Docker\Docker\resources\bin\kubectl.exe")
$helm = Resolve-Tool -Command "helm" -Fallbacks @("D:\tools\bin\helm.exe")

if (-not $docker) { throw "docker not found." }
if (-not $kind) { throw "kind not found." }
if (-not $kubectl) { throw "kubectl not found." }
if (-not $helm) { throw "helm not found." }

$chartPath = Join-Path $repoRoot "deploy\helm\fengkong-observability"
if (-not (Test-Path $chartPath)) {
    throw "Helm chart not found: $chartPath"
}

$clusters = @(& $kind get clusters 2>$null)
$clusterExists = $clusters -contains $ClusterName
if (-not $clusterExists) {
    if (-not $CreateKind) {
        throw "kind cluster '$ClusterName' not found. Use -CreateKind to create it."
    }
    Write-Host "Creating kind cluster '$ClusterName'..."
    & $kind create cluster --name $ClusterName --wait 120s
    if ($LASTEXITCODE -ne 0) {
        throw "kind create cluster failed."
    }
}

$imageRef = "$ImageRepository`:$ImageTag"
$previousAction = $ErrorActionPreference
$ErrorActionPreference = "Continue"
try {
    & $docker image inspect $imageRef *> $null
    $inspectCode = $LASTEXITCODE
} finally {
    $ErrorActionPreference = $previousAction
}
if ($inspectCode -ne 0) {
    throw "Image $imageRef not found locally. Start compose observability once or pull it manually."
}

if (-not $SkipKindLoad) {
    Write-Host "Loading image into kind/$ClusterName ..."
    $previousAction = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & $kind load docker-image $imageRef --name $ClusterName
        $loadCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousAction
    }
    if ($loadCode -ne 0) {
        Write-Warning "kind load docker-image failed. Continuing and letting kind pull image from registry."
    }
}

Write-Host "Deploying Helm release '$ReleaseName' into namespace '$Namespace' ..."
& $helm upgrade --install $ReleaseName $chartPath `
    --namespace $Namespace `
    --create-namespace `
    --set "image.repository=$ImageRepository" `
    --set "image.tag=$ImageTag" `
    --set "image.pullPolicy=IfNotPresent"

if ($LASTEXITCODE -ne 0) {
    throw "helm upgrade --install failed."
}

if (-not $NoWait) {
    Write-Host "Waiting for observability rollout..."
    & $kubectl rollout status "deployment/$ReleaseName" --namespace $Namespace --timeout 180s
    if ($LASTEXITCODE -ne 0) {
        throw "observability rollout failed."
    }
}

Write-Host ""
Write-Host "Release deployed."
& $kubectl get pods,svc -n $Namespace -l "app.kubernetes.io/instance=$ReleaseName"
Write-Host "Prometheus (port-forward): kubectl port-forward -n $Namespace svc/$ReleaseName 19090:9090"
