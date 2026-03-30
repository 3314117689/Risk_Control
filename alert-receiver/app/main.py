from __future__ import annotations

import json
import os
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from fastapi import FastAPI, Request

app = FastAPI(title="fengkong-alert-receiver", version="0.1.0")

ALERT_LOG_PATH = Path(os.getenv("ALERT_LOG_PATH", ".run/alert-receiver-events.ndjson"))


def _now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


def _append_records(payload: Any) -> int:
    ALERT_LOG_PATH.parent.mkdir(parents=True, exist_ok=True)

    entries = payload if isinstance(payload, list) else [payload]
    count = 0
    with ALERT_LOG_PATH.open("a", encoding="utf-8") as f:
        for item in entries:
            record = {
                "received_at": _now_iso(),
                "alert": item,
            }
            f.write(json.dumps(record, separators=(",", ":"), ensure_ascii=True) + "\n")
            count += 1
    return count


@app.get("/healthz")
def healthz() -> dict[str, str]:
    return {
        "status": "ok",
        "log_path": str(ALERT_LOG_PATH),
    }


@app.post("/alerts")
async def alerts(request: Request) -> dict[str, Any]:
    payload = await request.json()
    written = _append_records(payload)
    return {
        "status": "ok",
        "written": written,
    }
