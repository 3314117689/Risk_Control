param(
    [string]$JobName = "pyflink-risk-scoring",
    [switch]$Strict,
    [switch]$SkipAlertRuleCheck
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Write-Check {
    param(
        [string]$Name,
        [bool]$Ok,
        [string]$Detail
    )

    if ($Ok) {
        Write-Host "[OK] ${Name}: $Detail"
    } else {
        Write-Host "[WARN] ${Name}: $Detail"
    }
}

$issues = @()

try {
    $jobs = Invoke-RestMethod -Uri "http://localhost:8081/jobs/overview" -TimeoutSec 5
    $running = @($jobs.jobs | Where-Object { $_.name -eq $JobName -and $_.state -eq "RUNNING" })
    if ($running.Count -gt 0) {
        Write-Check -Name "flink-job" -Ok $true -Detail ("running, jobId=" + $running[0].jid)
    } else {
        Write-Check -Name "flink-job" -Ok $false -Detail "not running"
        $issues += "flink-job"
    }
} catch {
    Write-Check -Name "flink-job" -Ok $false -Detail $_.Exception.Message
    $issues += "flink-job"
}

try {
    $health = Invoke-RestMethod -Uri "http://localhost:8000/healthz" -TimeoutSec 3
    if ($health.status -eq "ok") {
        Write-Check -Name "model-service" -Ok $true -Detail ("status=ok, version=" + $health.model_version)
    } else {
        Write-Check -Name "model-service" -Ok $false -Detail ("status=" + $health.status)
        $issues += "model-service"
    }
} catch {
    Write-Check -Name "model-service" -Ok $false -Detail $_.Exception.Message
    $issues += "model-service"
}

try {
    $receiver = Invoke-RestMethod -Uri "http://localhost:8010/healthz" -TimeoutSec 3
    if ($receiver.status -eq "ok") {
        Write-Check -Name "alert-receiver" -Ok $true -Detail ("status=ok, log=" + $receiver.log_path)
    } else {
        Write-Check -Name "alert-receiver" -Ok $false -Detail ("status=" + $receiver.status)
        $issues += "alert-receiver"
    }
} catch {
    Write-Check -Name "alert-receiver" -Ok $false -Detail $_.Exception.Message
    $issues += "alert-receiver"
}

try {
    $targets = Invoke-RestMethod -Uri "http://localhost:9090/api/v1/targets" -TimeoutSec 5
    $required = @("flink-jobmanager", "flink-taskmanager", "model-service", "alertmanager")
    foreach ($name in $required) {
        $matched = @($targets.data.activeTargets | Where-Object { $_.scrapePool -eq $name })
        if ($matched.Count -eq 0) {
            Write-Check -Name ("prom-target-" + $name) -Ok $false -Detail "missing"
            $issues += ("prom-target-" + $name)
            continue
        }

        $healthy = @($matched | Where-Object { $_.health -eq "up" }).Count -gt 0
        if ($healthy) {
            Write-Check -Name ("prom-target-" + $name) -Ok $true -Detail "up"
        } else {
            Write-Check -Name ("prom-target-" + $name) -Ok $false -Detail "not up"
            $issues += ("prom-target-" + $name)
        }
    }
} catch {
    Write-Check -Name "prom-targets" -Ok $false -Detail $_.Exception.Message
    $issues += "prom-targets"
}

if (-not $SkipAlertRuleCheck) {
    try {
        $rulesResp = Invoke-RestMethod -Uri "http://localhost:9090/api/v1/rules" -TimeoutSec 5
        $ruleNames = @()
        foreach ($group in $rulesResp.data.groups) {
            foreach ($rule in $group.rules) {
                $ruleNames += [string]$rule.name
            }
        }

        $requiredRules = @(
            "FlinkTaskmanagerDown",
            "ModelServiceDown",
            "DlqSpike",
            "HighDegradedRatio"
        )

        foreach ($ruleName in $requiredRules) {
            if ($ruleNames -contains $ruleName) {
                Write-Check -Name ("prom-rule-" + $ruleName) -Ok $true -Detail "loaded"
            } else {
                Write-Check -Name ("prom-rule-" + $ruleName) -Ok $false -Detail "missing"
                $issues += ("prom-rule-" + $ruleName)
            }
        }
    } catch {
        Write-Check -Name "prom-rules" -Ok $false -Detail $_.Exception.Message
        $issues += "prom-rules"
    }
}

try {
    $auditPath = Join-Path (Split-Path $PSScriptRoot -Parent) ".run\replay-dlq-audit.ndjson"
    if (Test-Path $auditPath) {
        $lastLine = Get-Content -Path $auditPath -Tail 1 -ErrorAction SilentlyContinue
        if ($lastLine) {
            try {
                $lastAudit = $lastLine | ConvertFrom-Json
                $detail = "status=$($lastAudit.status), consumed=$($lastAudit.consumed), replayed=$($lastAudit.replayed), ts=$($lastAudit.ts)"
                Write-Check -Name "replay-audit-last" -Ok $true -Detail $detail
            } catch {
                Write-Check -Name "replay-audit-last" -Ok $false -Detail "parse failed"
            }
        } else {
            Write-Check -Name "replay-audit-last" -Ok $true -Detail "audit file exists but empty"
        }
    } else {
        Write-Check -Name "replay-audit-last" -Ok $true -Detail "no audit file yet"
    }
} catch {
    Write-Check -Name "replay-audit-last" -Ok $false -Detail $_.Exception.Message
}

if ($issues.Count -eq 0) {
    Write-Host "Result: READY"
    exit 0
}

Write-Host ("Result: PARTIAL (" + ($issues -join ",") + ")")
if ($Strict) {
    exit 1
}
exit 2
