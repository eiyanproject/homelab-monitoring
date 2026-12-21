# scripts/

Run on a Proxmox host. Each one prints what it will do; most act only with `--yes`.

| Script | Purpose |
|---|---|
| `bootstrap-lxc.sh` | Create the monitoring container on a node (primary or standby) |
| `update-lxc.sh`, `update.sh` | Update the container / the stack inside it |
| `rebuild-lxc.sh` | Rebuild a node from scratch; the peer refills its data |
| `setup-metric-server.sh` | Point Proxmox's built-in metric push at the stack |
| `setup-guest-logging.sh` | Make guests forward their logs with rsyslog |
| `setup-smart-export.sh` | Export disk health (SMART) metrics |
| `setup-backups.sh`, `report-snapshots.sh` | Backups of the stack and a report of them |
| `gen-targets.sh`, `render-scrape.sh`, `register-service.sh` | Build the scrape list; add a new app's `/metrics` |
| `render-alerting.sh`, `test-alert.sh` | Generate alert channels; send a test alert |
| `status.sh`, `smoke.sh` | What's done / what's next; post-update health check |
