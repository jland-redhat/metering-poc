#!/usr/bin/env bash
# Prove the OTLP ingest path end to end without Praxis emitting OTLP: post one
# OTLP/HTTP JSON log record in the ODH-ADR-0001 "Consumption Emission" shape to
# the collector, then confirm the collector transformed it into a CloudEvent,
# the AI Metering Service priced it, and the event is visible in /api/v1/usage.
#
# Usage:
#   ./scripts/test-otel-collector.sh [--model <model>] [--user <user>] [--tenant <tenant>]
#
# Scenario: 10 input tokens and 16 output tokens against the seeded
# maas-gateway rate (input_tokens 3, output_tokens 15 BU) = 270 BU. Override
# the token counts with INPUT_TOKENS/OUTPUT_TOKENS and the costs with
# INPUT_COST/OUTPUT_COST if the cluster's rate differs.
#
# Uses the cluster the current oc session is logged into (export KUBECONFIG
# when the session is not the target cluster). Relative usage ranges exclude
# today's events in this service build — a known upstream bug, see
# docs/adr-gap-analysis.md — so the query uses range=custom with
# from=yesterday, to=tomorrow.
#
# Expected output, in order:
#   baseline for model publishers/...: requests=N bu_cost=M
#   POST OTLP/HTTP log to collector :14318 -> HTTP 200
#   usage after event for model ...: requests=N+1 bu_cost=M+270
#   admission flags: ai-metering:maas:admit:... keys (allow, unless the budget
#   was already exhausted)
# The script exits non-zero if the event does not land within ~60s.

set -euo pipefail

NAMESPACE="${NAMESPACE:-metering}"
TENANT="${TENANT:-maas}"
MODEL="${MODEL:-publishers/llm/models/facebook/opt-125m}"
METERING_USER="${METERING_USER:-openclaw_app}"
INPUT_TOKENS="${INPUT_TOKENS:-10}"
OUTPUT_TOKENS="${OUTPUT_TOKENS:-16}"
INPUT_COST="${INPUT_COST:-3}"
OUTPUT_COST="${OUTPUT_COST:-15}"

COLLECTOR_LOCAL_PORT="${COLLECTOR_LOCAL_PORT:-14318}"
SERVICE_LOCAL_PORT="${SERVICE_LOCAL_PORT:-18082}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --model) MODEL="$2"; shift 2 ;;
    --user) METERING_USER="$2"; shift 2 ;;
    --tenant) TENANT="$2"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 1 ;;
  esac
done

EXPECTED_BU=$(( INPUT_TOKENS * INPUT_COST + OUTPUT_TOKENS * OUTPUT_COST ))
REQUEST_ID="otel-test-$(date -u +%s)-$$"
NOW_NANOS="$(date -u +%s%N)"
FROM_DATE="$(date -u -d '1 day ago' +%Y-%m-%d)"
TO_DATE="$(date -u -d '1 day' +%Y-%m-%d)"

COLLECTOR_PF_LOG="$(mktemp)"
SERVICE_PF_LOG="$(mktemp)"
PAYLOAD="$(mktemp)"
cleanup() {
  kill "${COLLECTOR_PF_PID:-}" "${SERVICE_PF_PID:-}" 2>/dev/null || true
  rm -f "$COLLECTOR_PF_LOG" "$SERVICE_PF_LOG" "$PAYLOAD"
}
trap cleanup EXIT

oc port-forward -n "$NAMESPACE" svc/ai-metering-otel-collector \
  "${COLLECTOR_LOCAL_PORT}:4318" >"$COLLECTOR_PF_LOG" 2>&1 &
COLLECTOR_PF_PID=$!
oc port-forward -n "$NAMESPACE" svc/ai-metering-service \
  "${SERVICE_LOCAL_PORT}:8080" >"$SERVICE_PF_LOG" 2>&1 &
SERVICE_PF_PID=$!

API="http://127.0.0.1:${SERVICE_LOCAL_PORT}"
COLLECTOR="http://127.0.0.1:${COLLECTOR_LOCAL_PORT}"
# Wait for BOTH port-forwards. Waiting only for the service API races the
# collector forward (the first POST hit a closed port when the service
# connected first).
for _ in $(seq 1 30); do
  curl -fsS "${API}/health" >/dev/null 2>&1 && break
  sleep 1
done
for _ in $(seq 1 30); do
  if (exec 3<>"/dev/tcp/127.0.0.1/${COLLECTOR_LOCAL_PORT}") 2>/dev/null; then
    exec 3>&-
    break
  fi
  sleep 1
done
if ! (exec 3<>"/dev/tcp/127.0.0.1/${COLLECTOR_LOCAL_PORT}") 2>/dev/null; then
  echo "collector port-forward on ${COLLECTOR_LOCAL_PORT} never came up:" >&2
  cat "$COLLECTOR_PF_LOG" >&2 || true
  exit 1
fi
exec 3>&-

