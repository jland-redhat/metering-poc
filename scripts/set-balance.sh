#!/usr/bin/env bash
# Set (or list) the demo budget's BU limit in the AI Metering Service.
#
# A budget PUT re-derives the Redis balance and admission flags from the
# ledger, so raising the limit immediately lifts a deny — that is the
# "top up the wallet" demo move.
#
# Usage:
#   ./scripts/set-balance.sh --limit 5000        # set demo-monthly limit
#   ./scripts/set-balance.sh --budget <name> --limit 200
#   ./scripts/set-balance.sh --list              # budgets + utilization
#
# Port-forwards svc/ai-metering-service; needs only a valid oc session.
set -euo pipefail

NAMESPACE="${NAMESPACE:-metering}"
TENANT="${TENANT:-maas}"
BUDGET_NAME="${BUDGET_NAME:-demo-monthly}"
LOCAL_PORT="${LOCAL_PORT:-48891}"
LIMIT=""
LIST=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --budget) BUDGET_NAME="$2"; shift 2 ;;
    --limit) LIMIT="$2"; shift 2 ;;
    --list) LIST=1; shift ;;
    *) echo "unknown argument: $1" >&2; exit 1 ;;
  esac
done

API="http://127.0.0.1:$LOCAL_PORT"
PF_LOG="$(mktemp)"
oc port-forward -n "$NAMESPACE" svc/ai-metering-service "$LOCAL_PORT:8080" >"$PF_LOG" 2>&1 &
PF_PID=$!
trap 'kill $PF_PID 2>/dev/null || true' EXIT

for i in $(seq 1 20); do
  curl -sf "$API/health" >/dev/null 2>&1 && break
  sleep 1
done
if ! curl -sf "$API/health" >/dev/null; then
  echo "Metering Service API did not become reachable on ${API}" >&2
  exit 1
fi

hdr=(-H "X-Tenant: $TENANT" -H "content-type: application/json")

BUDGET_ID=$(curl -sf "$API/api/v1/budgets" "${hdr[@]}" | jq -r --arg n "$BUDGET_NAME" '.items[] | select(.spec.name==$n) | .metadata.id' | head -1)
if [[ -z "$BUDGET_ID" ]]; then
  echo "budget '$BUDGET_NAME' not found — run ./scripts/seed-ai-metering.sh first" >&2
  exit 1
fi

if [[ $LIST -eq 1 ]]; then
  echo "budgets (X-Tenant: $TENANT):"
  curl -sf "$API/api/v1/utilization" "${hdr[@]}" | jq -r '.items[] | "- \(.budget_name): limit=\(.limit) opening=\(.opening) spent=\(.spent) remaining=\(.remaining) overage=\(.overage) burn=\(.burn_rate // "n/a")/day exhaustion=\(.projected_exhaustion // "none")"'
  exit 0
fi

if [[ -z "$LIMIT" ]]; then
  echo "nothing to do: pass --limit <BU> or --list" >&2
  exit 1
fi

# Read the current spec, replace the limit, PUT it back.
SPEC=$(curl -sf "$API/api/v1/budgets/$BUDGET_ID" "${hdr[@]}" | jq '.spec')
NEW_SPEC=$(jq --argjson l "$LIMIT" '.limit = $l' <<<"$SPEC")
curl -sf -X PUT "$API/api/v1/budgets/$BUDGET_ID" "${hdr[@]}" -d "$NEW_SPEC" >/dev/null
echo "budget $BUDGET_NAME limit set to $LIMIT BU"
curl -sf "$API/api/v1/budgets/$BUDGET_ID/utilization" "${hdr[@]}" | \
  jq -r '"utilization: opening=\(.opening) spent=\(.spent) remaining=\(.remaining) overage=\(.overage)"'
