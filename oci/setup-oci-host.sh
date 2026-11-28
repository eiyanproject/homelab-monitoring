#!/usr/bin/env bash
# Watches the OCI box itself. Run AFTER setup-oci.sh, on the same host.
# Normally run for you by update-oci.sh, which also fetches the repo.
#
#   sudo ./setup-oci-host.sh            # dry run: prints the plan
#   sudo ./setup-oci-host.sh --yes
#
# Two things, either can be skipped:
#
#   login alerts  every session opened or closed over ssh or on the console
#                 goes to your phone through this box's own ntfy
#   metrics       node_exporter (localhost only) plus a small pusher that posts
#                 its metrics to BOTH homelab VictoriaMetrics stores - the LAN
#                 cannot reach this box, so it cannot be scraped (Outside tier)
#
# Reuses NTFY_URL and NTFY_TOKEN from /etc/hm-watchdog/watchdog.env, so no new
# credentials. Native packages and systemd, no Docker - same reason as ntfy.
set -euo pipefail

CONFIRM="no"; DO_LOGIN="yes"; DO_METRICS="yes"; IGNORE_USERS=""
PUSH_TARGETS="http://192.168.0.200:8428,http://192.168.0.201:8428"
INSTANCE="oci"
# Units shown on the dashboard. ssh is socket-activated on current Ubuntu, so
# ssh.service is normally inactive and ssh.socket is the one that matters.
UNITS="ssh|ntfy|hm-watchdog|hm-metrics-push|caddy|cloudflared|tailscaled"
WD_ENV=/etc/hm-watchdog/watchdog.env

die() { echo "error: $*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --push-targets) PUSH_TARGETS="$2"; shift 2 ;;
    --instance)     INSTANCE="$2"; shift 2 ;;
    --units)        UNITS="$2"; shift 2 ;;
    --ignore-users) IGNORE_USERS="$2"; shift 2 ;;
    --no-login)     DO_LOGIN="no"; shift ;;
    --no-metrics)   DO_METRICS="no"; shift ;;
    --yes)          CONFIRM="yes"; shift ;;
    -h|--help)      sed -n '2,18p' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[[ $EUID -eq 0 ]] || die "run with sudo"
SRC_DIR="$(cd "$(dirname "$0")" && pwd)"

NTFY_URL=""; NTFY_TOKEN=""
if [[ "$DO_LOGIN" == yes ]]; then
  [[ -r "$WD_ENV" ]] || die "$WD_ENV not found - run setup-oci.sh first, or pass --no-login"
  NTFY_URL=$(sed -n 's/^NTFY_URL=//p' "$WD_ENV" | tail -1)
  NTFY_TOKEN=$(sed -n 's/^NTFY_TOKEN=//p' "$WD_ENV" | tail -1)
  [[ -n "$NTFY_URL" ]] || die "NTFY_URL is empty in $WD_ENV"
fi

cat <<PLAN

  Plan
  ----
  login alerts   ${DO_LOGIN}$( [[ $DO_LOGIN == yes ]] && echo "  -> ${NTFY_URL}  (pam_exec in /etc/pam.d/sshd and /etc/pam.d/login)" )
  ignore users   ${IGNORE_USERS:-none}
  metrics        ${DO_METRICS}$( [[ $DO_METRICS == yes ]] && echo "  -> ${PUSH_TARGETS}" )
  labels         job=oci instance=${INSTANCE}
  units watched  ${UNITS}

PLAN

if [[ "$CONFIRM" != "yes" ]]; then
  echo "  Dry run. Re-run with --yes to apply."
  exit 0
fi

install -d -m 755 /etc/hm-oci /opt/hm-oci

# --- login alerts ----------------------------------------------------------
if [[ "$DO_LOGIN" == yes ]]; then
  echo "==> login alerts"
  command -v curl >/dev/null || apt-get install -y -qq curl
  command -v setsid >/dev/null || die "setsid missing (util-linux)"
  install -m 755 "${SRC_DIR}/login-notify.sh" /usr/local/sbin/hm-login-notify
  umask 077
  cat > /etc/hm-oci/login-notify.env <<EOF
