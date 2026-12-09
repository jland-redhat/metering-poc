#!/usr/bin/env bash
#
# Temporarily bound HTTP/2 streams on the gateway's Kuadrant auth cluster so
# Envoy opens many connections to Authorino instead of multiplexing everything
# over one pinned connection to a single replica.
#
# Target cluster: kuadrant-auth-service (STRICT_DNS, single ClusterIP endpoint,
# created by EnvoyFilter kuadrant-auth-maas-default-gateway).
#
# Usage:
#   ./envoy-auth-stream-spread.sh status          # show filter, cluster config, counters
#   ./envoy-auth-stream-spread.sh apply           # back up filter, apply max_concurrent_streams=16
#   ./envoy-auth-stream-spread.sh apply -y        # no confirmation prompt
#   ./envoy-auth-stream-spread.sh watch [secs]    # sample auth cluster counters (default 5s)
#   ./envoy-auth-stream-spread.sh revert          # restore last backup
#   ./envoy-auth-stream-spread.sh cleanup         # delete the filter (baseline: it was a no-op)
#
# Environment:
#   STREAMS=16            max_concurrent_streams value
#   ADMIN_PORT=18090      local port for the Envoy admin port-forward
#   BACKUP_DIR=...        where backups go (default ~/.cache/auth-stream-spread)
#
set -euo pipefail

NAMESPACE="${NAMESPACE:-openshift-ingress}"
FILTER_NAME="${FILTER_NAME:-kuadrant-auth-service-stream-spread}"
CLUSTER_NAME="${CLUSTER_NAME:-kuadrant-auth-service}"
GATEWAY_LABEL="${GATEWAY_LABEL:-gateway.networking.k8s.io/gateway-name=maas-default-gateway}"
STREAMS="${STREAMS:-16}"
ADMIN_PORT="${ADMIN_PORT:-18090}"
BACKUP_DIR="${BACKUP_DIR:-$HOME/.cache/auth-stream-spread}"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
info() { printf '%s\n' "$*"; }

require() {
  command -v kubectl >/dev/null 2>&1 || die "kubectl not found"
  command -v python3 >/dev/null 2>&1 || die "python3 not found"
  kubectl get ns "$NAMESPACE" >/dev/null 2>&1 || die "namespace $NAMESPACE not reachable"
}

gateway_pod() {
  kubectl get pod -n "$NAMESPACE" -l "$GATEWAY_LABEL" \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null
}

# Runs a read-only curl against the gateway Envoy admin API.
# Starts a port-forward, fetches the path, tears the forward down.
admin_get() {
  local path="$1" pod out
  pod="$(gateway_pod)"
  [ -n "$pod" ] || die "no gateway pod with label $GATEWAY_LABEL in $NAMESPACE"
  kubectl port-forward -n "$NAMESPACE" "pod/$pod" "$ADMIN_PORT:15000" >/dev/null 2>&1 &
  local pf=$!
  local i
  for i in $(seq 1 30); do
    if curl -sS -o /dev/null "localhost:$ADMIN_PORT/server_info" 2>/dev/null; then break; fi
    sleep 0.3
  done
  out="$(curl -sS "localhost:$ADMIN_PORT$path")" || { kill "$pf" 2>/dev/null || true; die "admin API fetch failed"; }
  kill "$pf" 2>/dev/null || true
  wait "$pf" 2>/dev/null || true
  printf '%s' "$out"
}

