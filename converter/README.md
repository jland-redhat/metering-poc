# Converter relay

Stands between the MaaS gateway's praxis `external_metering` filter and the
[AI Metering Service](https://github.com/opendatahub-io/ai-metering-service/tree/v2).
It is the PoC stand-in for two ADR components the implementation does not
ship: the OTEL Collector (event transformation) and the admission crate's
reader (Praxis flag read).

- `POST /meter`, `POST /api/v1/events` — reshapes the filter's
  `inference.tokens.used` CloudEvent into `io.opendatahub.aigateway.usage.v1`
  (`data.identity` from the CE subject, `data.resource = {model}`,
  `data.usage` from token counts) and POSTs it to the service's `/api/v1/events`.
- `GET /api/v1/subjects/{subject}/entitlements/{feature}/value` — answers the
  filter's pre-request balance check by reading the Redis admission flags
  (`ai-metering:{tenant}:admit:*`), folding them most-restrictively
  (`deny` > `over` > `allow`), and replying in the OpenMeter shape the filter
  expects. Balance/usage/overage fields are display-only, from
  `GET /api/v1/utilization`.
- `GET/POST /api/enforcement` — the demo toggle; when off, every balance check
  answers `hasAccess: true` (meter but don't block).
- `GET /api/admission-state?user=` — folded state plus raw flag keys, for the
  UI and demos.
- `GET /healthz`.

Known limitations (deliberate, documented in
[docs/adr-gap-analysis.md](../docs/adr-gap-analysis.md)):

- The balance check carries no model/resource, so the relay folds the user's
  flags across **all** resources — narrower than the crate's per-resource read.
- The check carries no groups, so group-subject policies cannot be honored at
  check time.
- Redis unreachable = fail open (matches the filter's `fail_open: true`).

## Configuration

| Variable | Default |
| --- | --- |
| `METERING_SERVICE_URL` | `http://ai-metering-service.metering.svc.cluster.local:8080` |
| `REDIS_URL` | `redis://ai-metering-redis.metering.svc.cluster.local:6379/0` |
| `TENANT_ID` | `maas` |
| `PORT` | `6443` (ExtProc NetworkPolicy only allows 443/6443) |

## Build and deploy

```bash
oc new-build -n metering --name ai-metering-converter --strategy docker --binary
oc start-build -n metering ai-metering-converter --from-dir converter --wait
oc apply -f deploy/converter/converter.yaml
```
