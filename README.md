# Fengkong Local Dev Environment

This repository bootstraps a local, resource-aware dev environment for an AI risk-control platform:

- Streaming: Kafka + Flink
- Model serving: FastAPI + XGBoost
- Graph: Neo4j
- Observability: Prometheus + Grafana
- Local K8s rehearsal: kind + kubectl + Helm 3

## 1) What has been prepared

- Tool installation helpers:
  - `scripts/install-tools.ps1`
  - `scripts/set-docker-resources.ps1`
  - `scripts/env-check.ps1`
- Runtime scripts:
  - `scripts/up-dev.ps1`
  - `scripts/down-dev.ps1`
- Core stack:
  - `docker-compose.yml`
- Model service:
  - `model-service/`
- Contracts:
  - `schemas/risk.events.raw.schema.json`
  - `schemas/risk.events.scored.schema.json`
  - `schemas/risk.events.dlq.schema.json`

## 2) First run

Open PowerShell in this folder and run:

```powershell
.\scripts\env-check.ps1
.\scripts\set-docker-resources.ps1
.\scripts\up-dev.ps1 -WithObservability
```

If you want model auth in local mode:

```powershell
.\scripts\up-dev.ps1 -WithObservability -ModelApiKey your-key
```

If Docker is healthy, expected endpoints:

- Flink UI: `http://localhost:8081`
- Model health: `http://localhost:8000/healthz`
- Neo4j Browser: `http://localhost:7474` (`neo4j/password`)
- Prometheus: `http://localhost:9090`
- Grafana: `http://localhost:3000` (`admin/admin123`)

Stop environment:

```powershell
.\scripts\down-dev.ps1 -WithObservability
```

Destroy all local volumes:

```powershell
.\scripts\down-dev.ps1 -WithObservability -PurgeData
```

## 3) Streaming Pipeline

Start PyFlink job:

```powershell
.\scripts\start-streaming-job.ps1
```

Send valid test events:

```powershell
.\scripts\send-test-event.ps1 -Count 3
```

Send invalid test events (for degradation path):

```powershell
.\scripts\send-test-event.ps1 -Count 1 -Invalid
```

Read scored output:

```powershell
.\scripts\read-scored-event.ps1 -MaxMessages 5 -FromBeginning
```

Read scored output with custom timeout:

```powershell
.\scripts\read-scored-event.ps1 -MaxMessages 2 -TimeoutMs 5000
```

Read DLQ output:

```powershell
.\scripts\read-dlq-event.ps1 -MaxMessages 5 -FromBeginning
```

Replay DLQ records back to `risk.events.raw`:

```powershell
.\scripts\replay-dlq-event.ps1 -MaxMessages 20 -FromBeginning
```

Replay options:
- Default replays only recoverable errors: `model_error:*`
- Replay all reasons: `.\scripts\replay-dlq-event.ps1 -IncludeAllReasons`
- Try auto-repair for missing features: `.\scripts\replay-dlq-event.ps1 -IncludeAllReasons -RepairMissingFeatures`
- Replay writes audit records to `.run\replay-dlq-audit.ndjson` (disable with `-NoAudit`)

Read replay audit:

```powershell
.\scripts\read-replay-audit.ps1 -Tail 20
```

DLQ reason stats:

```powershell
.\scripts\dlq-stats.ps1 -MaxMessages 200 -FromBeginning
```

Stop PyFlink job:

```powershell
.\scripts\stop-streaming-job.ps1
```

Run one-shot health check:

```powershell
.\scripts\check-streaming-health.ps1
```

Run end-to-end smoke test (raw -> scored + DLQ assertions):

```powershell
.\scripts\e2e-smoke.ps1
```

Skip alert-rule validation in health check:

```powershell
.\scripts\check-streaming-health.ps1 -SkipAlertRuleCheck
```

`check-streaming-health` also reports the latest replay audit summary (if any).
It also validates local `alert-receiver` health.

Generate one-click acceptance report:

```powershell
.\scripts\generate-acceptance-report.ps1
```

Run quick CI checks (schema contracts + Helm lint + PowerShell parse + security baseline):

