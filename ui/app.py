"""Operator UI for the AI Metering Service PoC.

Replaces the OpenMeter price editor. Serves one management page (rates,
budgets, budget policies, enforcement toggle) and one usage dashboard, backed
by the Metering Service REST API. The browser talks to this app; the app
injects the X-Tenant header and forwards to the service, so the service is
not exposed to the browser directly.

The enforcement toggle and the admission-state debug view proxy the converter
relay (converter/app.py), which owns the flag read and the toggle.

Environment:
  METERING_SERVICE_URL  base URL of the AI Metering Service API
  CONVERTER_URL         base URL of the converter relay
  TENANT_ID             tenant to manage (default: maas)
  PORT                  listen port (default: 8080)
"""

import os

import requests
from flask import Flask, jsonify, render_template, request

METERING_SERVICE_URL = os.environ.get(
    "METERING_SERVICE_URL", "http://ai-metering-service.metering.svc.cluster.local:8080"
).rstrip("/")
CONVERTER_URL = os.environ.get(
    "CONVERTER_URL", "http://ai-metering-converter.metering.svc.cluster.local:6443"
).rstrip("/")
TENANT_ID = os.environ.get("TENANT_ID", "maas")
PORT = int(os.environ.get("PORT", "8080"))

app = Flask(__name__)

# Service paths this app may forward to the Metering Service.
SERVICE_PREFIXES = (
    "/api/v1/rates",
    "/api/v1/catalog-rates",
    "/api/v1/budgets",
    "/api/v1/budget_policies",
    "/api/v1/usage",
    "/api/v1/utilization",
)

# Converter paths this app may forward to the relay.
CONVERTER_PREFIXES = (
    "/api/enforcement",
    "/api/admission-state",
)


class UpstreamError(Exception):
    def __init__(self, message, status=502):
        super().__init__(message)
        self.status = status


def forward(base_url, path, tenant_header=False):
    """Forward the request to an upstream, adding X-Tenant when asked."""
    headers = {"content-type": request.headers.get("content-type", "application/json")}
    if tenant_header:
        headers["X-Tenant"] = TENANT_ID
    try:
        resp = requests.request(
            request.method,
            f"{base_url}{path}",
            params=request.args,
            data=request.get_data(),
            headers=headers,
            timeout=20,
        )
    except requests.RequestException as exc:
        raise UpstreamError(f"cannot reach {base_url}: {exc}") from exc
    return app.response_class(
        resp.content,
        resp.status_code,
        {"content-type": resp.headers.get("content-type", "application/json")},
    )


@app.route("/healthz")
def healthz():
    return jsonify({"ok": True, "tenant": TENANT_ID})


# ---------------------------------------------------------------------------
# Pages
# ---------------------------------------------------------------------------

@app.route("/")
def index():
    return render_template("index.html", tenant=TENANT_ID)


@app.route("/usage")
def usage_page():
    return render_template("usage.html", tenant=TENANT_ID)


# ---------------------------------------------------------------------------
# API proxy
# ---------------------------------------------------------------------------

@app.route("/api/service/<path:path>", methods=["GET", "POST", "PUT", "DELETE"])
def service_proxy(path):
    target = f"/api/v1/{path}"
    if not target.startswith(SERVICE_PREFIXES):
        return jsonify({"error": f"path not allowed: {target}"}), 404
    return forward(METERING_SERVICE_URL, target, tenant_header=True)


@app.route("/api/converter/<path:path>", methods=["GET", "POST"])
def converter_proxy(path):
    target = f"/api/{path}"
    if not target.startswith(CONVERTER_PREFIXES):
        return jsonify({"error": f"path not allowed: {target}"}), 404
    return forward(CONVERTER_URL, target)


# ---------------------------------------------------------------------------
# Grafana adapters
#
# The Infinity datasource (yesoreyeram, 4.1.9 — the newest published) returns
# zero rows for JSON rows carrying nested objects/arrays, which every
# /api/v1/usage row does (usage, dimensions, bu_cost_breakdown). These two
# endpoints serve the same data flattened to primitives so Grafana can parse
# it. Tenant header is injected here, so the datasource does not need one.
# ---------------------------------------------------------------------------

def _service_get(path, params=None):
    resp = requests.get(
        f"{METERING_SERVICE_URL}{path}",
        params=params,
        headers={"X-Tenant": TENANT_ID},
        timeout=20,
    )
    if not resp.ok:
        return None, (resp.content, resp.status_code,
                      {"content-type": resp.headers.get("content-type", "application/json")})
    return resp.json(), None


@app.route("/api/grafana/usage")
def grafana_usage():
    payload, err = _service_get("/api/v1/usage", dict(request.args))
    if err:
        return err
    rows = []
    default_bucket = (payload.get("range") or {}).get("from", "")
    for row in payload.get("data") or []:
        dims = row.get("dimensions") or {}
        flat = {
            "bucket": row.get("bucket") or default_bucket,
            "dimension": ",".join(f"{k}={v}" for k, v in sorted(dims.items())) or "total",
            "requests": row.get("requests", 0),
            "bu_cost": row.get("bu_cost", 0),
        }
        for key, value in (row.get("usage") or {}).items():
            flat[key] = value
        rows.append(flat)
    return jsonify(rows)


@app.route("/api/grafana/utilization")
def grafana_utilization():
    payload, err = _service_get("/api/v1/utilization")
    if err:
        return err
    rows = []
    for item in payload.get("items") or []:
        period = item.get("period") or {}
        rows.append({
            "budget_name": item.get("budget_name", ""),
            "limit": item.get("limit", 0),
            "opening": item.get("opening", 0),
            "spent": item.get("spent", 0),
            "remaining": item.get("remaining", 0),
            "overage": item.get("overage", 0),
            "burn_rate": item.get("burn_rate") if item.get("burn_rate") is not None else 0,
            "period_start": period.get("start", ""),
            "period_end": period.get("end", ""),
            "projected_exhaustion": item.get("projected_exhaustion") or "",
        })
    return jsonify(rows)


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=PORT)
