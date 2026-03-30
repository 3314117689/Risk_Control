from __future__ import annotations

import json
import math
import os
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any


MODEL_VERSION = os.getenv("MODEL_VERSION", "dev-xgboost")
HOST = os.getenv("HOST", "0.0.0.0")
PORT = int(os.getenv("PORT", "8000"))

REQUEST_TOTAL = 0
REQUEST_OK = 0
REQUEST_BAD = 0
REQUEST_ERR = 0


def _sigmoid(x: float) -> float:
    return 1.0 / (1.0 + math.exp(-x))


def _fallback_score(features: list[float]) -> float:
    mean_value = sum(features) / len(features)
    return _sigmoid(0.9 * mean_value)


def _risk_level(score: float) -> str:
    if score >= 0.8:
        return "high"
    if score >= 0.5:
        return "medium"
    return "low"


def _inc(counter: str) -> None:
    global REQUEST_TOTAL, REQUEST_OK, REQUEST_BAD, REQUEST_ERR
    REQUEST_TOTAL += 1
    if counter == "ok":
        REQUEST_OK += 1
    elif counter == "bad":
        REQUEST_BAD += 1
    else:
        REQUEST_ERR += 1


class Handler(BaseHTTPRequestHandler):
    server_version = "fengkong-offline-model/0.1"

    def log_message(self, fmt: str, *args: Any) -> None:
        return

    def _write_json(self, code: int, payload: dict[str, Any]) -> None:
        body = json.dumps(payload, ensure_ascii=True).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _write_text(self, code: int, text: str, content_type: str = "text/plain; version=0.0.4") -> None:
        body = text.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        if self.path == "/healthz":
            self._write_json(
                HTTPStatus.OK,
                {
                    "status": "ok",
                    "model_loaded": False,
                    "model_version": MODEL_VERSION,
                },
            )
            return

        if self.path == "/metrics":
            metrics = (
                "# HELP model_requests_total Total predict requests.\n"
                "# TYPE model_requests_total counter\n"
                f'model_requests_total{{status="all"}} {REQUEST_TOTAL}\n'
                f'model_requests_total{{status="ok"}} {REQUEST_OK}\n'
                f'model_requests_total{{status="bad_request"}} {REQUEST_BAD}\n'
                f'model_requests_total{{status="error"}} {REQUEST_ERR}\n'
            )
            self._write_text(HTTPStatus.OK, metrics)
            return

        self._write_json(HTTPStatus.NOT_FOUND, {"detail": "not_found"})

    def do_POST(self) -> None:
        if self.path != "/v1/predict":
            self._write_json(HTTPStatus.NOT_FOUND, {"detail": "not_found"})
            return

        try:
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length)
            payload = json.loads(raw.decode("utf-8"))
            features = payload.get("features")
            if not isinstance(features, list) or len(features) == 0:
                raise ValueError("features must be a non-empty array")

            numeric_features: list[float] = []
            for v in features:
                if isinstance(v, (int, float)):
                    numeric_features.append(float(v))
                else:
                    raise ValueError("features must contain only numbers")

            score = round(_fallback_score(numeric_features), 6)
            _inc("ok")
            self._write_json(
                HTTPStatus.OK,
                {
                    "score": score,
                    "risk_level": _risk_level(score),
                    "model_version": MODEL_VERSION,
                },
            )
        except ValueError as e:
            _inc("bad")
            self._write_json(HTTPStatus.BAD_REQUEST, {"detail": str(e)})
        except Exception:
            _inc("err")
            self._write_json(HTTPStatus.INTERNAL_SERVER_ERROR, {"detail": "internal_error"})


def main() -> None:
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    server.serve_forever()


if __name__ == "__main__":
    main()
