# AI Metering Service — PoC setup and demo runbook

Installs [opendatahub-io/ai-metering-service](https://github.com/opendatahub-io/ai-metering-service/tree/v2)
(the ODH-ADR-0001 Tokenomics implementation) on the cluster the current `oc`
session is logged into, wires the MaaS gateway's existing praxis
`external_metering` filter to it through a converter relay, and drives the
budget-exhaustion demo end to end.

For what the implementation is missing relative to the ADR, see
[adr-gap-analysis.md](adr-gap-analysis.md).

## Architecture

```mermaid
flowchart TB
  subgraph gw["MaaS gateway (openshift-ingress)"]
    ENV["Envoy"]
    EPP["Praxis ExtProc<br/>external_metering + token_count"]
    LUA["Lua 429→402 rewrite"]
  end
  subgraph meter["metering namespace"]
    CONV["Converter relay<br/>ai-metering-converter :6443"]
    OTC["OTel Collector (PoC stand-in)<br/>ai-metering-otel-collector :4317/:4318"]
    SHIM["CloudEvent shim sidecar<br/>:14319"]
    SVC["AI Metering Service<br/>ai-metering-service :8080"]
    PG[("PostgreSQL")]
    RD[("Redis<br/>admission flags + balances")]
    UI["Operator UI<br/>ai-metering-ui :8080"]
  end

  ENV --> EPP
  EPP -->|"balance check GET<br/>entitlements value"| CONV
  EPP -->|"CloudEvent inference.tokens.used"| CONV
  CONV -->|"reshaped CE<br/>aigateway.usage.v1"| SVC
  CONV -->|"read admit flags"| RD
  EPP -.->|"OTLP logs<br/>(production: in-pod collector)"| OTC
  OTC --> SHIM
  SHIM -->|"CloudEvent aigateway.usage.v1<br/>POST /api/v1/events"| SVC
  SVC --> PG
  SVC -->|"write flags + balances"| RD
  UI --> SVC
  UI --> CONV
  ENV --> LUA
```

Two ingest paths coexist:

- **Converter relay** — serves today's praxis `inference.tokens.used`
  CloudEvent and the OpenMeter-shaped balance check on port 6443. It is the
  PoC stand-in for the admission crate's flag read.
- **OTel Collector** — the ADR's accounting path (Praxis OTEL Log →
  collector → CloudEvent `io.opendatahub.aigateway.usage.v1` → service). In
  production the collector runs inside the Praxis (AI Gateway data plane)
  pod; in this PoC it runs standalone in the metering namespace as a
  stand-in so the path can be exercised without Praxis emitting OTLP.

The collector pipeline is generic `otelcol-contrib`: an `otlp` receiver
(gRPC 4317, HTTP 4318), a `transform` processor (OTTL) that writes the
CloudEvent envelope into the log record body, `batch`, and an `otlp_http`
exporter to the in-pod shim. A small sidecar is required because no
contrib exporter can POST an arbitrary JSON body (`otlp_http` only emits the
OTLP envelope); the shim only unwraps that body and POSTs it, plus fills the
array-valued `identity.groups` and any dynamic `resource.*`/`usage.*` keys,
which OTTL map literals cannot express. See the header of
`deploy/otel-collector/collector.yaml`.

**Ownership:** the collector belongs to the gateway / AI Gateway data plane
(Praxis), not to MaaS. MaaS owns the Metering Service, budgets and policy;
it consumes the collector's CloudEvents and does not deploy or manage the
collector. Running it in the metering namespace here is a PoC convenience
only.

## Install

```sh
# 1. service + postgres + redis (schema applied, guarded)
./scripts/install-ai-metering.sh

# 2. seed one tenant: rate, budget, policy
./scripts/seed-ai-metering.sh                 # hard enforcement
./scripts/seed-ai-metering.sh --soft          # or soft overage

# 3. gateway wiring
oc apply -f deploy/extproc/budget-status-402.yaml
./scripts/enable-maas-metering.sh
# provider-side chain (models-as-a-service), if that is where traffic flows:
./scripts/enable-maas-metering.sh \
  --namespace models-as-a-service \
  --configmap payload-processing-external-model-plugins \
  --deployment payload-processing-external-model \
  --chain post-auth

# 4. UI (binary build into the internal registry, then deploy)
oc new-build -n metering --name ai-metering-ui --strategy docker --binary
oc start-build -n metering ai-metering-ui --from-dir ui --wait
oc apply -f deploy/ui/ui.yaml

# 5. converter (same flow)
oc new-build -n metering --name ai-metering-converter --strategy docker --binary
oc start-build -n metering ai-metering-converter --from-dir converter --wait
oc apply -f deploy/converter/converter.yaml

# 6. OTel Collector ingest path (OTLP logs -> CloudEvent -> service)
oc apply -f deploy/otel-collector/collector.yaml
oc rollout status -n metering deploy/ai-metering-otel-collector
```

