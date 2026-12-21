# homelab-monitoring

Metrics, logs and alerting for my two-node Proxmox VE cluster, in about
**450 MB of RAM per node**, with a **complete second copy of every metric**,
and without Proxmox HA, a QDevice, ZFS or shared storage. Built with Claude Code.

## What it does

- **Collects metrics without agents.** Proxmox pushes its own node, guest and
  storage metrics (InfluxDB line protocol), so new guests appear automatically.
- **Collects logs cheaply.** Each guest forwards its journal with `rsyslog`
  (5–8 MB) instead of a 100–150 MB log agent.
- **Survives losing a node.** `vmagent` writes every sample to *both* nodes and
  buffers to disk while the other is down, so neither copy has gaps.
- **Alerts** to my phone through ntfy (Discord and Telegram also supported).
  Only one node sends alerts; the other can be promoted with one click.
- **Watches itself from outside.** A small watchdog on a cloud VM notices if
  the whole lab goes silent (power cut, ISP outage).
- **Control panel** (Python stdlib, ~15 MB) that stays up when Grafana isn't:
  start/stop services, promote alerting, change credentials, read logs.

```
 Node A                                 Node B
 guests ─rsyslog─┐  PVE push            guests ─rsyslog─┐  PVE push
                 ▼  ▼                                   ▼  ▼
   vmagent ⇄ VictoriaMetrics ◀── dual write ──▶ VictoriaMetrics ⇄ vmagent
   VictoriaLogs · Grafana (alerting ON)         VictoriaLogs · Grafana (OFF)
                 └──────── heartbeat ─────────▶ off-site watchdog
```

**Stack:** VictoriaMetrics · VictoriaLogs · vmagent · Grafana · Docker
Compose · Python · Bash · Proxmox VE

**Why not Prometheus + Loki + HA?** A two-node cluster can't keep quorum, so
HA would make a surviving node reboot itself. Replication is done in the
application instead, and the whole stack fits in the RAM a single log agent
per guest would have used.

## Repository layout

| Folder | What's in it |
|---|---|
| [`scripts/`](scripts/) | Host scripts: create, update, rebuild a node, set up metrics, logging, backups |
| [`config/`](config/) | Grafana provisioning and the vmagent scrape config |
| [`dashboards/`](dashboards/) | Grafana dashboards (Proxmox, my apps, the stack itself) |
| [`control/`](control/) | The control panel web app |
| [`oci/`](oci/) | The off-site watchdog and metrics push on the cloud VM |
| [`targets/`](targets/) | Example lists of guests and services to scrape |
| [`docs/`](docs/) | Deploy guide, alert rules, service contract, full write-up |
| `docker-compose.yml`, `.env.example` | The stack itself; the two nodes differ by three lines of `.env` |

Full technical details: [docs/DETAILS.md](docs/DETAILS.md).
