# AI Metering Service — operator UI

A small Flask app that gives the PoC self-service screens over the
[AI Metering Service](https://github.com/opendatahub-io/ai-metering-service/tree/v2)
REST API:

- **Rates & budgets page (`/`)** — rate tables (with a catalog picker), budget
  utilization with inline limit editing, budget policies, the enforcement
  toggle and an admission-state debug view.
- **Usage page (`/usage`)** — the aggregated usage query with range /
  group-by / granularity / user filters.

The browser never talks to the Metering Service directly: the app proxies
`/api/service/*` (injecting `X-Tenant`) and `/api/converter/*` (enforcement
toggle and admission state, owned by the converter relay). All costs are
**Budget Units (BU)**, not currency.

## Pages and API mapping

| UI element | Metering Service call |
| --- | --- |
| Rates list / create | `GET`/`POST /api/v1/rates` |
| Catalog picker | `GET /api/v1/catalog-rates?model=` |
| Budgets table | `GET /api/v1/utilization` (opening, spent, remaining, overage, burn rate, projected exhaustion) |
| Set budget limit | `GET /api/v1/budgets/{id}` then `PUT` with a new `limit` |
| Policies | `GET`/`POST`/`DELETE /api/v1/budget_policies` |
| Usage dashboard | `GET /api/v1/usage?range=&group_by=&granularity=&user=` |
| Enforcement toggle, admission state | converter relay `/api/enforcement`, `/api/admission-state?user=` |

## Configuration

| Variable | Default | Meaning |
| --- | --- | --- |
| `METERING_SERVICE_URL` | `http://ai-metering-service.metering.svc.cluster.local:8080` | Service API base URL |
| `CONVERTER_URL` | `http://ai-metering-converter.metering.svc.cluster.local:6443` | Converter relay base URL |
| `TENANT_ID` | `maas` | Tenant injected as `X-Tenant` |
| `PORT` | `8080` | Listen port |

## Running locally

```bash
oc port-forward -n metering svc/ai-metering-service 48890:8080 &
cd ui
python3 -m venv .venv && . .venv/bin/activate
pip install -r requirements.txt
METERING_SERVICE_URL=http://127.0.0.1:48890 python3 app.py
```

## Build and deploy

```bash
oc new-build -n metering --name ai-metering-ui --strategy docker --binary
oc start-build -n metering ai-metering-ui --from-dir ui --wait
oc apply -f deploy/ui/ui.yaml
oc rollout status -n metering deploy/ai-metering-ui
```

Runs as UID 1001 (restricted SCC), `/healthz` probes, edge Route
`ai-metering-ui-metering.apps.<cluster-domain>`.
