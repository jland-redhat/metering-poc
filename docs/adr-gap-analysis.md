# ADR gap analysis — ODH-ADR-0001 Tokenomics vs ai-metering-service v2

Comparison of the ADR ([architecture-decision-records PR
187](https://github.com/opendatahub-io/architecture-decision-records/pull/187),
`ODH-ADR-0001-Tokenomics.md`) against the implementation at
[opendatahub-io/ai-metering-service](https://github.com/opendatahub-io/ai-metering-service/tree/v2)
(v2 branch). Verified against the code, not the README.

## Implemented and consistent with the ADR

| ADR area | Status |
|---|---|
| Budget object model (Rate / Budget / BudgetPolicy, subjects with kind+name, soft overage, deduct_overage) | Implemented; validation matches (subjects non-empty, refs resolve, no conflicting rate for shared budget, no `*` wildcards) |
| Admission flag key layout `ai-metering:{tenant}:admit:{kind}:{name}:{resource_hash}` | Implemented; Go (`internal/admission/admission.go`) and Rust (`metering-admission/src/admission/keys.rs`) agree via cross-language test vectors |
| Most-restrictive fold (`deny` > `over` > `allow`), absent key = no budget | Implemented on both sides |
| Event deduplication | Implemented: `UNIQUE (tenant_id, event_id)` on `usage`, `UNIQUE (usage_id, budget_ref)` on `usage_charges`, `ON CONFLICT DO NOTHING` |
| Rate matching (subset semantics, most keys wins) | Implemented |
| Usage query API (range, group_by, granularity, order_by, percentiles, budget grouping incl. unmetered view) | Implemented |
| Rate history / priced-at-event-time | Rate versions retained; events priced against the version valid at `event.time` |
| Balance counters in Redis, service is sole writer, reconcile rebuilds | Implemented |
| Budget Units as integer abstraction, negative-value guards | Implemented |
| `/my/*` self-scoped usage and utilization without admin role | Implemented (see naming mismatch below) |
| Utilization projection (opening, spent, remaining, overage, burn rate, projected exhaustion) | Implemented — richer than the ADR describes |

## Inconsistencies (ADR says X, code does Y)

| # | ADR | Implementation |
|---|---|---|
| 1 | Self-scoped usage at `GET /api/v1/usage/me` | Served as `GET /api/v1/my/usage` (+ `/my/utilization`) — different path and a namespace, not a single endpoint |
| 2 | Rates/budgets/policies addressed "by name" (`/api/v1/rates/{id}` where id is the name) | Addressed by server-assigned UUID; names are unique per tenant in the schema but the API only resolves by id |
| 3 | Auth: TokenReview of ServiceAccount callers, SAR on virtual resources `metering.aigateway.opendatahub.io` | **No authentication or authorization at all.** Only `RequireTenant()` (403 without `X-Tenant`) and forwarded-identity headers for `/my/*` and audit columns. README says "when RBAC lands" — it has not |
| 4 | CloudEvent tenant derived from the collector's ServiceAccount binding; payload tenant only cross-checked | Tenant taken from `data.identity.tenant` in the payload; no sender authentication, so the binding contract is unenforceable |
| 5 | `/events` called only by the OTEL Collector, admitted by network policy | No collector integration and no NetworkPolicy in the repo; anyone who can reach the port can ingest |
| 6 | Praxis reads flags via the published crate, linked into Praxis | The crate exists (with an `admission-check` example CLI) but no Praxis build links it; nothing exercises the read path in production shape |
| 7 | Federated mode: README claims embedded + federated support | **Absent from the code** — ingest always processes locally; no forwarding adapter, no external-platform signal translation, no pluggable durable store |
| 8 | `x-praxis-over-budget: true` injected upstream on soft overage | No Praxis integration exists to set it; overage is only observable via the API/flags |
| 9 | Usage `range` values cover the stated window (`24h`, `7d`, `mtd`, …) | **Relative ranges exclude the current day**: the window's upper bound is today's date, interpreted exclusively (verified: a 17:50Z event on Dec 9 returns empty for `range=7d`/`mtd`/`30d`, appears for `range=custom&to=2026-12-10`). The UI and `smoke-test.sh` work around it with `custom` + `to = tomorrow` |
| 10 | `budget_ref` / `rate_ref` "References a Budget by name" | Resolve by **UUID** — a policy carrying the budget's name is rejected with `budget_ref "..." does not resolve` |

## Totally missing from the implementation

- **Deployment manifests** — only `deploy/config.yaml` and `deploy/secrets.yaml` exist. No Deployment, Service, Route, or any `ai-gateway-operator` (AGO) integration; the ADR's install/enablement story (`DSC.spec.components.aigateway.metering`) is entirely future work (testing-requirements.md assigns it).
- **OTEL Collector pipeline** — the ADR's only accounting path (Praxis OTEL Log → collector → CloudEvent → service; also forwarded to Loki). Nothing consumes OTEL logs upstream; the sole ingest is a direct HTTP POST of a CloudEvent. This PoC now supplies a generic `otelcol-contrib` pipeline in `deploy/otel-collector/` as a standalone stand-in (production runs the collector in the Praxis pod), alongside the converter relay that still serves today's praxis events. The PoC collector does not yet forward the raw log to Loki, and it needs a small transport sidecar because no contrib exporter POSTs an arbitrary JSON body (see the manifest header).
- **Read-only Redis credential for gateways** — the ADR's shared read-only / read-write secret split. Redis runs unauthenticated here.
- **PII toggle** — the ADR allows disabling persistence of `identity.user` in the usage ledger; the implementation always persists it.
- **Observability** — no ServiceMonitor/PrometheusRule wiring (metrics exist in code; testing-requirements.md notes monitoring as future work). No Loki audit copy of events.
- **Pacing** — explicitly out of scope in the ADR; also absent (consistent).
- **Redis republish on reconnect / after data loss** — the ADR requires republishing the full flag set; the reconcile loop (10m interval) covers it only on that cadence, and budget deletion leaves stale balance/admission keys in Redis (e2e tests clean them up manually).
- **Schema drift (v2, commit d650831)** — `migrations/schema.sql` creates `budgets` without `created_by`/`updated_by`, but the store INSERTs both columns, so budget creation fails with a 500 on a fresh database. `scripts/install-ai-metering.sh` patches it with idempotent ALTERs after applying the schema. Rates and budget_policies carry the columns; budgets was missed.

## PoC-specific deviations (ours, deliberate)

- The MaaS gateway's praxis `external_metering` filter does not emit the ADR's event shape; a converter relay reshapes its `inference.tokens.used` CloudEvent into `io.opendatahub.aigateway.usage.v1` and answers the filter's OpenMeter-shaped balance check from the Redis admission flags.
- The converter's balance check cannot see the request's resource or groups, so it folds the user's flags across all resources and ignores group-subject policies — narrower than the crate's per-resource read.
- Enforcement is asynchronous (ADR-accepted overshoot): the flag flips only after the exhausting event settles.

## Notable API details the ADR leaves to "a separate API specification" (now real)

- `GET /api/v1/budgets/{id}/utilization` and `GET /api/v1/utilization` (per-tenant listing).
- `GET /api/v1/catalog-rates` (+ by id) — global LiteLLM-derived pricing library, copied into rate items by `catalog_rate_ref`.
- `DELETE /api/v1/usage` — tenant-wide usage wipe, **debug builds only** (`--debug`).
- `/my/*` identity binding via configurable headers (`X-MaaS-Username`, `X-MaaS-Group`, `X-MaaS-Organization-ID`).
