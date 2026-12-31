# dashboards/

Grafana dashboards as JSON, loaded automatically through provisioning.

| Dashboard | Shows |
|---|---|
| `proxmox.json` | Nodes, guests and storage across the cluster |
| `proxmox-public.json` | A trimmed read-only version safe to publish |
| `stack-health.json` | The monitoring stack itself: replication backlog, ingest, disk |
| `oci.json` | The cloud VM and the off-site watchdog |
| `platform.json` | CI runner, GlitchTip and the platform panel |
| `app-health.json` | One health number per app (learnbox, catalog, wardrobe, vault-loop), "not reporting" when an app does not expose it |
| `catalog.json`, `jellyfin.json`, `learnbox.json`, `vault-loop.json`, `wardrobe.json` | Individual apps |