usage_snapshot() {
  curl -fsS -G -H "X-Tenant: ${TENANT}" "${API}/api/v1/usage" \
    --data-urlencode "range=custom" \
    --data-urlencode "from=${FROM_DATE}" \
    --data-urlencode "to=${TO_DATE}" \
    --data-urlencode "group_by=model" \
    --data-urlencode "model=${MODEL}"
}

BASE_JSON="$(usage_snapshot)"
BASE_REQUESTS="$(printf '%s' "$BASE_JSON" | jq '[.data[].requests] | add // 0')"
BASE_BU="$(printf '%s' "$BASE_JSON" | jq '[.data[].bu_cost] | add // 0')"
echo "baseline for model ${MODEL}: requests=${BASE_REQUESTS} bu_cost=${BASE_BU}"

# One OTLP/HTTP JSON log record: body "inference_usage", identity/resource/
# usage attributes exactly as the ADR specifies for Praxis.
cat >"$PAYLOAD" <<JSON
{
  "resourceLogs": [{
    "resource": {
      "attributes": [
        {"key": "service.name", "value": {"stringValue": "praxis-otel-test"}}
      ]
    },
    "scopeLogs": [{
      "scope": {},
      "logRecords": [{
        "timeUnixNano": "${NOW_NANOS}",
        "severityText": "INFO",
        "body": {"stringValue": "inference_usage"},
        "attributes": [
          {"key": "request_id", "value": {"stringValue": "${REQUEST_ID}"}},
          {"key": "identity.user", "value": {"stringValue": "${METERING_USER}"}},
          {"key": "identity.groups", "value": {"arrayValue": {"values": [
            {"stringValue": "engineering"},
            {"stringValue": "ml-team"}
          ]}}},
          {"key": "identity.organization", "value": {"stringValue": "research"}},
          {"key": "identity.tenant", "value": {"stringValue": "${TENANT}"}},
          {"key": "resource.model", "value": {"stringValue": "${MODEL}"}},
          {"key": "usage.input_tokens", "value": {"intValue": "${INPUT_TOKENS}"}},
          {"key": "usage.output_tokens", "value": {"intValue": "${OUTPUT_TOKENS}"}}
        ]
      }]
    }]
  }]
}
JSON

echo "POST OTLP/HTTP log to collector :${COLLECTOR_LOCAL_PORT} (request_id=${REQUEST_ID})"
CODE="$(curl -sS -o /tmp/otel-collector-post.$$.json -w '%{http_code}' \
  -X POST "${COLLECTOR}/v1/logs" \
  -H 'content-type: application/json' \
  --data-binary @"$PAYLOAD")"
echo "collector returned HTTP ${CODE}"

if [[ "${CODE}" != 200 ]]; then
  echo "collector rejected the OTLP payload:" >&2
  cat /tmp/otel-collector-post.$$.json >&2 || true
  echo "collector log:" >&2
  oc logs -n "${NAMESPACE}" deploy/ai-metering-otel-collector -c collector --tail=30 || true
  exit 1
fi
rm -f /tmp/otel-collector-post.$$.json

# Accounting is asynchronous: the collector batches (5s), then the shim posts,
# then the service prices/persists. Poll for the expected delta.
RESULT=""
WANT_REQUESTS=$(( BASE_REQUESTS + 1 ))
WANT_BU=$(( BASE_BU + EXPECTED_BU ))
for _ in $(seq 1 30); do
  RESULT="$(usage_snapshot || true)"
  REQUESTS="$(printf '%s' "$RESULT" | jq '[.data[].requests] | add // 0' 2>/dev/null || echo 0)"
  BU="$(printf '%s' "$RESULT" | jq '[.data[].bu_cost] | add // 0' 2>/dev/null || echo 0)"
  if [[ "${REQUESTS}" -eq "${WANT_REQUESTS}" && "${BU}" -eq "${WANT_BU}" ]]; then
    break
  fi
  sleep 2
done

echo "usage after event for model ${MODEL}: requests=${REQUESTS} bu_cost=${BU} (expected ${WANT_REQUESTS}/${WANT_BU})"
printf '%s\n' "$RESULT" | jq . 2>/dev/null || printf '%s\n' "$RESULT"

echo "shim / collector log lines:"
oc logs -n "${NAMESPACE}" deploy/ai-metering-otel-collector -c cloudevent-shim --tail=10 || true
oc logs -n "${NAMESPACE}" deploy/ai-metering-otel-collector -c collector --tail=10 || true

echo "admission flags in Redis:"
oc exec -n "${NAMESPACE}" deploy/ai-metering-redis -- \
  redis-cli --scan --pattern "ai-metering:${TENANT}:admit:*" || true

if [[ "${REQUESTS}" -ne "${WANT_REQUESTS}" || "${BU}" -ne "${WANT_BU}" ]]; then
  echo "event did not land as expected after ~60s" >&2
  exit 1
fi
echo "OK: OTLP log -> CloudEvent -> priced usage (${EXPECTED_BU} BU)"
