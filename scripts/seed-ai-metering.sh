#!/usr/bin/env bash
# Seed the AI Metering Service with a demo tenant: one rate table, one
# monthly budget, one budget policy.
#
# Replaces the OpenMeter seed scripts (seed-openmeter.sh / seed-pricing.sh /
# set-balance.sh semantics) on this branch.
#
# Usage:
#   ./scripts/seed-ai-metering.sh [--user openclaw_app] [--limit 5000]
#                                 [--soft] [--model publishers/llm/models/facebook/opt-125m]
#                                 [--input 3] [--output 15]
#
# --soft    adds overage:{} to the policy = soft enforcement (over flag,
#           traffic keeps flowing past the limit). Default: hard (deny).
# Idempotent: lists existing objects and only creates what is missing
# (updates the budget limit if it differs).
set -euo pipefail

NAMESPACE="${NAMESPACE:-metering}"
TENANT="${TENANT:-maas}"
RATE_NAME="${RATE_NAME:-maas-gateway}"
BUDGET_NAME="${BUDGET_NAME:-demo-monthly}"
METERING_USER="${METERING_USER:-openclaw_app}"
LIMIT="${LIMIT:-5000}"
MODEL="${MODEL:-facebook/opt-125m}"
# Second model string for the same model: the MaaS path form. Rate items
# match on a bare {model} key, so both forms price events identically.
MODEL_ALT="${MODEL_ALT:-publishers/llm/models/facebook/opt-125m}"
INPUT_COST="${INPUT_COST:-3}"
OUTPUT_COST="${OUTPUT_COST:-15}"
SOFT=0
RESET_PERIOD=0
LOCAL_PORT="${LOCAL_PORT:-48890}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --user) METERING_USER="$2"; shift 2 ;;
    --limit) LIMIT="$2"; shift 2 ;;
    --model) MODEL="$2"; shift 2 ;;
    --input) INPUT_COST="$2"; shift 2 ;;
    --output) OUTPUT_COST="$2"; shift 2 ;;
    --soft) SOFT=1; shift ;;
    --reset-period) RESET_PERIOD=1; shift ;;
    *) echo "unknown argument: $1" >&2; exit 1 ;;
  esac
done

API="http://127.0.0.1:$LOCAL_PORT"
oc port-forward -n "$NAMESPACE" svc/ai-metering-service "$LOCAL_PORT:8080" >/dev/null 2>&1 &
PF_PID=$!
trap 'kill $PF_PID 2>/dev/null || true' EXIT
for i in $(seq 1 20); do curl -sf "$API/health" >/dev/null && break; sleep 1; done

hdr=(-H "X-Tenant: $TENANT" -H "content-type: application/json")

echo "== rate: $RATE_NAME"
RATE_ID=$(curl -sf "$API/api/v1/rates" "${hdr[@]}" | jq -r --arg n "$RATE_NAME" '.items[] | select(.spec.name==$n) | .metadata.id' | head -1)
if [[ -z "$RATE_ID" ]]; then
  RATE_ID=$(curl -sf -X POST "$API/api/v1/rates" "${hdr[@]}" -d @- <<JSON | jq -r '.metadata.id'
{
  "name": "$RATE_NAME",
  "items": [
    {
      "resource": {"model": "$MODEL"},
      "costs": {"input_tokens": $INPUT_COST, "output_tokens": $OUTPUT_COST}
    },
    {
      "resource": {"model": "$MODEL_ALT"},
      "costs": {"input_tokens": $INPUT_COST, "output_tokens": $OUTPUT_COST}
    }
  ]
}
JSON
)
  echo "created rate $RATE_ID"
else
  # keep the model's costs in sync with the arguments
  curl -sf -X PUT "$API/api/v1/rates/$RATE_ID" "${hdr[@]}" -d @- >/dev/null <<JSON
{
  "name": "$RATE_NAME",
  "items": [
    {
      "resource": {"model": "$MODEL"},
      "costs": {"input_tokens": $INPUT_COST, "output_tokens": $OUTPUT_COST}
    },
    {
      "resource": {"model": "$MODEL_ALT"},
      "costs": {"input_tokens": $INPUT_COST, "output_tokens": $OUTPUT_COST}
    }
  ]
}
JSON
  echo "updated rate $RATE_ID"
