param(
    [switch]$NonStrict
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$reportScript = Join-Path $PSScriptRoot "generate-acceptance-report.ps1"

if ($NonStrict) {
    & $reportScript `
        -RequireK8s `
        -RunKafkaK8sCheck `
        -RequireKafkaK8s `
        -RunFlinkK8sCheck `
        -RequireFlinkK8s `
        -RunObservabilityK8sCheck `
        -RequireObservabilityK8s `
        -RunSecurityBaselineCheck `
        -RequireSecurityBaseline `
        -RunSmoke `
        -RequireSmoke `
        -RunK8sSmoke `
        -RequireK8sSmoke
} else {
    & $reportScript `
        -Strict `
        -RequireK8s `
        -RunKafkaK8sCheck `
        -RequireKafkaK8s `
        -RunFlinkK8sCheck `
        -RequireFlinkK8s `
        -RunObservabilityK8sCheck `
        -RequireObservabilityK8s `
        -RunSecurityBaselineCheck `
        -RequireSecurityBaseline `
        -RunSmoke `
        -RequireSmoke `
        -RunK8sSmoke `
        -RequireK8sSmoke
}

exit $LASTEXITCODE
