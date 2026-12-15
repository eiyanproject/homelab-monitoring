# Service contract

Not per-service integration work — one contract every service satisfies, so
joining the monitoring system costs about fifteen lines.

## The endpoints

```
GET /healthz   200 {"status":"ok","version":"1.4.2"}
               Process is alive. No dependency checks. Never authenticated.

GET /readyz    200 only when DB, queue and upstreams are reachable.
               This is what the external watcher polls.

GET /metrics   Prometheus text format, on a port registered in targets/.
```

## The logs

One JSON object per line, to **stdout**. Never a log file — nothing to rotate,
nothing to run out of disk.

```json
{"ts":"2026-09-05T01:20:56Z","level":"error","msg":"upstream timeout","svc":"catalog","route":"/api/search","dur_ms":30001}
```

Required keys: `ts`, `level`, `msg`, `svc`. Run under systemd, and
journald → rsyslog → VictoriaLogs carries it with no extra work. VictoriaLogs
derives `level` from syslog priority automatically, so `level:error` works
immediately.

> **In Docker, stdout does not reach rsyslog by default.** Docker's default
> `json-file` driver keeps container output to itself - catalog-api's guest
> shipped only dockerd's own lines (seen live, 2026-11-27). Run
> `setup-guest-logging.sh --docker-journald` (or set `"log-driver": "journald"`
> in `/etc/docker/daemon.json`) and recreate the containers.
>
> **The syslog `level` is not your JSON `level`.** Through Docker, stdout
> arrives as info and stderr as err, whatever the JSON says. Write errors to
> stderr, or filter on the JSON: `hostname:"x" | unpack_json | level:error`.

## The four metrics

| Metric | Type | Labels | Answers |
| --- | --- | --- | --- |
| `<svc>_build_info` | gauge | `version`, `commit` | Which version is actually running? |
| `<svc>_requests_total` | counter | `route`, `method`, `status` | Rate, and the error ratio |
| `<svc>_request_duration_seconds` | histogram | `route` | p50 / p95 latency |
| `<svc>_errors_total` | counter | `kind` | What is failing, by category |

Rate, errors, duration — the RED method. Build the three panels once as a
Grafana library dashboard and every future service gets a working dashboard by
changing one variable.

> **Do not use these label names**: `node`, `job`, `instance`, `service`,
> `guest`, `guest_type`, `nodename`, `ctid`. The scraper sets them, and a
> clash renames yours to `exported_<name>` so every query by it reads the
> scraper's value. `kind` on `<svc>_errors_total` is fine since the scrape
> config stopped setting `kind` - before that, "errors by kind" was one line
> called `lxc`.

> **Never label with a request ID, user ID, session, or a full URL path.** Each
> distinct value becomes a stored time series. One unbounded label will take the
> metric store down. Label with the route *template* (`/api/items/:id`), never
> the value (`/api/items/8134`).

## Python

```python
from prometheus_client import Counter, Histogram, start_http_server

REQS = Counter("catalog_requests_total", "", ["route", "method", "status"])
DUR  = Histogram("catalog_request_duration_seconds", "", ["route"])

start_http_server(9101)          # that is the whole integration
```

## Node

```js
const client = require('prom-client');
client.collectDefaultMetrics();

const reqs = new client.Counter({
  name: 'catalog_requests_total',
  help: '',
  labelNames: ['route', 'method', 'status'],
});

require('http')
  .createServer(async (_, res) => res.end(await client.register.metrics()))
  .listen(9101);
```

## Registering it

From the Proxmox host, once **per node**, pointing at that node's own mon LXC:

```bash
./scripts/register-service.sh --ctid 200 --service catalog-api --target 192.168.0.42:9101
./scripts/register-service.sh --ctid 200 --service catalog-api --target 192.168.0.42:9101 --yes
```

It appends to `/srv/monitoring/targets/services.json` in that container:

```json
[
  {
    "targets": ["192.168.0.42:9101"],
    "labels": { "job": "service", "service": "catalog-api", "guest_type": "lxc" }
  }
]
```

vmagent reloads it within 60 s. No restart.

> **Both nodes, not one.** Guests are split between the two vmagents by
> `gen-targets.sh`, so each guest is scraped once. Services are deliberately
> the other way round: both nodes scrape every service, so one node being down
> does not lose it. The cost is that each series exists twice under a different
> `node` label, and **every dashboard query has to collapse them** with
> `max without(node) (...)` before aggregating. A plain `sum` doubles the
> figure, silently and plausibly.

## Black-box probe (no `/metrics` needed)

A service that cannot or does not yet expose `/metrics` (a third-party app, or
one nobody has touched in months) is still checked from outside:
`blackbox_exporter` requests a URL and records whether it answered
(`probe_success`), the HTTP code (`probe_http_status_code`) and how long the
whole request took (`probe_duration_seconds`, with phases in
`probe_http_duration_seconds`). Nothing changes in the service. It is also the
check that notices a 502 while every CPU graph looks fine.

```bash
./scripts/register-probe.sh --ctid 200 --service kakeibo --url http://192.168.0.50:3000/
./scripts/register-probe.sh --ctid 200 --service kakeibo --url http://192.168.0.50:3000/ --yes
```

Per node, like services, into `targets/probes.json`; vmagent reloads it within
60 s. Pick the URL a visitor uses, or `/healthz` if the service has one. Modules:

| `--module` | Passes when | For |
| --- | --- | --- |
| `http_2xx` (default) | 2xx after following redirects | public pages, `/healthz`, `/readyz` |
| `http_not_5xx` | any answer below 500, redirects not followed | pages behind a login (401/403 is healthy) |
| `tcp_connect` | the port accepts (`--url host:port`) | non-HTTP services |

Two alert rules cover every probe: **not answering** (critical, 5 minutes,
down from both nodes) and **slow** (warning, over 3 s for 15 minutes). The
**Web service probes** dashboard shows status and latency per URL. A service
with both `/metrics` and a probe will alert twice when it is down - register a
probe only where `up{}` is not enough, or accept the second message.

The exporter is not published on any port: it fetches whatever URL it is
asked to, so only vmagent on the compose network may call it.

## Make it automatic

Put this in `CLAUDE.md` in each service repo so new services arrive
instrumented instead of needing a retrofit:

```markdown
## Observability

Every HTTP service in this repo exposes:
  - GET /healthz  - liveness, no dependency checks, unauthenticated
  - GET /readyz   - 200 only when dependencies are reachable
  - GET /metrics  - Prometheus text format via prometheus_client / prom-client

Metrics: <svc>_build_info, <svc>_requests_total{route,method,status},
<svc>_request_duration_seconds{route}, <svc>_errors_total{kind}.
Label with route templates, never with IDs or full paths.

Logs: single-line JSON to stdout with keys ts, level, msg, svc. Never log files.

Register new services in the monitoring repo's targets/services.json.
```