show_cluster_config() {
  admin_get "/config_dump" | python3 -I -c '
import json, sys
name = sys.argv[1]
d = json.load(sys.stdin)["configs"]
found = False
for c in d:
    if "Clusters" not in c.get("@type", ""):
        continue
    for x in c.get("dynamic_active_clusters", []):
        cl = x.get("cluster", {})
        if cl.get("name") != name:
            continue
        found = True
        print("  type:               ", cl.get("type"))
        print("  http2_protocol_options:", json.dumps(cl.get("http2_protocol_options")))
        print("  typed_extension:    ", json.dumps(cl.get("typed_extension_protocol_options"))[:400])
        print("  circuit_breakers:   ", json.dumps(cl.get("circuit_breakers")))
        la = cl.get("load_assignment", {}).get("endpoints", [])
        for ep in la:
            for lb in ep.get("lb_endpoints", []):
                print("  endpoint:           ", json.dumps(lb.get("endpoint", {}).get("address", {}))[:200])
if not found:
    print("  cluster not found in config_dump")
    sys.exit(1)
' "$CLUSTER_NAME"
}

show_counters() {
  admin_get "/clusters?format=json" | python3 -I -c '
import json, sys
name = sys.argv[1]
for c in json.load(sys.stdin).get("cluster_statuses", []):
    if c.get("name") != name:
        continue
    for h in c.get("host_statuses", []):
        stats = {r["name"]: r.get("value", "0") for r in h.get("stats", []) if "name" in r}
        keys = ["cx_total", "cx_active", "rq_total", "rq_success", "rq_error", "rq_timeout"]
        print("  " + "  ".join(f"{k}={stats.get(k)}" for k in keys))
        total = int(stats.get("rq_total", "0"))
        ok = int(stats.get("rq_success", "0"))
        if total:
            print(f"  success ratio: {ok}/{total} = {100.0*ok/total:.1f}%")
' "$CLUSTER_NAME"
}

show_filter() {
  if kubectl get envoyfilter "$FILTER_NAME" -n "$NAMESPACE" >/dev/null 2>&1; then
    kubectl get envoyfilter "$FILTER_NAME" -n "$NAMESPACE" -o json | python3 -I -c '
import json, sys
d = json.load(sys.stdin)
m = d["metadata"]
print("  created:  ", m.get("creationTimestamp"))
print("  owner:    ", [(o.get("kind"), o.get("name")) for o in m.get("ownerReferences", [])] or "-")
print("  labels:   ", m.get("labels") or "-")
for p in d["spec"].get("configPatches", []):
    print("  patch:    ", p.get("applyTo"), p.get("patch", {}).get("operation"),
          json.dumps(p.get("match", {})), json.dumps(p.get("patch", {}).get("value", {}))[:300])
'
  else
    info "  filter $FILTER_NAME: absent"
  fi
}

cmd_status() {
  info "context: $(kubectl config current-context)"
  info ""
  info "EnvoyFilter/$FILTER_NAME in $NAMESPACE:"
  show_filter
  info ""
  info "cluster $CLUSTER_NAME:"
  show_cluster_config || true
  info ""
  info "cluster counters:"
  show_counters || true
}

cmd_apply() {
  local yes="${1:-}"
  local backup="$BACKUP_DIR/$FILTER_NAME.$(date -u +%Y%m%dT%H%M%SZ).yaml"
  mkdir -p "$BACKUP_DIR"

  require
  info "context: $(kubectl config current-context)"
  if kubectl get envoyfilter "$FILTER_NAME" -n "$NAMESPACE" >/dev/null 2>&1; then
    kubectl get envoyfilter "$FILTER_NAME" -n "$NAMESPACE" -o yaml > "$backup"
    info "backup:  $backup"
  else
    info "backup:  none (filter does not exist; revert will delete it)"
  fi

  if [ "$yes" != "-y" ]; then
    printf 'Apply max_concurrent_streams=%s to cluster %s? [y/N] ' "$STREAMS" "$CLUSTER_NAME"
    read -r reply
    case "$reply" in y|Y|yes|YES) ;; *) info "aborted"; exit 1 ;; esac
  fi

  kubectl apply -f - <<EOF
apiVersion: networking.istio.io/v1alpha3
kind: EnvoyFilter
metadata:
  name: $FILTER_NAME
  namespace: $NAMESPACE
