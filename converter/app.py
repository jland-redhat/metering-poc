"""Converter relay: praxis external_metering CloudEvents -> AI Metering Service.

The MaaS gateway's praxis ``external_metering`` filter emits a CloudEvent 1.0
of type ``inference.tokens.used`` (source ``maas-gateway``, subject = the
authenticated identity, data = model + token counts) and, before each request,
checks the subject's balance with
``GET /api/v1/subjects/{subject}/entitlements/{feature}/value`` expecting an
OpenMeter-shaped ``hasAccess`` answer.

This relay sits where the old OpenMeter relay sat (port 6443 — the only port
the payload-processing NetworkPolicy lets ExtProc reach) and:

1. reshapes the emitted CloudEvent into the AI Metering Service's
   ``io.opendatahub.aigateway.usage.v1`` shape and POSTs it to ``/api/v1/events``;
2. answers the pre-request balance check by reading the admission flags the
   Metering Service writes to Redis (``ai-metering:{tenant}:admit:*``),
   folding them most-restrictively — the same read contract the Rust
   admission crate gives Praxis (metering-admission/src/admission/keys.rs).
   Known limitation: the check request carries no model/resource and no
   groups, so the relay scans the subject's user-level flags and the tenant
   flag across all resources; group-subject policies cannot be honored at
   check time.
3. keeps the enforcement toggle from the old PoC: when enforcement is off the
   balance check always answers ``hasAccess: true`` so traffic keeps flowing
   while usage is still metered.

Environment:
  METERING_SERVICE_URL  base URL of the AI Metering Service API
  REDIS_URL             Redis URL (admission flags + balances)
  TENANT_ID             tenant the gateway serves (default: maas)
  PORT                  listen port (default: 6443)
"""

import hashlib
import os
import threading
from datetime import datetime, timezone

import redis
import requests
from flask import Flask, jsonify, request

METERING_SERVICE_URL = os.environ.get(
    "METERING_SERVICE_URL", "http://ai-metering-service.metering.svc.cluster.local:8080"
).rstrip("/")
REDIS_URL = os.environ.get("REDIS_URL", "redis://ai-metering-redis.metering.svc.cluster.local:6379/0")
TENANT_ID = os.environ.get("TENANT_ID", "maas")
PORT = int(os.environ.get("PORT", "6443"))

USAGE_EVENT_TYPE = "io.opendatahub.aigateway.usage.v1"

# Fold order mirrors the admission crate: deny beats over beats allow, and an
# absent key contributes nothing (no budget applies).
FOLD = {"allow": 0, "over": 1, "deny": 2}

app = Flask(__name__)

_enforce_lock = threading.Lock()
_enforce = os.environ.get("ENFORCE_DEFAULT", "on").lower() not in ("off", "false", "0")


def service_api(method, path, body=None, params=None):
    """Call the Metering Service. Management endpoints need X-Tenant."""
    resp = requests.request(
        method,
        f"{METERING_SERVICE_URL}{path}",
        json=body,
        params=params,
        headers={"X-Tenant": TENANT_ID, "content-type": "application/json"},
        timeout=15,
    )
    return resp


# ---------------------------------------------------------------------------
# Admission flag read (port of metering-admission/src/admission/keys.rs)
# ---------------------------------------------------------------------------

def _escape(s):
    """One-pass escape of \\, = and | — mirrors Go strings.NewReplacer."""
    return s.replace("\\", "\\\\").replace("=", "\\=").replace("|", "\\|")


def resource_hash(resource):
    """SHA-256 of sorted escape(k)=escape(v) pairs joined by |, first 8 bytes hex."""
    keys = sorted(resource)
    seq = "|".join(f"{_escape(k)}={_escape(str(resource[k]))}" for k in keys)
    return hashlib.sha256(seq.encode()).hexdigest()[:16]


def scan_admission_flags(user):
    """Every admission flag key/value for the user and the tenant, all resources.

    The balance-check request carries no resource, so unlike the crate (which
    hashes one resource per read) this scans the key prefixes across all
    resource hashes and folds everything.
    """
    r = redis.Redis.from_url(REDIS_URL, decode_responses=True)
    prefixes = [
        f"ai-metering:{TENANT_ID}:admit:user:{user}:*",
        f"ai-metering:{TENANT_ID}:admit:tenant:{TENANT_ID}:*",
    ]
    found = {}
    for pattern in prefixes:
        cursor = 0
        while True:
            cursor, keys = r.scan(cursor=cursor, match=pattern, count=200)
            if keys:
                values = r.mget(keys)
                found.update(dict(zip(keys, values)))
            if cursor == 0:
                break
    return found


def fold_flags(flags):
    """Most-restrictive value across flags; empty = allow (no budget applies)."""
    best = "allow"
    for value in flags.values():
        if value in FOLD and FOLD[value] > FOLD[best]:
            best = value
    return best


# ---------------------------------------------------------------------------
# Event conversion
# ---------------------------------------------------------------------------

@app.route("/healthz")
def healthz():
    return jsonify({"ok": True, "tenant": TENANT_ID})