The collector Deployment uses `otel/opentelemetry-collector-contrib:0.166.0`
(pinned) plus a `ubi9/python-311` sidecar for the CloudEvent transport. The
default tenant for logs without `identity.tenant` is the `DEFAULT_TENANT` env
on the collector container (default `maas`) and is applied by the OTTL
transform at startup.

Notes:

- **Image**: `quay.io/opendatahub/odh-ai-metering-service:odh-stable` (Tekton
  push pipeline). The install script falls back to a local binary build from
  a v2 checkout (`--src /path/to/checkout`, default clones to
  `/tmp/ai-metering-service`) if the tag is missing.
- **Schema**: `migrations/schema.sql` is applied manually (upstream has no
  migration runner) and its `CREATE TABLE`s are not idempotent — the script
  guards with `to_regclass('usage')`.
- **Catalog**: the LiteLLM pricing file (~5MB, too big for a ConfigMap) is
  fetched by an initContainer; on failure the service continues without
  `/api/v1/catalog-rates` data. Catalog entries use LiteLLM model names and
  carry a `provider` dimension — they will not match the gateway's events,
  which carry only `model` with the MaaS model string. Seeded rates therefore
  use a bare `{model: ...}` resource map.
- **No auth**: the service authenticates nobody (see the gap analysis). The
  Route is PoC convenience; management endpoints need only `X-Tenant`.
- **Re-injection**: `ai-gateway-controller` re-renders the ExtProc ConfigMap
  on resync (~5m) despite the `opendatahub.io/managed=false` annotation —
  re-run `enable-maas-metering.sh` when the filters disappear.

## Simulator model (traffic source)

This cluster has no served models, so the traffic test needs a backend. The
simulator MaaS uses in its own e2e/perf flows is deployed here in echo mode:

```sh
oc apply -f deploy/maas/simulator.yaml
```

- `ghcr.io/llm-d/llm-d-inference-sim:v0.8.2`, `--mode echo`, model
  `facebook/opt-125m`, plain Deployment + Service in `metering`.
- An HTTPRoute in `opendatahub` attaches `/v1/{chat/completions,completions,models,embeddings}`
  to the `data-science-gateway` (the listener only admits routes from
  `openshift-ingress`/`opendatahub`, hence the ReferenceGrant in `metering`);
  the dashboard keeps `/`. Verify: `curl -sk https://rh-ai.<domain>/v1/models`.
- No `LLMInferenceService` CRD exists on this cluster, so this is a plain
  HTTPRoute rather than the MaaS model object.

### Controlling the tokens reported in usage

Echo mode returns the last user message as the completion, so counts are a
direct function of the request:

| You want | Do |
|---|---|
| more `prompt_tokens` | make the prompt longer (regex tokenizer ≈ words + punctuation; a chat request also adds template tokens) |
| more `completion_tokens` | echo length follows the prompt, capped at `max_tokens`; pad beyond the echo with `ignore_eos: true` + `max_tokens` (padding is generated text) or `min_tokens` |
| fewer `completion_tokens` | set `max_tokens` below the echo length — the echo is truncated to it |
| hard ceiling | `--max-model-len` (default 1024) caps prompt+completion |

Measured on this cluster (echo):

```
POST /v1/chat/completions {"messages":[{"content":"echo this sentence back to me please"}],"max_tokens":20}
 -> prompt_tokens 12, completion_tokens 7   (content echoes the message)
POST /v1/chat/completions {"messages":[{"content":"hello gateway"}],"max_tokens":10}
 -> prompt_tokens 7, completion_tokens 2
```

The metered BU cost is `input_tokens × 3 + output_tokens × 15` for the sealed
`maas-gateway` rate (both `facebook/opt-125m` and the MaaS path form
`publishers/llm/models/facebook/opt-125m` price the same).

Note: gateway traffic is not metered on this cluster yet — the praxis
`external_metering` filter is not installed here, so the traffic test proves
the serving path (HTTP 200), not the admission cut-off. The metering loop is
exercised by the converter/collector tests above.

## Demo

