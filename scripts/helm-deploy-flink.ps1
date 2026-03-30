param(
    [string]$ReleaseName = "fengkong-flink",
    [string]$Namespace = "fengkong-stream",
    [string]$ClusterName = "fengkong-dev",
    [string]$ImageRepository = "fengkong/flink-py",
    [string]$ImageTag = "1.17.2",
    [switch]$BuildImage,
    [switch]$CreateKind,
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

$chartPath = Join-Path $repoRoot "deploy\helm\fengkong-flink"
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
if ($BuildImage) {
    Write-Host "Building image $imageRef from streaming/flink-py ..."
    & $docker build -t $imageRef ".\streaming\flink-py"
    if ($LASTEXITCODE -ne 0) {
        throw "docker build failed."
    }
} else {
    $previousAction = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & $docker image inspect $imageRef *> $null
        $inspectCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousAction
    }
    if ($inspectCode -ne 0) {
        throw "Image $imageRef not found locally. Run with -BuildImage."
    }
}

Write-Host "Loading image into kind/$ClusterName ..."
& $kind load docker-image $imageRef --name $ClusterName
if ($LASTEXITCODE -ne 0) {
    throw "kind load docker-image failed."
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
    Write-Host "Waiting for jobmanager rollout..."
    & $kubectl rollout status "deployment/$ReleaseName-jobmanager" --namespace $Namespace --timeout 180s
    if ($LASTEXITCODE -ne 0) {
        throw "jobmanager rollout failed."
    }
    Write-Host "Waiting for taskmanager rollout..."
    & $kubectl rollout status "deployment/$ReleaseName-taskmanager" --namespace $Namespace --timeout 180s
    if ($LASTEXITCODE -ne 0) {
        throw "taskmanager rollout failed."
    }
}

Write-Host ""
Write-Host "Release deployed."
& $kubectl get pods,svc -n $Namespace -l "app.kubernetes.io/instance=$ReleaseName"
Write-Host ""
Write-Host "Quick verify (REST):"
Write-Host "  kubectl port-forward -n $Namespace svc/$ReleaseName-jobmanager 18081:8081"
Write-Host "  curl http://localhost:18081/overview"
