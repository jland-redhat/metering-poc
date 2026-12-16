# metering-poc

Experimental proof-of-concept for AI Gateway / MaaS **usage metering and
budget enforcement** on top of
[opendatahub-io/ai-metering-service](https://github.com/opendatahub-io/ai-metering-service/tree/v2)
(the [ODH-ADR-0001 Tokenomics](https://github.com/opendatahub-io/architecture-decision-records/pull/187)
implementation).

**Praxis** (token capture) → **converter relay** (reshapes the praxis
CloudEvent, answers the balance check from Redis admission flags) →
**AI Metering Service** (pricing, ledger, admission flags) →
**operator UI** (rates, budgets, policies, usage, enforcement).

This is **not** product code and is **not** a CI gate for
[models-as-a-service](https://github.com/opendatahub-io/models-as-a-service).

> The previous OpenMeter-based PoC lives on the
> [`openmeter-poc`](https://github.com/jland-redhat/metering-poc/tree/openmeter-poc)
> branch.

## Status: what exists vs what is missing

| Piece | State |
|---|---|
| AI Metering Service v2 (rates, budgets, policies, ledger, admission flags, usage API) | **Have** — real v2 build, running with Postgres + Redis |
| Operator UI (rates, budgets, policies, usage charts, enforcement toggle, admission state) | **Have** — `/` and `/usage` |
| Grafana dashboard (spend/day, budgets, top users/models) | **Have** — Infinity datasource via the UI's flat adapters |
| OTLP collector path (ADR-shaped OTEL Log → CloudEvent → service) | **Have** — synthetic OTLP only, not fed by Praxis yet |
| Old-contract relay (praxis `external_metering` CE + balance check → v2 API/flags) | **Have** — shim, deleted when the plugin lands |
| Simulator model for traffic (echo mode) behind the gateway | **Have** — `deploy/maas/simulator.yaml` |
| **Official Tokenomics plugin in Praxis** | **Missing** — not built upstream: the `metering-admission` crate is linked by no Praxis release. The converter relay stands in |
| **Live metering of gateway traffic** | **Missing** — the praxis metering filter is not installed on this cluster (and gateway traffic is unmetered). Calling the model does **not** move the UI numbers; usage arrives only through the converter/collector test paths |
| MaaS tenant + model serving objects (`LLMInferenceService`) on this cluster | **Missing** — the simulator is a plain Deployment + HTTPRoute |
| RBAC/auth on the service, Loki audit copy, federated mode | **Missing upstream** — see the gap analysis |

"Call the model and watch the numbers move" needs the praxis plugin. Until
then, the converter and collector test scripts are what make the UI numbers
change.

## Start here

- **[AI Metering Service setup](docs/ai-metering-service-setup.md)** —
  architecture, install, seeding, demo runbook (budget exhaustion → 402).
- **[ADR gap analysis](docs/adr-gap-analysis.md)** — what the v2
  implementation delivers vs what the ADR specifies, and what is missing
  (auth, OTEL pipeline, federated mode, deployment, …).
- **[Metering tenant setup](docs/metering-tenant-setup.md)** — the demo
  tenant's rate, budget and policy, and how the old OpenMeter concepts map.
- **[ADR 0001](docs/adr/0001-metering-poc-openmeter-talkback.md)** and
  **[ADR 0002](docs/adr/0002-envoy-budget-filter.md)** — history from the
  OpenMeter phase.
- Product intent lives in `models-as-a-service` under `METERING_PROPOSAL/`.

## Architecture

```mermaid
flowchart TB
  subgraph client["Clients and operators"]
    TT["traffic-test.sh<br/>smoke-test.sh<br/>curl"]
    BROWSER["Operator browser"]
  end

  subgraph ingress["openshift-ingress"]
    GW["Envoy<br/>maas-default-gateway"]
    AUTH["Kuadrant / Authorino<br/>authentication"]
    EPP["Praxis ExtProc<br/>payload-processing, chain ipp<br/>external_metering + token_count"]
    LUA["Lua filter<br/>429 → 402 on budget exhaustion"]
    ENABLE["enable-maas-metering.sh<br/>patches ConfigMap, restarts deployment"]
    GW -->|"ext_authz"| AUTH
    AUTH -->|"identity headers"| GW
    GW --> EPP
    GW --> LUA
    ENABLE -.->|"injects filters"| EPP
  end

  subgraph maas["models-as-a-service"]
    SA["ServiceAccount<br/>openclaw-app"]
    MODEL["Model server<br/>facebook/opt-125m"]
  end

  subgraph meter["metering"]
    CONV["Converter relay<br/>ai-metering-converter :6443<br/>reshapes CE, folds admission flags"]
    SVC["AI Metering Service<br/>ai-metering-service :8080<br/>rates, budgets, policies, ledger"]
    PG[("PostgreSQL<br/>definitions + usage ledger")]
    RD[("Redis<br/>admission flags + balances")]
    UI["Operator UI<br/>ai-metering-ui :8080"]
    CONV -->|"aigateway.usage.v1"| SVC
    CONV -->|"read admit flags"| RD
    SVC --> PG
    SVC -->|"write flags + balances"| RD
    UI --> SVC
    UI --> CONV
  end

  EPP -->|"balance check"| CONV
  EPP -->|"CloudEvent inference.tokens.used"| CONV
```

## Repository layout

| Path | Contents |
|---|---|
| `deploy/ai-metering-service/` | Postgres, Redis, config, deployment for the service |
| `deploy/converter/` | converter relay deployment |
| `deploy/extproc/` | EnvoyFilter that rewrites budget 429s to 402 |
| `deploy/ui/` | operator UI deployment |
| `deploy/grafana/` | Grafana + Infinity provisioning + dashboard JSON |
| `deploy/otel-collector/` | OTLP collector + CloudEvent shim (ADR ingest path) |
| `deploy/maas/` | traffic ServiceAccount, echo simulator model + HTTPRoute |
| `converter/` | praxis CloudEvent → AI Metering Service relay (Flask) |
| `ui/` | operator UI (Flask) |
| `scripts/` | install, seed, enable, smoke/traffic tests, set-balance |
| `docs/` | setup runbook, ADR gap analysis, tenant setup, ADRs |

## Quick start

```sh
./scripts/install-ai-metering.sh
./scripts/seed-ai-metering.sh
oc apply -f deploy/extproc/budget-status-402.yaml
./scripts/enable-maas-metering.sh
oc apply -f deploy/maas/simulator.yaml     # echo model behind the gateway
./scripts/smoke-test.sh
./scripts/set-balance.sh --limit 300
./scripts/traffic-test.sh --count 20       # proves serving: 200s (metering of
                                           # gateway traffic needs the plugin)
./scripts/test-otel-collector.sh           # proves the metering loop
./scripts/install-grafana.sh               # dashboard + route
```

Details, prerequisites and troubleshooting in
[docs/ai-metering-service-setup.md](docs/ai-metering-service-setup.md).
