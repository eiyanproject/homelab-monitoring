# config/

Configuration mounted into the containers by `docker-compose.yml`.

| Folder | Purpose |
|---|---|
| `grafana/provisioning/` | Data sources, dashboard loading and alert rules, provisioned at start so Grafana needs no clicking |
| `vmagent/scrape.yml` | Template of what vmagent scrapes; `scripts/render-scrape.sh` fills in this node's name and writes `scrape.active.yml` (vmagent can't expand variables itself). Guest and service targets come from `targets/` |

Alert channels (ntfy, Discord, Telegram) are generated as files, not
interpolated from environment variables, so a secret can't leak into a log.