```powershell
.\scripts\ci-quick.ps1
```

Run security baseline check only:

```powershell
.\scripts\check-security-baseline.ps1
```

Check model TLS secret health (expiry/type/keys):

```powershell
.\scripts\check-model-tls-secret.ps1 -Namespace fengkong -SecretName model-service-tls -WarningDays 30
```

Strict mode (non-zero exit on critical failures):

```powershell
.\scripts\generate-acceptance-report.ps1 -Strict
```

Require K8s rehearsal to be READY as part of strict acceptance:

```powershell
.\scripts\generate-acceptance-report.ps1 -Strict -RequireK8s
```

Include and require end-to-end smoke in acceptance:

```powershell
.\scripts\generate-acceptance-report.ps1 -Strict -RequireK8s -RunSmoke -RequireSmoke
```

Include and require Flink-on-kind check in acceptance:

```powershell
.\scripts\generate-acceptance-report.ps1 -Strict -RequireK8s -RunFlinkK8sCheck -RequireFlinkK8s
```

Full strict acceptance (compose + model-k8s + kafka-k8s + flink-k8s + both smokes):

```powershell
.\scripts\generate-acceptance-report.ps1 -Strict -RequireK8s -RunKafkaK8sCheck -RequireKafkaK8s -RunFlinkK8sCheck -RequireFlinkK8s -RunObservabilityK8sCheck -RequireObservabilityK8s -RunSecurityBaselineCheck -RequireSecurityBaseline -RunSmoke -RequireSmoke -RunK8sSmoke -RequireK8sSmoke
```

Shortcut:

```powershell
.\scripts\full-acceptance.ps1
```

The script writes timestamped report files to `.run\`:
- `acceptance-report-<timestamp>.md`
- `acceptance-report-<timestamp>.json`

DLQ behavior:
- Every event is still written to `risk.events.scored`.
- Events that are degraded (schema invalid or model call failed) are additionally written to `risk.events.dlq`.
- `replay-dlq-event.ps1` deduplicates by `event_id` in a single replay batch and prints replay summary counters.

## 4) Model API baseline

`POST /v1/predict`

Optional auth:
- If model service env `MODEL_API_KEY` is set, requests must include header `x-api-key: <value>`.
- If `MODEL_API_KEY` is empty (default), endpoint remains open for local dev convenience.
- K8s model-service supports optional HTTPS (`tls.enabled=true`) with a Kubernetes TLS Secret (`tls.crt` / `tls.key`).

Request:

```json
{
  "features": [0.12, 1.8, 3.4]
}
```

Response:

```json
{
  "score": 0.734821,
  "risk_level": "medium",
  "model_version": "dev-xgboost"
}
```

Auth-enabled request example:

```powershell
curl -H "x-api-key: your-key" -H "Content-Type: application/json" -d "{\"features\":[0.12,1.8,3.4]}" http://localhost:8000/v1/predict
```

## 5) Notes

- This setup targets local development and demo, not full production parity.
- `up-dev` starts `model-service` from local `.venv` by default to avoid Docker Hub Python base-image pull failures.
- Flink runtime now uses a custom image with Python and PyFlink installed (`streaming/flink-py/Dockerfile`).
- If Docker Desktop cannot start Linux engine, finish WSL2 setup and reboot:
  - `wsl --install -d Ubuntu`

## 6) Observability verification

After `.\scripts\up-dev.ps1 -WithObservability`, verify:

1. Prometheus targets:
   - Open `http://localhost:9090/targets`
   - Confirm `flink-jobmanager` and `flink-taskmanager` are `UP`
2. Prometheus alerts:
   - Open `http://localhost:9090/alerts`
   - Confirm alert rules are loaded:
     - `FlinkTaskmanagerDown`
     - `ModelServiceDown`
     - `DlqSpike`
     - `HighDegradedRatio`
3. Grafana dashboard:
   - Open `http://localhost:3000`
   - Confirm dashboard `Fengkong Streaming Overview` exists in folder `Fengkong`
4. Streaming metrics:
   - Send test events and confirm throughput panels move
   - Stop model-service temporarily and confirm degraded/model-failure panels increase
   - Confirm `dlq/s` increases when invalid or degraded events occur

