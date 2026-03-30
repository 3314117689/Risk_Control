#!/usr/bin/env python3
"""Contract tests for Fengkong JSON schemas."""

from __future__ import annotations

import json
import sys
from pathlib import Path

from jsonschema import Draft202012Validator
from referencing import Registry, Resource


def load_schema(path: Path) -> dict:
    data = json.loads(path.read_text(encoding="utf-8"))
    Draft202012Validator.check_schema(data)
    return data


def run() -> int:
    repo_root = Path(__file__).resolve().parents[1]
    schema_paths = [
        repo_root / "schemas" / "risk.events.raw.schema.json",
        repo_root / "schemas" / "risk.events.scored.schema.json",
        repo_root / "schemas" / "risk.events.dlq.schema.json",
    ]

    schemas: dict[str, dict] = {}
    for schema_path in schema_paths:
        schema = load_schema(schema_path)
        schema_id = schema.get("$id")
        if not schema_id:
            print(f"[FAIL] missing $id: {schema_path}")
            return 1
        schemas[schema_id] = schema

    registry = Registry()
    for schema_id, schema in schemas.items():
        registry = registry.with_resource(schema_id, Resource.from_contents(schema))

    cases = [
        (
            "raw-valid",
            "https://fengkong.local/schemas/risk.events.raw.schema.json",
            {
                "event_id": "evt-1",
                "ts": "2026-03-30T00:00:00Z",
                "user_id": "u-1",
                "features": [0.1, 0.2, 0.3],
                "meta": {"source": "ci"},
            },
            True,
        ),
        (
            "raw-invalid-missing-features",
            "https://fengkong.local/schemas/risk.events.raw.schema.json",
            {
                "event_id": "evt-2",
                "ts": "2026-03-30T00:00:00Z",
                "user_id": "u-2",
            },
            False,
        ),
        (
            "scored-valid",
            "https://fengkong.local/schemas/risk.events.scored.schema.json",
            {
                "event_id": "evt-3",
                "ts": "2026-03-30T00:00:00Z",
                "user_id": "u-3",
                "score": 0.77,
                "risk_level": "medium",
                "model_version": "dev-xgboost",
                "degraded": False,
                "meta": {"source": "ci"},
            },
            True,
        ),
        (
            "scored-invalid-risk-level",
            "https://fengkong.local/schemas/risk.events.scored.schema.json",
            {
                "event_id": "evt-4",
                "ts": "2026-03-30T00:00:00Z",
                "user_id": "u-4",
                "score": 0.20,
                "risk_level": "critical",
                "model_version": "dev-xgboost",
            },
            False,
        ),
        (
            "dlq-valid",
            "https://fengkong.local/schemas/risk.events.dlq.schema.json",
            {
                "event_id": "evt-5",
                "failed_at": "2026-03-30T00:00:00Z",
                "source_topic": "risk.events.raw",
                "target_topic": "risk.events.scored",
                "error_reason": "schema_invalid:features",
                "raw_event": None,
                "raw_payload": '{"event_id":"evt-5"}',
                "scored_event": {
                    "event_id": "evt-5",
                    "ts": "2026-03-30T00:00:00Z",
                    "user_id": "u-5",
                    "score": 0.50,
                    "risk_level": "medium",
                    "model_version": "dev-xgboost",
                    "degraded": True,
                    "error_reason": "schema_invalid:features",
                },
            },
            True,
        ),
    ]

    failures = 0
    for name, schema_id, instance, should_pass in cases:
        validator = Draft202012Validator(schemas[schema_id], registry=registry)
        errors = sorted(validator.iter_errors(instance), key=lambda err: list(err.path))
        passed = len(errors) == 0

        if passed == should_pass:
            print(f"[PASS] {name}")
            continue

        failures += 1
        if errors:
            print(f"[FAIL] {name}: {errors[0].message}")
        else:
            print(f"[FAIL] {name}: expected validation failure but got success")

    if failures == 0:
        print("Result: READY")
        return 0

    print(f"Result: PARTIAL ({failures} failures)")
    return 1


if __name__ == "__main__":
    raise SystemExit(run())