spec:
  workloadSelector:
    labels:
      gateway.networking.k8s.io/gateway-name: maas-default-gateway
  configPatches:
  - applyTo: CLUSTER
    match:
      context: GATEWAY
      cluster:
        name: $CLUSTER_NAME
    patch:
      operation: MERGE
      value:
        http2_protocol_options:
          max_concurrent_streams: $STREAMS
EOF

  info "waiting for xDS to push the patched cluster..."
  local i
  for i in $(seq 1 40); do
    if show_cluster_config 2>/dev/null | grep -q "max_concurrent_streams.*$STREAMS"; then
      info "patched cluster is live:"
      show_cluster_config
      info ""
      info "next: rerun the load test, then '$0 watch 5'"
      return 0
    fi
    sleep 1
  done

  info "patch did not appear in config_dump after 40s."
  info "check xDS NACKs:"
  info "  kubectl logs -n $NAMESPACE deploy/$(kubectl get deploy -n "$NAMESPACE" -o name | grep maas-default-gateway | head -1 | cut -d/ -f2) --since=2m | grep -iE 'reject|nack|error'"
  info "revert with: $0 revert"
  return 1
}

cmd_revert() {
  require
  local backup
  backup="$(ls -1t "$BACKUP_DIR/$FILTER_NAME".*.yaml 2>/dev/null | head -1 || true)"
  info "context: $(kubectl config current-context)"
  if [ -z "$backup" ]; then
    info "no backup found in $BACKUP_DIR; deleting filter to restore baseline"
    kubectl delete envoyfilter "$FILTER_NAME" -n "$NAMESPACE" --ignore-not-found
    return 0
  fi
  info "restoring: $backup"
  kubectl apply -f "$backup"
  info "done. verify with: $0 status"
}

cmd_cleanup() {
  require
  info "context: $(kubectl config current-context)"
  printf 'Delete EnvoyFilter/%s? This was a no-op filter before the fix. [y/N] ' "$FILTER_NAME"
  read -r reply
  case "$reply" in y|Y|yes|YES) ;; *) info "aborted"; exit 1 ;; esac
  kubectl delete envoyfilter "$FILTER_NAME" -n "$NAMESPACE" --ignore-not-found
}

cmd_watch() {
  local interval="${1:-5}"
  require
  info "watching cluster $CLUSTER_NAME every ${interval}s (Ctrl-C to stop)"
  local prev_total=0 prev_timeout=0 prev_success=0 first=1
  while true; do
    local line
    line="$(show_counters 2>/dev/null | head -1)" || { sleep "$interval"; continue; }
    local total timeout success
    total="$(sed -n 's/.*rq_total=\([0-9]*\).*/\1/p' <<<"$line")"
    success="$(sed -n 's/.*rq_success=\([0-9]*\).*/\1/p' <<<"$line")"
    timeout="$(sed -n 's/.*rq_timeout=\([0-9]*\).*/\1/p' <<<"$line")"
    total="${total:-0}"; success="${success:-0}"; timeout="${timeout:-0}"
    if [ "$first" -eq 1 ]; then
      info "$(date -u +%H:%M:%S) total=$total success=$success timeout=$timeout"
      first=0
    else
      info "$(date -u +%H:%M:%S) delta: total=$((total-prev_total)) success=$((success-prev_success)) timeout=$((timeout-prev_timeout))"
    fi
    prev_total="$total"; prev_success="$success"; prev_timeout="$timeout"
    sleep "$interval"
  done
}

main() {
  local cmd="${1:-status}"
  shift || true
  case "$cmd" in
    status)  cmd_status ;;
    apply)   cmd_apply "${1:-}" ;;
    revert)  cmd_revert ;;
    cleanup) cmd_cleanup ;;
    watch)   cmd_watch "${1:-5}" ;;
    -h|--help|help)
      sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
      ;;
    *) die "unknown command: $cmd (status|apply|watch|revert|cleanup)" ;;
  esac
}

main "$@"