## 7) FAQ

- `read-scored-event.ps1` prints `No new messages within xxxxms.`:
  - This is expected when no fresh records arrive before timeout.
  - It is not a runtime error.
- `read-dlq-event.ps1` prints `No new messages within xxxxms.`:
  - This means no new failed/degraded records reached DLQ within timeout.

## 8) Helm Rehearsal (kind)

Helm chart for model-service:

- `deploy/helm/fengkong-model`

Deploy to kind (`fengkong-dev`) with local image build and load:

```powershell
.\scripts\helm-deploy-model.ps1 -BuildImage -CreateKind
```

Weak-network fallback is automatic in `-BuildImage` mode:
- first tries `model-service/Dockerfile` (`python:3.12-slim`)
- if failed and local base image `fengkong/flink-py:1.17.2` exists, falls back to `model-service/Dockerfile.offline`

Disable fallback explicitly:

```powershell
.\scripts\helm-deploy-model.ps1 -BuildImage -NoOfflineFallback
```

If image already exists locally:

```powershell
.\scripts\helm-deploy-model.ps1
```

Enable HTTPS for model-service (requires pre-created TLS secret in namespace `fengkong`):

```powershell
kubectl -n fengkong create secret tls model-service-tls --cert=path\\to\\tls.crt --key=path\\to\\tls.key
.\scripts\helm-deploy-model.ps1 -EnableTls -TlsSecretName model-service-tls
```

After deployment, verify:

```powershell
kubectl get pods,svc -n fengkong -l app.kubernetes.io/instance=fengkong-model
kubectl port-forward -n fengkong svc/fengkong-model 18000:8000
curl http://localhost:18000/healthz
```

Uninstall release:

```powershell
.\scripts\helm-undeploy-model.ps1
```

Run one-shot K8s rehearsal check:

```powershell
.\scripts\check-k8s-rehearsal.ps1
```

Flink Helm chart:

- `deploy/helm/fengkong-flink`
- `deploy/helm/fengkong-kafka`

Deploy Flink to kind:

```powershell
.\scripts\helm-deploy-flink.ps1
```

Deploy Kafka to kind:

```powershell
.\scripts\helm-deploy-kafka.ps1
```

Check Flink-on-kind:

```powershell
.\scripts\check-flink-k8s.ps1
```

Check Kafka-on-kind:

```powershell
.\scripts\check-kafka-k8s.ps1
```

Start/stop streaming job on Flink-on-kind:

```powershell
.\scripts\start-streaming-job-k8s.ps1
.\scripts\stop-streaming-job-k8s.ps1
```

If model auth is enabled, pass API key to Flink job submit:

```powershell
.\scripts\start-streaming-job.ps1 -ModelApiKey your-key
.\scripts\start-streaming-job-k8s.ps1 -ModelApiKey your-key
```

If model-service is HTTPS with self-signed cert, disable TLS verify in Flink client:

```powershell
.\scripts\start-streaming-job-k8s.ps1 -ModelUrl https://fengkong-model.fengkong.svc.cluster.local:8000/v1/predict -ModelTlsVerify false
```

One-click up/down for k8s dev stack:

```powershell
.\scripts\up-k8s-dev.ps1 -WithObservability -RunSmoke
.\scripts\down-k8s-dev.ps1 -WithObservability
```

When model auth is enabled in k8s:

```powershell
.\scripts\up-k8s-dev.ps1 -WithObservability -ModelApiKey your-key -RunSmoke
```

Enable model-service HTTPS in k8s dev:

```powershell
kubectl -n fengkong create secret tls model-service-tls --cert=path\\to\\tls.crt --key=path\\to\\tls.key
.\scripts\up-k8s-dev.ps1 -WithObservability -ModelTlsEnabled -ModelTlsSecretName model-service-tls -ModelTlsVerify false -RunSmoke
```

Rotate model TLS secret and restart deployment:

```powershell
.\scripts\rotate-model-tls-secret.ps1 -Namespace fengkong -ReleaseName fengkong-model -SecretName model-service-tls -CertFile path\\to\\tls.crt -KeyFile path\\to\\tls.key -RunRehearsalCheck
```

