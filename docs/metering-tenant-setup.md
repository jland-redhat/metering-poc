# Metering tenant setup — AI Metering Service

The tenant model for this PoC, expressed in the AI Metering Service's budget
object model (Rate / Budget / BudgetPolicy — see ODH-ADR-0001 Tokenomics).
Reproduced by `scripts/seed-ai-metering.sh`.

The predecessor OpenMeter tenant setup (customer, subscription, entitlements)
lives on the `openmeter-poc` branch.

## Identity

| Concern | Value |
|---|---|
| Tenant (X-Tenant, Redis key prefix, `data.identity.tenant`) | `maas` |
| Metering user for gateway traffic | `openclaw_app` (ServiceAccount `openclaw-app` in `models-as-a-service`, see `deploy/maas/traffic-account.yaml`) |
| Identity source | `x-maas-username` header; `default_username` fallback in the praxis filter config |
| User string constraint | none — any non-empty string (the OpenMeter key regex is gone) |

## Objects

| Object | Definition |
|---|---|
| Rate `maas-gateway` | items: one, resource `{model: "publishers/llm/models/facebook/opt-125m"}`, costs `{input_tokens: 3, output_tokens: 15}` BU |
| Budget `demo-monthly` | limit 5000 BU, period `P1M` from creation, `drain` renewal (use-it-or-lose-it) |
| BudgetPolicy | `budget_ref: demo-monthly`, `rate_ref: maas-gateway`, subjects `[user: openclaw_app, tenant: maas]`, no overage (hard enforcement; `--soft` switches to `overage: {}`) |

Why the tenant-level subject: the converter's balance check folds the user's
flags and the tenant flag; a user-subject policy alone leaves new users
ungoverned until their first event settles, while the tenant flag governs
everyone (matching the ADR's flag semantics).

Why a bare `{model: ...}` resource map: rate matching is subset-based, and
the gateway's events carry only `model` (the MaaS model string, not a
LiteLLM name). Catalog-copied rate items carry `provider` and will not match.

## Semantics vs the old OpenMeter setup

| OpenMeter (openmeter-poc branch) | AI Metering Service (here) |
|---|---|
| Customer + subject + subscription + entitlement | BudgetPolicy subject list |
| Entitlement grant (tokens or USD) = budget | Budget limit in BU |
| `hasAccess` from entitlement value | admission flag fold (`deny`/`over`/`allow`) in Redis |
| Plan rate cards in USD/token | Rate table costs in BU per usage key |
| Balance check synchronous against OpenMeter | balance check against Redis flags written asynchronously by the service |
| Price relay adds `cost` to the event | the service prices events itself (converter only reshapes) |

## Command sequence

```sh
./scripts/install-ai-metering.sh
./scripts/seed-ai-metering.sh                 # objects above, hard enforcement
./scripts/set-balance.sh --list               # utilization per budget
./scripts/set-balance.sh --limit 300          # shrink the wallet
./scripts/traffic-test.sh --count 20          # 200s then 402
```

## Teardown

```sh
oc delete -n metering deploy/ai-metering-service ai-metering-converter \
  ai-metering-ui ai-metering-postgres ai-metering-redis
oc delete -n metering pvc ai-metering-postgres
```

Budget deletion via the API leaves stale Redis balance/admission keys
(implementation gap — see adr-gap-analysis.md); deleting the namespace clears
them.
