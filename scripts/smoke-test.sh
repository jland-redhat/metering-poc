#!/usr/bin/env bash
# Send one inference request through the MaaS gateway and confirm the usage
# event reached the AI Metering Service (via the converter relay) and the
# admission flags landed in Redis.
#
# Usage:
#   MAAS_API_KEY=<key> ./scripts/smoke-test.sh [--model publishers/llm/models/facebook/opt-125m]
#
# If MAAS_API_KEY is unset the script uses the current oc session token
# (oc whoami -t), which the gateway accepts for cluster users.
#
# Uses the cluster the current oc session is logged into; GATEWAY_URL must
# match it (override with GATEWAY_URL=... for a different gateway).

set -euo pipefail

GATEWAY_URL="${GATEWAY_URL:-https://rh-ai.apps.rosa.client-2.j1cn.p3.openshiftapps.com}"
MODEL="${MODEL:-publishers/llm/models/facebook/opt-125m}"
NAMESPACE="${NAMESPACE:-metering}"
TENANT="${TENANT:-maas}"
LOCAL_PORT="${LOCAL_PORT:-48892}"
EXTPROC_NAMESPACE="${EXTPROC_NAMESPACE:-openshift-ingress}"
EXTPROC_DEPLOYMENT="${EXTPROC_DEPLOYMENT:-payload-processing}"

if [[ -z "${MAAS_API_KEY:-}" ]]; then
  MAAS_API_KEY="$(oc whoami -t)"
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --model) MODEL="$2"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 1 ;;
  esac
done

echo "Sending chat completion through MaaS"
response=$(curl -skS -w '\n%{http_code}' -X POST "${GATEWAY_URL}/v1/chat/completions" \
  -H "Authorization: Bearer ${MAAS_API_KEY}" \
  -H 'Content-Type: application/json' \
  -d "{
    \"model\": \"${MODEL}\",
    \"messages\": [{\"role\": \"user\", \"content\": \"Say hello in five words.\"}],
    \"max_tokens\": 32
  }")

body=$(printf '%s' "${response}" | head -n -1)
code=$(printf '%s' "${response}" | tail -n 1)
echo "Gateway returned HTTP ${code}"
printf '%s\n' "${body}" | head -c 2000
echo

if [[ "${code}" != 2* ]]; then
  echo "request failed; metering is fail-open, so check the ExtProc logs" >&2
  oc logs -n "${EXTPROC_NAMESPACE}" "deploy/${EXTPROC_DEPLOYMENT}" --tail=50 || true
  exit 1
fi

PF_LOG="$(mktemp)"
oc port-forward -n "${NAMESPACE}" svc/ai-metering-service "${LOCAL_PORT}:8080" >"${PF_LOG}" 2>&1 &
PF_PID=$!
trap 'kill ${PF_PID} 2>/dev/null || true; rm -f "${PF_LOG}"' EXIT

for _ in $(seq 1 30); do
  curl -fsS "http://127.0.0.1:${LOCAL_PORT}/health" >/dev/null 2>&1 && break
  sleep 1
done

echo "Querying usage (group_by=model)"
# Relative ranges (24h/7d/...) exclude today's events in this build: the
# window's `to` boundary is exclusive at today's midnight (see
# docs/adr-gap-analysis.md). Use custom with to = tomorrow.
FROM_DATE="$(date -u -d '1 day ago' +%Y-%m-%d)"
TO_DATE="$(date -u -d '1 day' +%Y-%m-%d)"
# Accounting is asynchronous: the event must settle (price + persist + flag
# write) before it shows up here — poll for it.
result=""
for _ in $(seq 1 30); do
  result=$(curl -fsS -H "X-Tenant: ${TENANT}" \
    "http://127.0.0.1:${LOCAL_PORT}/api/v1/usage?range=custom&from=${FROM_DATE}&to=${TO_DATE}&group_by=model" || true)
  printf '%s' "${result}" | jq -e --arg m "$MODEL" \
    '.data[] | select(.dimensions.model==$m) | select(.requests >= 1)' >/dev/null 2>&1 && break
  sleep 2
done
printf '%s\n' "${result}" | jq . 2>/dev/null || printf '%s\n' "${result}"

echo "Admission flags in Redis:"
oc exec -n "${NAMESPACE}" deploy/ai-metering-redis -- \
  redis-cli --scan --pattern "ai-metering:${TENANT}:admit:*" || true

echo "Converter log lines:"
oc logs -n "${NAMESPACE}" deploy/ai-metering-converter --tail=30 || true

echo "ExtProc metering log lines:"
oc logs -n "${EXTPROC_NAMESPACE}" "deploy/${EXTPROC_DEPLOYMENT}" --tail=200 \
  | grep -i 'meter' || true
