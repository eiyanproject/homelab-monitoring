# homelab-monitoring

Metrics, logs and alerting for a two-node Proxmox VE 9 cluster, in about
**448 MB per node, measured**, with a **complete second copy of all metrics** — and
without needing the HA manager, a QDevice, ZFS, or shared storage.

One repo builds both nodes. The only difference between them is three lines in
`.env`.

```
VictoriaMetrics · VictoriaLogs · vmagent · Grafana · control panel
```

## Why not Prometheus, Loki and the HA manager

Three deliberate departures from the usual homelab guide:

**Proxmox pushes its own metrics.** `Datacenter → Metric Server` sends node,
guest and storage metrics to an endpoint with nothing installed on the
hypervisor, and it picks up guests you create later without being told. Most
guides start with `prometheus-pve-exporter` instead. That exporter is still
useful — but as a *second* source, not the first (see
[Detecting "down"](#detecting-down)).

> **Use the InfluxDB push, not OpenTelemetry.** PVE 9.2's OTLP plugin sends
> `Content-Type: application/json` and has no protobuf code path at all
> (`/usr/share/perl5/PVE/Status/OpenTelemetry.pm`), while VictoriaMetrics
> accepts OTLP over **protobuf only**. Its connection test fails with
> `400 Bad Request` and no combination of flags fixes it. PVE's InfluxDB
> plugin is the same agentless push, ingested natively by vmagent, and is the
> default in `setup-metric-server.sh`.

**No agent in the guests.** Grafana Alloy and Vector cost 100–150 MB resident
*each*. Across a dozen guests that is more memory than the entire monitoring
stack. `rsyslog` is 5–8 MB, reads the journal directly, and emits RFC5424 that
VictoriaLogs parses into structured fields by itself. Promtail is not an option
either way — it reached end of life on 2 March 2026.

**Replication at the application layer, not the hypervisor layer.** A two-node
cluster without a QDevice cannot do HA: each node holds one vote, so a survivor
has 1 of 2 and is not quorate. Worse, an HA-enabled node that loses quorum
*fences itself* — the watchdog reboots it — so you would lose the surviving node
too. Instead, `vmagent` takes a repeatable `-remoteWrite.url` flag that
**replicates** every sample to both nodes and **buffers to disk** when one is
unreachable, replaying on reconnect. Both stacks are already running before
anything fails, so quorum never enters into it.

> **Do not enable Proxmox HA on a two-node cluster without a QDevice.** Also
> worth knowing: when one node dies the survivor's `/etc/pve` goes read-only.
> Running guests keep running, but you cannot start or migrate anything until
> you run `pvecm expected 1`.

## Architecture

```
  NODE A                                    NODE B
  ┌───────────────────────────┐             ┌───────────────────────────┐
  │ guests ──rsyslog──┐       │             │       ┌──rsyslog── guests │
  │ PVE push ───────┐ │       │             │       │ ┌─────── PVE push │
  │                 ▼ ▼       │             │       ▼ ▼                 │
  │        ┌──────────────┐   │             │   ┌──────────────┐        │
  │        │ vmagent      │───┼── dual ─────┼──▶│ VictoriaMetr │        │
  │        │ VictoriaMetr │◀──┼── write ────┼───│ vmagent      │        │
  │        │ VictoriaLogs │   │             │   │ VictoriaLogs │        │
  │        │ Grafana      │   │             │   │ Grafana      │        │
  │        │ alerting: ON │   │             │   │ alerting:OFF │        │
  │        └──────────────┘   │             │   └──────────────┘        │
  └───────────────────────────┘             └───────────────────────────┘
              └──────────── heartbeat ─────────────┘
                                 ▼
                   external watcher (off-site)
       the only tier that survives both nodes, a power cut, or the ISP
```

Each node pushes to its **own local** vmagent, never the peer's. Local
collection has no network dependency, so a link failure between the nodes
cannot lose data.

## Quick start

On each Proxmox host:

```bash
git clone https://github.com/eiyanproject/homelab-monitoring.git /home/scripts/monitoring
cd /home/scripts/monitoring/scripts
```

**Node A (primary — runs alerting):**

```bash
./bootstrap-lxc.sh --ctid 200 --hostname mon-a \
  --ip 192.168.0.200/24 --gw 192.168.0.1 \
  --peer 192.168.0.201 --role primary --yes
```

**Node B (standby — identical, alerting off):**

```bash
./bootstrap-lxc.sh --ctid 200 --hostname mon-b \
  --ip 192.168.0.201/24 --gw 192.168.0.1 \
  --peer 192.168.0.200 --role standby --lean --yes
```

Then on each host, in order:

```bash
./setup-metric-server.sh  --target 192.168.0.200 --yes   # agentless PVE push
./gen-targets.sh          --ctid 200                     # then add to cron, below
./setup-guest-logging.sh  --collector 192.168.0.200 --yes --docker-journald
./status.sh                                              # what is done, what is next
```

The cron line for `gen-targets.sh` (it only lists guests whose `:9100`
answers, so a guest with no node_exporter is not a permanent `up=0`):

```
*/5 * * * * /home/scripts/monitoring/scripts/gen-targets.sh --ctid 200 --quiet 2>&1 | logger -t gen-targets
```

`--docker-journald` switches Docker in each guest to the journald log driver,
so container stdout (the service's own JSON logs) reaches VictoriaLogs. Docker
restarts; recreate the containers afterwards. Without it only dockerd's own
lines ship.

Every script prints its plan and changes nothing until you add `--yes`.
`status.sh` only reads, and ends by naming the next actionable step.

Full walkthrough with verification steps: [docs/DEPLOY.md](docs/DEPLOY.md).

## Updating

One command per node, on the Proxmox host, from this repo's checkout there:

```bash
./scripts/update-lxc.sh                              # plan only
./scripts/update-lxc.sh --yes                        # on the primary node
./scripts/update-lxc.sh --yes --role standby         # on the standby node
./scripts/update-lxc.sh --yes --snapshot --logging   # rollback point, and re-apply guest logging
```

It pulls the host checkout, then runs `scripts/update.sh` inside the mon LXC:
pull, add any new `.env` settings with their defaults (never overwriting a
value; the timezone comes from the host), re-render alerting and scrape
config, restart, and wait until healthy. On the host it installs the
`gen-targets` and `report-snapshots` crons if they are missing and refreshes
the target list. `--role` is saved in `.env`, so it is only needed once.

On a standby, the rules Grafana already holds are removed too - an empty
alerting folder does not do that, which is how a standby kept a stale rule
group for months. `--logging` re-runs `setup-guest-logging.sh` with
`--docker-journald` (it restarts Docker in guests that run it).

## Control panel

A small always-on web UI on **:8080**, so routine work needs no console.

It is deliberately **separate from Grafana**, for the obvious reason: a button
inside Grafana cannot start Grafana. It is the smallest service here (~15 MB,
Alpine + Python stdlib, no dependencies) precisely because it has to be up when
nothing else is.

- **Open Grafana** — a link, built from whatever hostname you reached the panel
  on, so it is correct over LAN, Tailscale or a tunnel with nothing configured
- **Start / Stop / Restart** any stack service, with a live progress bar that
  tracks the real container state through to its health check passing
- **Promote / demote** this node's alerting role — rewrites `.env` and recreates
  Grafana, so the change survives a reboot
- **Replication backlog** per destination, straight from vmagent — the single
  number that tells you whether the mirror is healthy
- **Credentials** — change the panel's own username/password, and Grafana's.
  Grafana's are changed through its API so they apply immediately; editing
  `.env` alone would do nothing, because `GF_SECURITY_ADMIN_*` only apply when
  the database is first created
- **Alert channels** — set ntfy / Discord / Telegram, which regenerates the
  provisioning files and restarts Grafana
- **Logs** for any service, without SSH

### Lean mode

Grafana is **317 MB of the ~450 MB** stack, and it is the one component you do
not need running until you want to look at something. `--lean` creates it and
leaves it stopped:

```bash
./bootstrap-lxc.sh ... --role standby --lean --yes
```

That node still receives and stores **every metric**, continuously — it just
does not render them until you press Start. Roughly 130–250 MB instead of
450 MB, which matters on a node that is short of RAM. `restart: unless-stopped`
respects a manual stop, so it stays down across reboots until you start it.

> The panel can reach the Docker socket and nothing else. Operations that need
> the hypervisor — `pct`, `pvesh`, `pvecm expected 1` — are **not** exposed, so
> compromising the container does not hand over the cluster. Treat
> `CONTROL_PASSWORD` as root on this container, and put the panel behind
> Tailscale or a tunnel rather than on the open LAN.

### Alert channels are generated, not interpolated

Grafana refuses to load a contact point whose url or token is empty, and a
failed provisioning run **crash-loops the container**. So interpolating
`${DISCORD_WEBHOOK_URL}` into a committed file means the stack cannot start
until every channel is configured.

Instead `scripts/render-alerting.sh` generates the contact points from `.env`,
so an unconfigured channel is *absent* rather than empty. Alert rules always
load and evaluate; they simply have nowhere to notify until you add a channel.
The control panel runs this for you; by hand it is:

```bash
sh scripts/render-alerting.sh /srv/monitoring && docker restart hm-grafana
```

The same script also generates:

- **One message shape** (`hm.title` / `hm.message`) for every channel:
  `[CRITICAL] <rule>`, each alert's summary, then the rule's runbook. When it
  clears: `[OK] Back to normal: <rule>`, how long it lasted, and the summary
  re-evaluated at the moment it resolved (so it shows the value now).
- **ntfy as a JSON publish** (Grafana's custom webhook payload, the `hm.ntfy`
  template). Priority and tag follow the status: firing critical `5` 🚨,
  firing warning `3` ⚠, back to normal `3` ✅ - a recovery no longer rings
  as loud as the alert. Grafana's own body would exceed ntfy's 4 KB limit.
- **A `warnings` contact point**: Discord if you have one, otherwise ntfy at
  normal priority. Before this, a node with no Discord sent warnings at
  critical priority.
- **A backup-window mute timing** (`ALERT_MUTE_WINDOW`, `ALERT_TIMEZONE`).
  It mutes warnings only. Criticals are never muted.
- **Repeat intervals** (`CRITICAL_REPEAT`, `WARNING_REPEAT`), with grouping
  by `host`, so each guest gets its own notification.

Then prove delivery end to end. The script posts through the same URL and
token Grafana uses, from inside the Grafana container and from the LXC, and
prints each channel's HTTP status:

```bash
sh scripts/test-alert.sh /srv/monitoring
```

The `alerting-health` rules and the OCI watchdog (`DELIVERY_CHECK`) both
report failing notifications. The watchdog posts through its own localhost
ntfy, which does not depend on the path that is broken.

## Per-node configuration

Three lines in `.env` are all that differ:

| Variable | Node A | Node B |
| --- | --- | --- |
| `NODE_NAME` | `mon-a` | `mon-b` |
| `PEER_IP` | node B's mon LXC | node A's mon LXC |
| `ALERTING_DIR` | `…/alerting` | `…/alerting-disabled` |

Alerting runs on **one** node, or every alert arrives twice forever. Promote
the standby with the control panel button, or by editing `ALERTING_DIR` and
running `docker compose up -d`.

## Verifying it actually works

Untested failover is a belief, not a capability. The test that matters:

```bash
# 1. on node B
pct stop 200

# 2. wait 15 minutes, then on node A confirm the queue is filling
curl -s http://127.0.0.1:8429/metrics | grep pending_data_bytes

# 3. start node B again, wait 5 minutes
pct start 200

# 4. query the same time range on BOTH Grafanas - they must match,
#    with no hole across the outage
```

If step 4 shows a gap, the buffer flags are wrong. Far better to learn that now
than during a real outage.

The **Stack Health** dashboard ships with the repo and answers this at a glance
— it uses only metrics the stack emits about itself, so it works from first
boot with no exporters installed.

## Detecting "down"

The PVE push has **no `up` series** — a dead node simply stops sending, which
looks identical to a quiet one. Three ways to cover it, in order of preference:

1. An **external watcher** on a host outside the cluster, watching a heartbeat.
   The only option that survives both nodes dying.
2. **`prometheus-pve-exporter`** (~80 MB) — pull-based, so it gives a real
   `up{job="pve"}`, plus storage and backup-job state.
3. `absent_over_time()` on a series you know should always be present.

## What ships here

| Path | |
| --- | --- |
| `docker-compose.yml` | The five services, pinned |
| `config/vmagent/` | Scrape config, file-based service discovery |
| `config/grafana/provisioning/` | Datasources, dashboards, contact points, alert rules |
| `dashboards/` | Proxmox, Stack Health, a variable-free copy for public sharing, the OCI box, and one per service (catalog, jellyfin, learnbox, platform, vault-loop) |
| `control/` | The always-on control panel (Alpine + Python stdlib) |
| `scripts/` | Bootstrap, the host-side setup helpers, and `status.sh` |
| `docs/` | Deploy guide, service contract, PVE alert notes |
| `oci/` | The off-site tier: ntfy, the deadman watchdog, public-dashboard path, and the box's own login alerts and metrics |

Community dashboards worth importing once the PVE push is live: **23855**
(built for the PVE 9 push metrics), **1860** (Node Exporter Full), **24550** and
**10347** (pve-exporter based).

## Watching the OCI box itself

`oci/setup-oci-host.sh`, run on the OCI box after `setup-oci.sh`, adds two
things:

- **Login alerts.** Every session opened or closed over ssh or on the console
  goes to the phone through the box's own ntfy, with the source address and
  the session's length. A `pam_exec` hook marked `optional`, sending in the
  background: it cannot refuse or delay a login. `tailscale ssh` bypasses PAM
  and is not reported.
- **Metrics.** node_exporter on `127.0.0.1:9100`, and `metrics-push.py`
  posting its output to **both** VictoriaMetrics stores every 30 s as
  `job="oci"`. Push, not scrape: the LAN has no route to the tailnet. Each
  store gets exactly one copy, with the same timestamp. The `OCI box`
  dashboard and the `oci` alert group read it.

The box needs no GitHub login: the repo is public, and `oci/update-oci.sh`
makes `/home/scripts/monitoring` an anonymous https checkout, updates the
watchdog, and runs `setup-oci-host.sh`:

```bash
sudo mkdir -p /home/scripts/monitoring && cd /home/scripts/monitoring
sudo curl -fsSLO https://raw.githubusercontent.com/eiyanproject/homelab-monitoring/main/oci/update-oci.sh
sudo bash update-oci.sh          # plan
sudo bash update-oci.sh --yes    # apply; --ignore-users a,b for automation
```

Afterwards, `sudo /home/scripts/monitoring/oci/update-oci.sh --yes` updates it.

## Publishing one dashboard read-only

Grafana's *shared dashboard* feature puts a single dashboard on an
unauthenticated URL: read-only, no nav, no Explore, no datasource access. The
rest of Grafana stays behind whatever protects it. `dashboards/proxmox-public.json`
is the copy meant for this.

It is a **copy** rather than the original because shared dashboards will not
render template variables. Both of the Proxmox dashboard's variables are host
filters defaulting to All, and an unfiltered query returns exactly what All
returned, so the copy shows the same data without the dropdowns.

> Two things the normal renderer forgives and the shared one does not: **every
> panel needs an `id`** (the shared page fetches data per panel id, so panels
> without one all collapse into a single merged panel), and **uncollapsed rows
> must hold their panels as siblings**, not nested. A dashboard exported by
> hand often has neither.

Behind Cloudflare Access, three paths must be excluded or the page loads as a
broken shell — the document, its data, and its assets are three separate
requests:

| Path | |
| --- | --- |
| `/public-dashboards` | the page |
| `/api/public` | panel queries |
| `/public` | the JS and CSS bundle |

A Bypass policy on those, scoped by path, leaves `/login`, `/d/*` and the rest
of `/api/*` protected.

The share URL carries a 32-hex token Grafana generates and will not let you
rename. `oci/add-dashboard-path.sh` puts a readable path in front of it:

```bash
sudo ./oci/add-dashboard-path.sh --token <32-hex> --path /homelab --yes
```

It edits the reverse proxy's config in place, backs it up, validates, and rolls
back if the reload fails. It emits a **redirect**, not a rewrite: Grafana is a
single-page app that routes on the browser's URL, so a rewritten request
arrives with the right HTML and then renders "Page not found". The clean path
is what you share; the token appears once the visitor lands.

## Adding your own services

There is a contract rather than per-service integration work — roughly fifteen
lines gets a service into dashboards, alerts and log search. See
[docs/SERVICE-CONTRACT.md](docs/SERVICE-CONTRACT.md).

## Features

- **Metrics for the whole cluster**: nodes, guests and storage, pushed by Proxmox with nothing installed on the hypervisor.
- **A complete second copy** of every metric on the other node, and a disk buffer that fills the gap after an outage.
- **Central logs** from the guests through rsyslog, searchable in VictoriaLogs, 30 days.
- **Alerting** with rules for the cluster, the guests, the stack itself and each registered service, delivered to ntfy, Discord or Telegram, with a "back to normal" message.
- **Dashboards** for Proxmox, the stack's own health, the OCI box and each registered service.
- **One read-only public dashboard** that can be shared without a login.
- **An off-site tier** on an OCI VM: ntfy, plus a watchdog that alerts when a node stops answering.
- **A control panel** to start, stop and promote services, change alert channels and credentials, and read logs, without a console.
- **A service contract** to add a service in about fifteen lines.

## Targets and limits

These are the targets the system is run against. They are statements of intent: nothing here is enforced by a test, and where a figure has not been measured it says so.

| | |
|---|---|
| Availability | Best effort for a home lab. One node may be down for **a day** with nothing lost, because the other holds a full copy. Both nodes down is not covered, except that the OCI watchdog says so within about 5 minutes. |
| Recovery | Rebuild a node from `bootstrap-lxc.sh` and let the peer refill it. History is expendable: **losing up to 90 days of metrics and 30 days of logs is acceptable**. Config lives in git and `.env`. |
| Response time | Dashboards load in **under 3 s** on the LAN. Not yet measured; memory is the only performance figure measured so far. |
| Storage growth | Retention caps it: metrics 90 d, logs 30 d (`METRICS_RETENTION`, `LOGS_RETENTION`), on a 40 GB disk per node. The current size and the growth per month are **not recorded yet**. Read them with `docker exec hm-victoriametrics du -sh /storage` and `docker exec hm-victorialogs du -sh /vlogs`. The guest disk-full alert covers the mon LXCs. |
| Sensitive data | The **logs may contain sensitive lines from guests** (commands, user names, addresses). They are LAN only and kept 30 days. Secrets in `.env` and the generated alerting files are git-ignored. Metrics hold no personal data. |
| Supported clients | A desktop browser. Grafana on a phone works for reading; the control panel is not designed for a phone. |

### The OCI box

ntfy and the watchdog listen on `127.0.0.1` behind Caddy and cloudflared, so **none of our ports needs to be open on the OCI security list**. The only inbound rule the repo depends on is SSH (22) for you, and 80/443 only if Caddy serves the site directly rather than through the tunnel. The actual security list lives in the OCI console, not in this repo: check it against this paragraph when you change it.

- **SSH**: logins are reported to the phone by `oci/setup-oci-host.sh` (`pam_exec`, sessions only, never failed attempts). `tailscale ssh` bypasses PAM and is not reported. The repo does not set `PasswordAuthentication` or `PermitRootLogin`; intended: keys only, no root login.
- **Patching**: the repo does not configure `unattended-upgrades`. OS packages are updated by hand with `apt`. `oci/update-oci.sh --yes` updates only this repo's own pieces (watchdog, host metrics, login hook). ntfy is installed once from the latest GitHub release `.deb`, so `apt` does not update it.

## Requirements

- Proxmox VE 9.0+ (built and run against 9.2)
- ~1.5 GB RAM and 40 GB disk per node
- Debian LXC template downloaded (`pveam available --section system | grep debian`)

## Licence

MIT
