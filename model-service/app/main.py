from __future__ import annotations

import math
import os
from pathlib import Path
from typing import List

import xgboost as xgb
from fastapi import FastAPI, Header, HTTPException
from pydantic import BaseModel, Field
from starlette_exporter import PrometheusMiddleware, handle_metrics


class PredictRequest(BaseModel):
    features: List[float] = Field(..., min_length=1)


class PredictResponse(BaseModel):
    score: float
    risk_level: str
    model_version: str


app = FastAPI(title="fengkong-model-service", version="0.1.0")
app.add_middleware(PrometheusMiddleware, app_name="fengkong_model_service")
app.add_route("/metrics", handle_metrics)

MODEL_VERSION = os.getenv("MODEL_VERSION", "dev-xgboost")
MODEL_PATH = Path(os.getenv("MODEL_PATH", "/app/model/model.json"))
MODEL_API_KEY = os.getenv("MODEL_API_KEY", "").strip()
MODEL: xgb.Booster | None = None


def _load_model() -> None:
    global MODEL
    if MODEL_PATH.exists():
        booster = xgb.Booster()
        booster.load_model(str(MODEL_PATH))
        MODEL = booster


def _sigmoid(x: float) -> float:
    return 1.0 / (1.0 + math.exp(-x))


def _fallback_score(features: List[float]) -> float:
    mean_value = sum(features) / len(features)
    raw = 0.9 * mean_value
    return _sigmoid(raw)


def _risk_level(score: float) -> str:
    if score >= 0.8:
        return "high"
    if score >= 0.5:
        return "medium"
    return "low"


def _verify_api_key(x_api_key: str | None) -> None:
    if not MODEL_API_KEY:
        return

    if x_api_key != MODEL_API_KEY:
        raise HTTPException(status_code=401, detail="unauthorized")


@app.on_event("startup")
def _on_startup() -> None:
    _load_model()


@app.get("/healthz")
def healthz() -> dict:
    return {
        "status": "ok",
        "model_loaded": MODEL is not None,
        "model_version": MODEL_VERSION,
        "auth_enabled": bool(MODEL_API_KEY),
    }


@app.post("/v1/predict", response_model=PredictResponse)
def predict(req: PredictRequest, x_api_key: str | None = Header(default=None)) -> PredictResponse:
    _verify_api_key(x_api_key)

    if MODEL is not None:
        matrix = xgb.DMatrix([req.features])
        score = float(MODEL.predict(matrix)[0])
    else:
        score = _fallback_score(req.features)

    return PredictResponse(
        score=round(score, 6),
        risk_level=_risk_level(score),
        model_version=MODEL_VERSION,
    )
