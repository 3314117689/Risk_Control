Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Add-DevPath {
    $toolPaths = @(
        "D:\\tools\\bin",
        "D:\\tools\\apache-maven-3.9.11\\bin",
        "C:\\Program Files\\Docker\\Docker\\resources\\bin",
        "C:\\Program Files\\Eclipse Adoptium\\jdk-17.0.18.8-hotspot\\bin"
    )

    foreach ($path in $toolPaths) {
        if ((Test-Path $path) -and ($env:Path -notlike "*$path*")) {
            $env:Path = "$path;$env:Path"
        }
    }
}

function Resolve-Tool {
    param(
        [Parameter(Mandatory = $true)][string]$Command,
        [string[]]$Fallbacks = @()
    )

    $cmd = Get-Command $Command -ErrorAction SilentlyContinue
    if ($cmd) {
        return $cmd.Source
    }

    foreach ($fb in $Fallbacks) {
        if (Test-Path $fb) {
            return $fb
        }
    }

    return $null
}

function Invoke-ToolVersion {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string[]]$Args
    )

    $previousAction = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $output = & $Path @Args 2>&1
        $exitCode = $LASTEXITCODE
        return [PSCustomObject]@{
            Name = $Name
            Path = $Path
            Ok = ($exitCode -eq 0)
            Output = ($output -join "`n")
        }
    } catch {
        return [PSCustomObject]@{
            Name = $Name
            Path = $Path
            Ok = $false
            Output = $_.Exception.Message
        }
    } finally {
        $ErrorActionPreference = $previousAction
    }
}
