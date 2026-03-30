from __future__ import annotations

import json
import math
import os
import time
import uuid
from datetime import datetime, timezone
from typing import Any, Dict, List, Tuple

import requests
from pyflink.common import SimpleStringSchema
from pyflink.common.typeinfo import Types
from pyflink.common.watermark_strategy import WatermarkStrategy
from pyflink.datastream import StreamExecutionEnvironment
from pyflink.datastream.connectors.kafka import (
    DeliveryGuarantee,
    KafkaOffsetsInitializer,
    KafkaRecordSerializationSchema,
    KafkaSink,
    KafkaSource,
)
from pyflink.datastream.functions import FilterFunction, FlatMapFunction, MapFunction, RuntimeContext

RAW_TOPIC = os.getenv("RAW_TOPIC", "risk.events.raw")
SCORED_TOPIC = os.getenv("SCORED_TOPIC", "risk.events.scored")
DLQ_TOPIC = os.getenv("DLQ_TOPIC", "risk.events.dlq")
BOOTSTRAP_SERVERS = os.getenv("BOOTSTRAP_SERVERS", "kafka:9092")
MODEL_URL = os.getenv("MODEL_URL", "http://host.docker.internal:8000/v1/predict")
MODEL_API_KEY = os.getenv("MODEL_API_KEY", "").strip()
MODEL_TLS_VERIFY_RAW = os.getenv("MODEL_TLS_VERIFY", "true").strip().lower()
MODEL_CA_CERT = os.getenv("MODEL_CA_CERT", "").strip()
MODEL_TIMEOUT_SECONDS = float(os.getenv("MODEL_TIMEOUT_SECONDS", "1.5"))
MODEL_RETRY_TIMES = int(os.getenv("MODEL_RETRY_TIMES", "1"))
MODEL_RETRY_BACKOFF_SECONDS = float(os.getenv("MODEL_RETRY_BACKOFF_SECONDS", "0.2"))
JOB_NAME = os.getenv("FLINK_JOB_NAME", "pyflink-risk-scoring")


class _NoopCounter:
    def inc(self, n: int = 1) -> None:
        return


class _RouteFilter(FilterFunction):
    def __init__(self, route: str):
        self.route = route

    def filter(self, value: Tuple[str, str]) -> bool:
        return value[0] == self.route


class _PayloadSelector(MapFunction):
    def map(self, value: Tuple[str, str]) -> str:
        return value[1]


def _now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


def _sigmoid(x: float) -> float:
    return 1.0 / (1.0 + math.exp(-x))


def _fallback_score(features: List[float]) -> float:
    if not features:
        return 0.5
    mean_value = sum(features) / len(features)
    raw = 0.9 * mean_value
    return _sigmoid(raw)


def _risk_level(score: float) -> str:
    if score >= 0.8:
        return "high"
    if score >= 0.5:
        return "medium"
    return "low"


def _normalize_features(value: Any) -> List[float]:
    if not isinstance(value, list):
        return []

    features: List[float] = []
    for item in value:
        if isinstance(item, (int, float)):
            features.append(float(item))
    return features


def _validate_raw_event(event: Dict[str, Any]) -> Tuple[bool, str]:
    if not isinstance(event, dict):
        return False, "schema_invalid:not_object"

    if not isinstance(event.get("event_id"), str) or not event["event_id"]:
        return False, "schema_invalid:event_id"
    if not isinstance(event.get("ts"), str) or not event["ts"]:
        return False, "schema_invalid:ts"
    if not isinstance(event.get("user_id"), str) or not event["user_id"]:
        return False, "schema_invalid:user_id"
    if not isinstance(event.get("features"), list) or len(event["features"]) == 0:
        return False, "schema_invalid:features"

    for item in event["features"]:
        if not isinstance(item, (int, float)):
            return False, "schema_invalid:features_item"

    if "meta" in event and not isinstance(event["meta"], dict):
        return False, "schema_invalid:meta"

    return True, ""