# Managed by setup-oci-host.sh. Root-only: it holds the publish token.
NTFY_URL=${NTFY_URL}
NTFY_TOKEN=${NTFY_TOKEN}
# Comma-separated users whose sessions are not reported (automation).
IGNORE_USERS=${IGNORE_USERS}
EOF
  umask 022
  chmod 600 /etc/hm-oci/login-notify.env

  LINE="session optional pam_exec.so quiet /usr/local/sbin/hm-login-notify"
  for f in /etc/pam.d/sshd /etc/pam.d/login; do
    [[ -f "$f" ]] || continue
    if grep -qF "/usr/local/sbin/hm-login-notify" "$f"; then
      echo "    $f already hooked"
    else
      cp -p "$f" "$f.hm-backup"
      printf '\n# homelab-monitoring: login/logout to the phone. optional = can never block a login.\n%s\n' "$LINE" >> "$f"
      echo "    hooked $f (backup: $f.hm-backup)"
    fi
  done
  if command -v sshd >/dev/null && ! sshd -T 2>/dev/null | grep -qi '^usepam yes'; then
    echo "    WARNING: sshd has UsePAM off - ssh logins will NOT be reported"
  fi
fi

# --- metrics ---------------------------------------------------------------
if [[ "$DO_METRICS" == yes ]]; then
  echo "==> node_exporter"
  if ! dpkg -s prometheus-node-exporter >/dev/null 2>&1; then
    # --no-install-recommends skips the collectors package and its timers
    # (smartmon, apt, ...) - memory this box does not have.
    apt-get install -y -qq --no-install-recommends prometheus-node-exporter
  fi
  # The flag was renamed in node_exporter 1.1: Ubuntu 20.04 ships 0.18.1,
  # which knows only unit-whitelist and exits at once on unit-include.
  # Ask the installed binary instead of assuming.
  UNIT_FLAG="unit-include"
  prometheus-node-exporter --help 2>&1 | grep -q 'collector.systemd.unit-include' || UNIT_FLAG="unit-whitelist"
  echo "    $(prometheus-node-exporter --version 2>&1 | head -1 | cut -d' ' -f1-3), --collector.systemd.${UNIT_FLAG}"
  cat > /etc/default/prometheus-node-exporter <<EOF
# Managed by setup-oci-host.sh. Localhost only: the pusher reads it, nobody else.
# [.] rather than \. - this value passes through systemd's EnvironmentFile
# unescaping and then \$ARGS splitting, and a bracket survives both unchanged.
ARGS="--web.listen-address=127.0.0.1:9100 --collector.systemd --collector.systemd.${UNIT_FLAG}=(${UNITS})[.](service|socket)"
EOF
  systemctl enable prometheus-node-exporter >/dev/null 2>&1 || true
  systemctl restart prometheus-node-exporter
  # A 1/8-OCPU box can take a while; give it 20 s, and on failure show why.
  ok="no"
  for _ in $(seq 1 20); do
    if curl -fs http://127.0.0.1:9100/metrics 2>/dev/null | grep -q '^node_boot_time_seconds'; then ok="yes"; break; fi
    sleep 1
  done
  if [[ "$ok" != yes ]]; then
    journalctl -u prometheus-node-exporter -n 15 --no-pager 2>/dev/null | sed 's/^/    /' || true
    die "node_exporter is not answering on 127.0.0.1:9100 (its log is above)"
  fi

  echo "==> metrics pusher"
  install -m 755 "${SRC_DIR}/metrics-push.py" /opt/hm-oci/metrics-push.py
  cat > /etc/hm-oci/push.env <<EOF
# Managed by setup-oci-host.sh
SOURCE_URL=http://127.0.0.1:9100/metrics
PUSH_TARGETS=${PUSH_TARGETS}
PUSH_INTERVAL=30
JOB=oci
INSTANCE=${INSTANCE}
EOF
  install -m 644 "${SRC_DIR}/hm-metrics-push.service" /etc/systemd/system/hm-metrics-push.service
  systemctl daemon-reload
  systemctl enable hm-metrics-push >/dev/null 2>&1 || true
  systemctl restart hm-metrics-push
  sleep 3
  systemctl is-active --quiet hm-metrics-push || die "pusher failed - journalctl -u hm-metrics-push"

  # Prove it landed, rather than trusting that it ran.
  echo "    waiting for the first push to be searchable..."
  sleep 35
  IFS=, read -ra TS <<< "$PUSH_TARGETS"
  for t in "${TS[@]}"; do
    n=$(curl -fs -m 10 "$t/api/v1/query" --data-urlencode "query=oci_push_up{instance=\"${INSTANCE}\"}" \
        | grep -o '"value"' | wc -l || true)
    if [[ "$n" -ge 1 ]]; then echo "    $t: receiving"; else echo "    $t: NOT receiving yet - journalctl -u hm-metrics-push"; fi
  done
fi

cat <<NEXT

  Done.

  Test the login alert WITHOUT closing this session: open a second ssh
  session, check your phone, close it, check again. If anything is wrong,
  remove the last two lines of /etc/pam.d/sshd (backup next to it).

  Grafana: the "OCI box" dashboard in the Homelab folder, and the "oci"
  alert group, arrive with the next update.sh on the monitoring nodes.

NEXT
