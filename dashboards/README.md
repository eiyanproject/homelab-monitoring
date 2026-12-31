# dashboards/

Grafana dashboards as JSON, loaded automatically through provisioning.

| Dashboard | Shows |
|---|---|
| `proxmox.json` | Nodes, guests and storage across the cluster |
| `proxmox-public.json` | A trimmed read-only version safe to publish |
| `stack-health.json` | The monitoring stack itself: replication backlog, ingest, disk |
| `oci.json` | The cloud VM and the off-site watchdog |
| `platform.json` | CI runner, GlitchTip and the platform panel |
| `catalog.json`, `jellyfin.json`, `learnbox.json`, `vault-loop.json`, `wardrobe.json` | Individual apps |

Each service dashboard (`catalog`, `jellyfin`, `learnbox`, `vault-loop`,
`wardrobe`) has an **Availability** row with the uptime % over the last 7 and
30 days: the share of `up{service=...}` samples that were 1 on either node.
`scripts/check-uptime-panels.py` checks the panels are present and not
overlapping. `platform` already shows its own 30-day ready figure.