```sh
# one request lands end to end: event priced, flag written
./scripts/smoke-test.sh

# exercise the OTel Collector path without Praxis: post one OTLP/HTTP log in
# the ADR shape, then prove the CloudEvent was priced (10 in x 3 + 16 out x 15
# = 270 BU) and appears in /api/v1/usage
./scripts/test-otel-collector.sh

# shrink the wallet, then drive traffic until the 402 cutoff
./scripts/set-balance.sh --limit 300
./scripts/traffic-test.sh --count 20
#   first calls 200 ... then HTTP 402 (budget exhausted)

# top up: budget PUT re-derives balance + flags, deny lifts immediately
./scripts/set-balance.sh --limit 5000

# meter without blocking (toggle), from the UI or:
curl -X POST http://<converter-svc>:6443/api/enforcement \
  -H 'content-type: application/json' -d '{"enforce": false}'
```

### Verified on jland-2307 (2026-12-09)

Everything through the metering stack:

- install: service + Postgres + Redis + converter + UI running; catalog
  imported (2423 entries)
- seed: rate/budget/policy created, Redis balance = limit
- a synthetic praxis CloudEvent through the converter priced correctly
  (10 input × 3 + 16 output × 15 = 270 BU), persisted in the ledger, charged
  to the budget, and both `user:openclaw_app` and `tenant:maas` admission
  flags written as `allow`
- the converter's balance check folds the flags and answers the
  OpenMeter-shaped `hasAccess` response
- the OTel Collector path: one OTLP/HTTP log record in the ADR shape was
  transformed to a CloudEvent and priced at 270 BU (10 input x 3 + 16 output
  x 15); `/api/v1/usage` showed the request and `bu_cost` landing, and the
  same `user:openclaw_app` / `tenant:maas` admission flags were maintained
  (`./scripts/test-otel-collector.sh`)

Three upstream defects were found and worked around along the way (see the
gap analysis): the budgets schema drift, UUID vs name refs, and the
relative-range exclusion of today's usage.

**Gateway wiring does not run on this cluster**: it has no
`models-as-a-service` tenant namespace, no served models, and its
`payload-processing-plugins` ConfigMap has no `extproc.yaml` chain key —
`enable-maas-metering.sh` assumes the old cluster's praxis chain layout.
The converter's contract is the same one the filter used on the old
cluster, so against a cluster with a MaaS tenant the script and the
402 flow apply unchanged.

What to expect, in order (on a cluster with a MaaS gateway):

1. Requests return 200 while `remaining > 0`.
2. An event pushes the balance negative; the service writes the `deny` flag
   (hard) or `over` (soft). Accounting is asynchronous — expect one overshoot
   request; that is the ADR's accepted window.
3. The next balance check folds `deny` → `hasAccess: false` → the filter
   replies 429 → the Lua rewrite makes it **402**.
4. Verify state: `./scripts/set-balance.sh --list` (utilization),
   `oc exec -n metering deploy/ai-metering-redis -- redis-cli --scan --pattern 'ai-metering:*'`,
   or the UI's admission-state check.

## Objects created by the seed

| Object | Value |
|---|---|
| Rate `maas-gateway` | one item, resource `{model: publishers/llm/models/facebook/opt-125m}`, costs `input_tokens: 3`, `output_tokens: 15` BU |
| Budget `demo-monthly` | limit 5000 BU, `P1M`, `drain` renewal |
| BudgetPolicy | subjects `user:openclaw_app` and `tenant:maas`, hard enforcement (`--soft` adds `overage: {}`) |

All management calls carry `X-Tenant: maas`. The tenant string must match the
converter's `TENANT_ID` — it is what lands in `data.identity.tenant` on every
converted event.

## Troubleshooting

- **Filters vanished from the ExtProc ConfigMap** — controller resync;
  re-run `enable-maas-metering.sh`.
- **Events not appearing in `/api/v1/usage`** — check the converter log
  (`oc logs -n metering deploy/ai-metering-converter`) for reshape/forward
  errors, and the service log for ingest validation (tenant/user must be
  non-empty).
- **Events from the OTLP path not appearing** — check both collector
  containers: `oc logs -n metering deploy/ai-metering-otel-collector -c
  collector` (OTTL errors, exporter retries) and `-c cloudevent-shim`
  (delivery failures). A log with no `identity.user` is dropped by the
  `filter/usage_only` processor by design.
- **Flags stuck** — the reconcile loop rebuilds Redis from the ledger every
  10m; set balances only via the API (`set-balance.sh`), never redis-cli.
- **405/404 on `DELETE /api/v1/usage`** — it is debug-build only; the
  deployment passes `--debug`.