Run K8s-only end-to-end smoke (Kafka/Flink/model all in kind path):

```powershell
.\scripts\e2e-smoke-k8s.ps1
```

Notes:
- `e2e-smoke-k8s.ps1` now auto-starts Flink job `pyflink-risk-scoring-k8s` if it is not running.
- Use `-NoEnsureJob` when you want strict "check-only" behavior.

Deploy/check observability on kind:

```powershell
.\scripts\helm-deploy-observability-k8s.ps1
.\scripts\check-observability-k8s.ps1
```

CD-style deploy/rollback scripts (helm atomic + wait):

```powershell
.\scripts\deploy-k8s-stack.ps1 -WithObservability -Strict
.\scripts\rollback-k8s-stack.ps1 -WithObservability -EnsureStreamingJob -Strict
```

Enable baseline NetworkPolicy during deploy:

```powershell
.\scripts\deploy-k8s-stack.ps1 -WithObservability -EnableNetworkPolicy -Strict
```

Optional image override on deploy:

```powershell
.\scripts\deploy-k8s-stack.ps1 -WithObservability -Strict -ModelImageTag dev -FlinkImageTag 1.17.2 -KafkaImageTag 3.8.0
```

Use existing Secret for model env (`envFrom.secretRef`):

```powershell
.\scripts\deploy-k8s-stack.ps1 -WithObservability -Strict -ModelSecretName model-service-env
```

When model auth is enabled, also pass `-ModelApiKey` (or set env `MODEL_API_KEY`) so Flink can call model-service:

```powershell
.\scripts\deploy-k8s-stack.ps1 -WithObservability -Strict -ModelSecretName model-service-env -ModelApiKey your-key
```

Create/update `model-service-env` secret quickly:

```powershell
.\scripts\create-model-env-secret.ps1 -Namespace fengkong -SecretName model-service-env -ModelApiKey your-key
```

Enable model-service HTTPS in deploy script:

```powershell
.\scripts\deploy-k8s-stack.ps1 -WithObservability -Strict -ModelTlsEnabled -ModelTlsSecretName model-service-tls -ModelTlsVerify false
```

Helm security knobs (all 4 charts):
- `serviceAccount.create/name/annotations`
- `rbac.create/rules` (optional, disabled by default)
- `automountServiceAccountToken=false` and hardened `securityContext`
- `networkPolicy.enabled` (optional baseline ingress policy)

Rollback to specific revisions (0 means previous revision):

```powershell
.\scripts\rollback-k8s-stack.ps1 -WithObservability -Strict -ModelRevision 3 -FlinkRevision 8 -KafkaRevision 5 -ObservabilityRevision 1
```

GitHub Actions manual CD:
- Workflow: `.github/workflows/cd-k8s-manual.yml`
- Required secret: `KUBECONFIG_B64` (base64-encoded kubeconfig)
- Optional secret: `MODEL_API_KEY` (passed to Flink job submit when present)
- Optional secrets for TLS rotation in workflow: `MODEL_TLS_CERT_B64`, `MODEL_TLS_KEY_B64`
- Supports manual `deploy` / `rollback`, image tags, strict checks, optional streaming-job ensure, optional baseline NetworkPolicy, optional `model_secret_name`, model API key forwarding, optional model HTTPS (`model_tls_enabled/model_tls_secret_name/model_tls_verify`), and optional TLS secret rotation (`rotate_model_tls_secret/model_tls_warning_days`).

Prepare TLS secrets for workflow (PowerShell):

```powershell
$certB64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes("path\to\tls.crt"))
$keyB64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes("path\to\tls.key"))
# Save as GitHub repository secrets:
# MODEL_TLS_CERT_B64 = $certB64
# MODEL_TLS_KEY_B64  = $keyB64
```

Uninstall Flink release:

```powershell
.\scripts\helm-undeploy-flink.ps1
```

Uninstall Kafka release:

```powershell
.\scripts\helm-undeploy-kafka.ps1
```

Uninstall observability release:

```powershell
.\scripts\helm-undeploy-observability-k8s.ps1
```
