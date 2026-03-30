param(
    [string]$ReleaseName = "fengkong-model",
    [string]$Namespace = "fengkong",
    [string]$ClusterName = "fengkong-dev",
    [string]$ImageRepository = "fengkong/model-service",
    [string]$ImageTag = "dev",
    [string]$OfflineBaseImage = "fengkong/flink-py:1.17.2",
    [switch]$EnableTls,
    [string]$TlsSecretName = "",
    [switch]$BuildImage,
    [switch]$CreateKind,
    [switch]$NoOfflineFallback,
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

if (-not $docker) {
    throw "docker not found."
}
if (-not $kind) {
    throw "kind not found."
}
if (-not $kubectl) {
    throw "kubectl not found."
}
if (-not $helm) {
    throw "helm not found."
}

$chartPath = Join-Path $repoRoot "deploy\helm\fengkong-model"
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
    $buildOk = $false
    $usedOfflineFallback = $false

    Write-Host "Building image $imageRef (standard Dockerfile) ..."
    & $docker build -t $imageRef ".\model-service"
    if ($LASTEXITCODE -eq 0) {
        $buildOk = $true
    }

    if ((-not $buildOk) -and (-not $NoOfflineFallback)) {
        $previousAction = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            & $docker image inspect $OfflineBaseImage *> $null
            $baseExists = ($LASTEXITCODE -eq 0)
        } finally {
            $ErrorActionPreference = $previousAction
        }

        if ($baseExists) {
            Write-Warning "Standard image build failed. Falling back to offline Dockerfile with local base image '$OfflineBaseImage'."
            & $docker build --pull=false -f ".\model-service\Dockerfile.offline" -t $imageRef ".\model-service"
            if ($LASTEXITCODE -eq 0) {
                $buildOk = $true
                $usedOfflineFallback = $true
            }
        } else {
            Write-Warning "Offline fallback base image not found locally: $OfflineBaseImage"
        }
    }

    if (-not $buildOk) {
        throw "docker build failed (standard and fallback)."
    }

    if ($usedOfflineFallback) {
        Write-Host "Offline fallback image build succeeded."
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
$helmArgs = @(
    "upgrade", "--install", $ReleaseName, $chartPath,
    "--namespace", $Namespace,
    "--create-namespace",
    "--set", "image.repository=$ImageRepository",
    "--set", "image.tag=$ImageTag",
    "--set", "image.pullPolicy=IfNotPresent"
)
if ($EnableTls) {
    if ([string]::IsNullOrWhiteSpace($TlsSecretName)) {
        throw "TlsSecretName is required when EnableTls is set."
    }
    $helmArgs += @("--set", "tls.enabled=true", "--set", "tls.secretName=$TlsSecretName")
}
& $helm @helmArgs

if ($LASTEXITCODE -ne 0) {
    throw "helm upgrade --install failed."
}

if (-not $NoWait) {
    Write-Host "Waiting for deployment rollout..."
    & $kubectl rollout status "deployment/$ReleaseName" --namespace $Namespace --timeout 180s
    if ($LASTEXITCODE -ne 0) {
        throw "rollout status failed."
    }
}

Write-Host ""
Write-Host "Release deployed."
& $kubectl get pods,svc -n $Namespace -l "app.kubernetes.io/instance=$ReleaseName"
Write-Host ""
Write-Host "Quick verify:"
Write-Host "  kubectl port-forward -n $Namespace svc/$ReleaseName 18000:8000"
Write-Host "  curl http://localhost:18000/healthz"
