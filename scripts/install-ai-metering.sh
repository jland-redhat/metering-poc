#!/usr/bin/env bash
# Install the AI Metering Service (opendatahub-io/ai-metering-service, v2)
# plus its Postgres and Redis into the metering namespace.
#
# Uses the cluster the current oc session is logged into. No kubeconfig
# handling — run `oc login` first.
#
# Steps:
#   1. namespace + Postgres + Redis
#   2. schema (migrations/schema.sql, guarded — CREATE TABLE is not
#      idempotent upstream)
#   3. service image: quay.io/opendatahub/odh-ai-metering-service:odh-stable,
#      with a local binary-build fallback if the tag is missing
#   4. config + deployment, rollout
#
# Usage:
#   ./scripts/install-ai-metering.sh [--src /path/to/ai-metering-service]
#
# --src points at a checkout of the v2 branch (default: clones to
# /tmp/ai-metering-service) — used for the fallback build and the schema.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAMESPACE="${NAMESPACE:-metering}"
SRC_DIR="/tmp/ai-metering-service"
IMAGE="quay.io/opendatahub/odh-ai-metering-service:odh-stable"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --src) SRC_DIR="$2"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 1 ;;
  esac
done

echo "== namespace + postgres + redis"
oc get ns "$NAMESPACE" >/dev/null 2>&1 || oc create ns "$NAMESPACE"
# anyuid lets the docker.io postgres entrypoint chown its data dir, which
# the restricted SCC's random UID cannot do on a PVC.
oc create serviceaccount -n "$NAMESPACE" ai-metering-postgres 2>/dev/null || true
oc adm policy add-scc-to-user anyuid -z ai-metering-postgres -n "$NAMESPACE"
oc apply -n "$NAMESPACE" -f "$REPO_ROOT/deploy/ai-metering-service/postgres.yaml"
oc apply -n "$NAMESPACE" -f "$REPO_ROOT/deploy/ai-metering-service/redis.yaml"

echo "== waiting for postgres"
until oc exec -n "$NAMESPACE" deploy/ai-metering-postgres -- \
  pg_isready -U metering -d metering >/dev/null 2>&1; do
  sleep 3
done

echo "== schema"
if [[ ! -d "$SRC_DIR" ]]; then
  git clone --depth 1 -b v2 https://github.com/opendatahub-io/ai-metering-service.git "$SRC_DIR"
fi
if oc exec -n "$NAMESPACE" deploy/ai-metering-postgres -- \
  psql -U metering -d metering -tAc "select to_regclass('usage')" | grep -q usage; then
  echo "schema already applied, skipping"
else
  oc exec -n "$NAMESPACE" -i deploy/ai-metering-postgres -- \
    psql -U metering -d metering -v ON_ERROR_STOP=1 < "$SRC_DIR/migrations/schema.sql"
fi
# Upstream drift (v2, commit d650831): the store INSERTs created_by/updated_by
# into budgets but migrations/schema.sql does not create them. Idempotent fix.
oc exec -n "$NAMESPACE" deploy/ai-metering-postgres -- psql -U metering -d metering \
  -v ON_ERROR_STOP=1 -c "
ALTER TABLE budgets ADD COLUMN IF NOT EXISTS created_by TEXT NOT NULL DEFAULT '';
ALTER TABLE budgets ADD COLUMN IF NOT EXISTS updated_by TEXT NOT NULL DEFAULT '';"

echo "== image"
if ! skopeo inspect "docker://$IMAGE" >/dev/null 2>&1; then
  echo "upstream image $IMAGE not reachable — building locally from $SRC_DIR"
  oc new-build -n "$NAMESPACE" --name ai-metering-service --strategy docker \
    --binary 2>/dev/null || true
  oc start-build -n "$NAMESPACE" ai-metering-service --from-dir "$SRC_DIR" --wait
  IMAGE="image-registry.openshift-image-registry.svc:5000/$NAMESPACE/ai-metering-service:latest"
fi

echo "== config + deployment"
oc apply -n "$NAMESPACE" -f "$REPO_ROOT/deploy/ai-metering-service/configmap.yaml"
oc apply -n "$NAMESPACE" -f "$REPO_ROOT/deploy/ai-metering-service/secrets.yaml"
oc apply -n "$NAMESPACE" -f "$REPO_ROOT/deploy/ai-metering-service/deployment.yaml"
oc -n "$NAMESPACE" set image deploy/ai-metering-service metering-service="$IMAGE"
oc rollout status -n "$NAMESPACE" deploy/ai-metering-service --timeout=180s

echo
echo "Metering Service: $(oc get route -n "$NAMESPACE" ai-metering-service -o jsonpath='{.spec.host}' 2>/dev/null)"
echo "In-cluster:      http://ai-metering-service.$NAMESPACE.svc.cluster.local:8080"
echo "Next: ./scripts/seed-ai-metering.sh"