@app.route("/meter", methods=["POST"])
@app.route("/api/v1/events", methods=["POST"])
def convert_event():
    """Reshape a praxis inference.tokens.used CloudEvent and forward it."""
    ce = request.get_json(silent=True) or {}
    data = ce.get("data") or {}

    usage = {}
    if data.get("prompt_tokens") is not None:
        usage["input_tokens"] = data["prompt_tokens"]
    if data.get("completion_tokens") is not None:
        usage["output_tokens"] = data["completion_tokens"]
    if data.get("total_tokens") is not None and not usage:
        # Fallback for events that only carry a total.
        usage["input_tokens"] = data["total_tokens"]

    identity = {
        "user": ce.get("subject") or data.get("user") or "unknown",
        "tenant": TENANT_ID,
    }
    if data.get("groups"):
        identity["groups"] = data["groups"]
    if data.get("organization"):
        identity["organization"] = data["organization"]

    new_ce = {
        "specversion": "1.0",
        "id": ce.get("id"),
        "source": ce.get("source", "maas-gateway"),
        "type": USAGE_EVENT_TYPE,
        # usage.timestamp is NOT NULL in the ledger — default to now.
        "time": ce.get("time") or datetime.now(timezone.utc).isoformat(),
        "datacontenttype": "application/json",
        "data": {
            "request_id": ce.get("id"),
            "identity": identity,
            # Only the model dimension: gateway model strings (e.g.
            # publishers/llm/models/facebook/opt-125m) never match catalog
            # provider names, so seeded rate items use a bare {model: ...}
            # resource map and the event must not carry extra dimensions.
            "resource": {"model": data.get("model", "unknown")},
            "usage": usage,
        },
    }

    try:
        resp = requests.post(
            f"{METERING_SERVICE_URL}/api/v1/events", json=new_ce, timeout=15
        )
    except requests.RequestException as exc:
        app.logger.error("cannot reach metering service: %s", exc)
        return jsonify({"error": f"cannot reach metering service: {exc}"}), 502
    return resp.content, resp.status_code, {"content-type": resp.headers.get(
        "content-type", "application/json")}


# ---------------------------------------------------------------------------
# Pre-request balance check (praxis external_metering filter contract)
# ---------------------------------------------------------------------------

@app.route("/api/v1/subjects/<subject>/entitlements/<feature>/value")
def balance_check(subject, feature):
    """Answer the filter's balance check from the Redis admission flags."""
    with _enforce_lock:
        enforce = _enforce
    if not enforce:
        return jsonify({"balance": 0, "usage": 0, "overage": 0, "hasAccess": True})

    try:
        flags = scan_admission_flags(subject)
    except redis.RedisError as exc:
        # Redis unreachable: fail open, matching the filter's fail_open config
        # and the ADR's cost-control-not-security-boundary stance.
        app.logger.warning("redis unreachable, admitting: %s", exc)
        return jsonify({"balance": 0, "usage": 0, "overage": 0, "hasAccess": True})

    folded = fold_flags(flags)

    # Display-only balance/usage/overage: sum the tenant's budget utilization.
    balance = usage_total = overage = 0
    try:
        resp = service_api("GET", "/api/v1/utilization")
        if resp.ok:
            rows = resp.json().get("items") or []
            for row in rows:
                remaining = row.get("remaining")
                if isinstance(remaining, (int, float)):
                    balance += remaining
                    overage += max(0, -remaining)
                spent = row.get("spent")
                if isinstance(spent, (int, float)):
                    usage_total += spent
    except requests.RequestException as exc:
        app.logger.warning("utilization fetch failed: %s", exc)

    return jsonify({
        "balance": balance,
        "usage": usage_total,
        "overage": overage,
        "hasAccess": folded != "deny",
        "admission": folded,
    })


# ---------------------------------------------------------------------------
# Enforcement toggle + debug
# ---------------------------------------------------------------------------

def _enforcement_state():
    with _enforce_lock:
        enforce = _enforce
    return {"enforce": enforce, "tenant": TENANT_ID}


@app.route("/api/enforcement", methods=["GET"])
def get_enforcement():
    return jsonify(_enforcement_state())


@app.route("/api/enforcement", methods=["POST"])
def set_enforcement():
    payload = request.get_json(silent=True) or {}
    if "enforce" not in payload:
        return jsonify({"error": 'body must be {"enforce": true|false}'}), 400
    with _enforce_lock:
        _enforce = bool(payload["enforce"])
    return jsonify(_enforcement_state())


@app.route("/api/admission-state")
def admission_state():
    """Debug/UI: folded admission state plus raw flag keys for a user."""
    user = request.args.get("user", "")
    if not user:
        return jsonify({"error": "user query parameter required"}), 400
    try:
        flags = scan_admission_flags(user)
    except redis.RedisError as exc:
        return jsonify({"error": f"redis unreachable: {exc}"}), 502
    return jsonify({
        "tenant": TENANT_ID,
        "user": user,
        "folded": fold_flags(flags),
        "flags": flags,
    })


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=PORT)