class RiskScoringFlatMap(FlatMapFunction):
    def open(self, runtime_context: RuntimeContext) -> None:
        noop = _NoopCounter()
        self.processed = noop
        self.success = noop
        self.degraded = noop
        self.failures = noop
        self.dlq = noop

        # PyFlink 1.17 uses get_metrics_group() on StreamingRuntimeContext.
        get_metrics_group = getattr(runtime_context, "get_metrics_group", None)
        if callable(get_metrics_group):
            metric_group = get_metrics_group()
            self.processed = metric_group.counter("processed_total")
            self.success = metric_group.counter("success_total")
            self.degraded = metric_group.counter("degraded_total")
            self.failures = metric_group.counter("model_failures_total")
            self.dlq = metric_group.counter("dlq_total")
        self.session = requests.Session()
        self.model_headers = {"x-api-key": MODEL_API_KEY} if MODEL_API_KEY else None
        if MODEL_CA_CERT:
            self.model_verify = MODEL_CA_CERT
        else:
            self.model_verify = MODEL_TLS_VERIFY_RAW not in ("0", "false", "no", "off")

    def flat_map(self, value: str):
        self.processed.inc()

        try:
            event = json.loads(value)
        except Exception:
            output = self._build_degraded(
                event={},
                error_reason="schema_invalid:json_parse_error",
            )
            self.degraded.inc()
            self.dlq.inc()
            yield ("scored", json.dumps(output, separators=(",", ":")))
            yield (
                "dlq",
                json.dumps(
                    self._build_dlq_record(
                        raw_event=None,
                        raw_payload=value,
                        scored_event=output,
                        error_reason="schema_invalid:json_parse_error",
                    ),
                    separators=(",", ":"),
                ),
            )
            return

        is_valid, reason = _validate_raw_event(event)
        if not is_valid:
            output = self._build_degraded(event=event, error_reason=reason)
            self.degraded.inc()
            self.dlq.inc()
            yield ("scored", json.dumps(output, separators=(",", ":")))
            yield (
                "dlq",
                json.dumps(
                    self._build_dlq_record(
                        raw_event=event,
                        raw_payload=None,
                        scored_event=output,
                        error_reason=reason,
                    ),
                    separators=(",", ":"),
                ),
            )
            return

        features = _normalize_features(event["features"])
        score, risk_level, model_version, err = self._predict(features)

        output = {
            "event_id": event["event_id"],
            "ts": event["ts"],
            "user_id": event["user_id"],
            "features": features,
            "meta": event.get("meta", {}),
            "score": round(score, 6),
            "risk_level": risk_level,
            "model_version": model_version,
            "degraded": bool(err),
        }

        if err:
            output["error_reason"] = err
            self.degraded.inc()
            self.failures.inc()
            self.dlq.inc()
        else:
            self.success.inc()

        yield ("scored", json.dumps(output, separators=(",", ":")))

        if err:
            yield (
                "dlq",
                json.dumps(
                    self._build_dlq_record(
                        raw_event=event,
                        raw_payload=None,
                        scored_event=output,
                        error_reason=err,
                    ),
                    separators=(",", ":"),
                ),
            )

    def _predict(self, features: List[float]) -> Tuple[float, str, str, str]:
        payload = {"features": features}
        last_error = ""

        for attempt in range(MODEL_RETRY_TIMES + 1):
            try:
                response = self.session.post(
                    MODEL_URL,
                    json=payload,
                    headers=self.model_headers,
                    verify=self.model_verify,
                    timeout=MODEL_TIMEOUT_SECONDS,
                )
                if response.status_code >= 400:
                    raise RuntimeError(f"http_{response.status_code}")

                data = response.json()
                score = float(data["score"])
                risk_level = str(data["risk_level"])
                model_version = str(data.get("model_version", "unknown"))
                return score, risk_level, model_version, ""
            except Exception as exc:
                last_error = f"model_error:{type(exc).__name__}"
                if attempt < MODEL_RETRY_TIMES:
                    time.sleep(MODEL_RETRY_BACKOFF_SECONDS)

        fallback = _fallback_score(features)
        return fallback, _risk_level(fallback), "fallback-local", last_error

    def _build_degraded(self, event: Dict[str, Any], error_reason: str) -> Dict[str, Any]:
        features = _normalize_features(event.get("features"))
        score = _fallback_score(features)

        return {
            "event_id": str(event.get("event_id") or f"invalid-{uuid.uuid4()}"),
            "ts": str(event.get("ts") or _now_iso()),
            "user_id": str(event.get("user_id") or "unknown"),
            "features": features,
            "meta": event.get("meta", {}) if isinstance(event.get("meta"), dict) else {},
            "score": round(score, 6),
            "risk_level": _risk_level(score),
            "model_version": "fallback-local",
            "degraded": True,
            "error_reason": error_reason,
        }

    def _build_dlq_record(
        self,
        raw_event: Dict[str, Any] | None,
        raw_payload: str | None,
        scored_event: Dict[str, Any],
        error_reason: str,
    ) -> Dict[str, Any]:
        return {
            "event_id": str(scored_event.get("event_id", f"dlq-{uuid.uuid4()}")),
            "failed_at": _now_iso(),
            "source_topic": RAW_TOPIC,
            "target_topic": SCORED_TOPIC,
            "error_reason": error_reason,
            "raw_event": raw_event,
            "raw_payload": raw_payload,
            "scored_event": scored_event,
        }


