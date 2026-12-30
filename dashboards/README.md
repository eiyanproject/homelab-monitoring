# dashboards/

Grafana dashboards as JSON, loaded automatically through provisioning.

| Dashboard | Shows |
|---|---|
| `status.json` | **Start here.** Every service up or down, age of the last backup, the commit each service is running. Open Core gaps are not on it yet |
| `proxmox.json` | Nodes, guests and storage across the cluster |
| `proxmox-public.json` | A trimmed read-only version safe to publish |
| `stack-health.json` | The monitoring stack itself: replication backlog, ingest, disk |
| `oci.json` | The cloud VM and the off-site watchdog |
| `platform.json` | CI runner, GlitchTip and the platform panel |
| `catalog.json`, `jellyfin.json`, `learnbox.json`, `vault-loop.json`, `wardrobe.json` | Individual apps |