fi

echo "== budget: $BUDGET_NAME"
BUDGET_ID=$(curl -sf "$API/api/v1/budgets" "${hdr[@]}" | jq -r --arg n "$BUDGET_NAME" '.items[] | select(.spec.name==$n) | .metadata.id' | head -1)
NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
if [[ -z "$BUDGET_ID" ]]; then
  BUDGET_ID=$(curl -sf -X POST "$API/api/v1/budgets" "${hdr[@]}" -d @- <<JSON | jq -r '.metadata.id'
{
  "name": "$BUDGET_NAME",
  "limit": $LIMIT,
  "period_start": "$NOW",
  "period_duration": "P1M",
  "renewal_type": "drain"
}
JSON
)
  echo "created budget $BUDGET_ID"
else
  # Preserve the existing period anchor on update: re-anchoring to NOW on
  # every seed run silently drops the current period's spend from
  # utilization (events before the new anchor fall outside the period).
  # Pass --reset-period to re-anchor deliberately.
  PERIOD_START="$NOW"
  if [[ $RESET_PERIOD -eq 0 ]]; then
    PERIOD_START=$(curl -sf "$API/api/v1/budgets/$BUDGET_ID" "${hdr[@]}" | jq -r '.spec.period_start')
  fi
  curl -sf -X PUT "$API/api/v1/budgets/$BUDGET_ID" "${hdr[@]}" -d @- >/dev/null <<JSON
{
  "name": "$BUDGET_NAME",
  "limit": $LIMIT,
  "period_start": "$PERIOD_START",
  "period_duration": "P1M",
  "renewal_type": "drain"
}
JSON
  echo "updated budget $BUDGET_ID (limit=$LIMIT)"
fi

echo "== budget policy"
# Overage present ({} = soft) or absent (hard) — null is not a valid value.
# budget_ref/rate_ref resolve by UUID, not by name (code-vs-ADR drift).
POLICY_ID=$(curl -sf "$API/api/v1/budget_policies" "${hdr[@]}" | jq -r --arg b "$BUDGET_ID" '.items[] | select(.spec.budget_ref==$b) | .metadata.id' | head -1)
read -r -d '' BODY <<JSON || true
{
  "budget_ref": "$BUDGET_ID",
  "rate_ref": "$RATE_ID",
  "subjects": [
    {"kind": "user", "name": "$METERING_USER"},
    {"kind": "tenant", "name": "$TENANT"}
  ],
  "deduct_overage": false$([[ $SOFT -eq 1 ]] && echo ',
  "overage": {}')
}
JSON
if [[ -z "$POLICY_ID" ]]; then
  POLICY_ID=$(curl -sf -X POST "$API/api/v1/budget_policies" "${hdr[@]}" -d "$BODY" | jq -r '.metadata.id')
  echo "created policy $POLICY_ID"
else
  curl -sf -X PUT "$API/api/v1/budget_policies/$POLICY_ID" "${hdr[@]}" -d "$BODY" >/dev/null
  echo "updated policy $POLICY_ID"
fi

echo
echo "rate:    $RATE_NAME (models $MODEL / $MODEL_ALT: $INPUT_COST BU/in, $OUTPUT_COST BU/out)"
echo "budget:  $BUDGET_NAME limit $LIMIT BU (P1M, drain, $([[ $SOFT -eq 1 ]] && echo soft || echo hard))"
echo "policy:  subjects user:$METERING_USER tenant:$TENANT"
echo "redis balance check:"
oc exec -n "$NAMESPACE" deploy/ai-metering-redis -- redis-cli --scan --pattern "ai-metering:$TENANT:balance:*" 2>/dev/null | while read -r key; do
  echo "  $key = $(oc exec -n "$NAMESPACE" deploy/ai-metering-redis -- redis-cli get "$key" 2>/dev/null | tr -d '\r')"
done || true
