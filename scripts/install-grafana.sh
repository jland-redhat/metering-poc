#!/usr/bin/env bash
# Install Grafana for the AI Metering Service PoC.
#
# Creates the admin Secret if absent, renders the dashboard JSON into its
# ConfigMap, and applies the Deployment/Service/Route. Viewers are anonymous
# (PoC only); the admin password is random and printed once at the end.
#
# Usage: ./scripts/install-grafana.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAMESPACE="${NAMESPACE:-metering}"

if ! oc get secret -n "$NAMESPACE" grafana-admin >/dev/null 2>&1; then
  PASSWORD="$(head -c 18 /dev/urandom | base64 | tr -d '/+=' | head -c 20)"
  oc create secret generic -n "$NAMESPACE" grafana-admin \
    --from-literal=password="$PASSWORD"
  echo "created grafana-admin secret"
else
  PASSWORD="(existing secret retained)"
fi

echo "== rendering dashboard ConfigMap"
oc create configmap -n "$NAMESPACE" grafana-dashboard-metering \
  --from-file=metering.json="$REPO_ROOT/deploy/grafana/dashboard-metering.json" \
  --dry-run=client -o yaml | oc apply -f -

oc apply -f "$REPO_ROOT/deploy/grafana/provisioning.yaml"
oc apply -f "$REPO_ROOT/deploy/grafana/grafana.yaml"
oc rollout status -n "$NAMESPACE" deploy/grafana --timeout=300s

echo
echo "Grafana: https://$(oc get route -n "$NAMESPACE" grafana -o jsonpath='{.spec.host}')"
echo "  dashboard: AI Metering / AI Metering Service — usage & budgets"
echo "  admin password: $PASSWORD"