def main() -> None:
    env = StreamExecutionEnvironment.get_execution_environment()
    env.set_parallelism(1)
    env.enable_checkpointing(30000)

    source = (
        KafkaSource.builder()
        .set_bootstrap_servers(BOOTSTRAP_SERVERS)
        .set_topics(RAW_TOPIC)
        .set_group_id("pyflink-risk-scoring-group")
        .set_starting_offsets(KafkaOffsetsInitializer.latest())
        .set_value_only_deserializer(SimpleStringSchema())
        .build()
    )

    sink = (
        KafkaSink.builder()
        .set_bootstrap_servers(BOOTSTRAP_SERVERS)
        .set_record_serializer(
            KafkaRecordSerializationSchema.builder()
            .set_topic(SCORED_TOPIC)
            .set_value_serialization_schema(SimpleStringSchema())
            .build()
        )
        .set_delivery_guarantee(DeliveryGuarantee.AT_LEAST_ONCE)
        .build()
    )

    dlq_sink = (
        KafkaSink.builder()
        .set_bootstrap_servers(BOOTSTRAP_SERVERS)
        .set_record_serializer(
            KafkaRecordSerializationSchema.builder()
            .set_topic(DLQ_TOPIC)
            .set_value_serialization_schema(SimpleStringSchema())
            .build()
        )
        .set_delivery_guarantee(DeliveryGuarantee.AT_LEAST_ONCE)
        .build()
    )

    routed_stream = (
        env.from_source(source, WatermarkStrategy.no_watermarks(), "risk-raw-source")
        .flat_map(
            RiskScoringFlatMap(),
            output_type=Types.TUPLE([Types.STRING(), Types.STRING()]),
        )
        .name("risk-score-flat-map")
    )

    (
        routed_stream
        .filter(_RouteFilter("scored"))
        .name("risk-scored-filter")
        .map(_PayloadSelector(), output_type=Types.STRING())
        .name("risk-scored-map")
        .sink_to(sink)
        .name("risk-scored-sink")
    )

    (
        routed_stream
        .filter(_RouteFilter("dlq"))
        .name("risk-dlq-filter")
        .map(_PayloadSelector(), output_type=Types.STRING())
        .name("risk-dlq-map")
        .sink_to(dlq_sink)
        .name("risk-dlq-sink")
    )

    env.execute(JOB_NAME)


if __name__ == "__main__":
    main()
