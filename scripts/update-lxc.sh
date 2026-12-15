#!/usr/bin/env bash
# Updates one node's monitoring from its Proxmox host, in one go:
#   1. pulls this checkout (the host-side scripts)
#   2. optional snapshot of the mon LXC
#   3. runs scripts/update.sh inside the mon LXC (pull, new .env settings,
#      re-render, restart, health check)
#   4. host jobs: installs the gen-targets and report-snapshots crons if they
#      are missing, and refreshes the scrape target list now
#   5. optional (--logging): re-applies guest logging, including Docker
#      container logs - this restarts Docker in guests that run it
#   6. the after-update check (scripts/smoke.sh); on a failure it names the
#      part and points at the snapshot. It never rolls back by itself.
#
# RUN THIS ON THE PROXMOX HOST, once per node. Standalone works too - it
# turns /home/scripts/monitoring into the host checkout (in place: files
# already there stay) and carries on from there:
#
#   mkdir -p /home/scripts/monitoring && cd /home/scripts/monitoring
#   curl -fsSLO https://raw.githubusercontent.com/eiyanproject/homelab-monitoring/main/scripts/update-lxc.sh
#   bash update-lxc.sh --yes
#
# HM_HOST_DIR=/some/where picks another folder for the checkout.
#
# From the checkout:
#
#   ./scripts/update-lxc.sh                                  # plan only
#   ./scripts/update-lxc.sh --yes                            # update
#   ./scripts/update-lxc.sh --yes --role standby             # on the standby node, once
#   ./scripts/update-lxc.sh --yes --snapshot --logging       # everything
#
# The mon LXC is found by its /srv/monitoring/.env; pass --ctid if this node
# has more than one. Nothing is changed until you pass --yes.
set -euo pipefail

main() {
# Where this file sits, taken BEFORE the cd below (a relative $0 would
# resolve against the new directory).
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
cd "$(dirname "$0")/.."
ROOT="$PWD"
CTID=""; ROLE=""; SNAPSHOT="no"; LOGGING="no"; CONFIRM="no"; SELF_PULL="yes"
ORIG_ARGS=("$@")

die() { echo "error: $*" >&2; exit 1; }
say() { printf '\n\033[36m==>\033[0m %s\n' "$*"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ctid)     CTID="$2"; shift 2 ;;
    --role)     ROLE="$2"; shift 2 ;;
    --snapshot) SNAPSHOT="yes"; shift ;;
    --logging)  LOGGING="yes"; shift ;;
    --yes)      CONFIRM="yes"; shift ;;
    --no-self-pull) SELF_PULL="no"; shift ;;
    -h|--help)  sed -n '2,30p' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

command -v pct >/dev/null || die "pct not found - run this on the Proxmox host"
[[ -z "$ROLE" || "$ROLE" == primary || "$ROLE" == standby ]] || die "--role must be primary or standby"

# ---- 0. downloaded on its own (curl) --------------------------------------
# This script drives the repo's other host scripts, so it needs a checkout.
# A copy fetched with curl uses (or clones) the host checkout and hands over
# to the copy in there.
# Every system's host scripts live in a folder named after it, normally
# /home/scripts/monitoring. A downloaded copy sitting in a folder called
# "monitoring" makes THAT folder the checkout, wherever it is - so the folder
# you keep it in is the one that gets used. HM_HOST_DIR overrides both.
if [[ -n "${HM_HOST_DIR:-}" ]]; then HOST_DIR="$HM_HOST_DIR"
elif [[ "$(basename "$SCRIPT_DIR")" == monitoring ]]; then HOST_DIR="$SCRIPT_DIR"
else HOST_DIR="/home/scripts/monitoring"; fi
REPO="https://github.com/eiyanproject/homelab-monitoring.git"
BRANCH="main"
# "Not a git checkout" rather than "no gen-targets.sh next to it": an old
# copied-in folder of scripts (no .git) has them too, and would run them at
# whatever version it was copied at, forever. `-e .git`, not `git rev-parse`:
# rev-parse also says yes inside any PARENT repository.
if [[ ! -e "$ROOT/.git" ]]; then
  if [[ -e "$HOST_DIR/.git" ]]; then
    # An existing checkout may be months old - older than this script, as the
    # one on eiyan2 from the first install was. Bring it up to date before
    # handing over, or the file to hand over to may not exist yet.
    echo "updating the host checkout $HOST_DIR"
    if [[ -n "$(git -C "$HOST_DIR" status --porcelain --untracked-files=no)" ]]; then
      git -C "$HOST_DIR" stash push -q -m "update-lxc $(date +%F_%H%M)"
      echo "  local edits there were stashed (git -C $HOST_DIR stash list)"
    fi
    git -C "$HOST_DIR" fetch -q origin "$BRANCH"
    git -C "$HOST_DIR" checkout -q -f -B "$BRANCH" --track "origin/$BRANCH"
  else
    command -v git >/dev/null || { apt-get update -qq && apt-get install -y -qq git >/dev/null; }
    # Made into a checkout IN PLACE rather than cloned next to it: the folder
    # may already hold this very script and other files you put there.
    # Same-named repo files are overwritten with the current version; anything
    # else is left alone (git shows it as untracked).
    echo "making $HOST_DIR a checkout of $REPO ($BRANCH)"
    mkdir -p "$HOST_DIR"
    git -C "$HOST_DIR" init -q
    git -C "$HOST_DIR" remote add origin "$REPO" 2>/dev/null || git -C "$HOST_DIR" remote set-url origin "$REPO"
    git -C "$HOST_DIR" fetch -q origin "$BRANCH"
    git -C "$HOST_DIR" checkout -q -f -B "$BRANCH" --track "origin/$BRANCH"
  fi
  [[ -f "$HOST_DIR/scripts/update-lxc.sh" ]] || die "$HOST_DIR has no scripts/update-lxc.sh after updating it - check git -C $HOST_DIR log"
  exec bash "$HOST_DIR/scripts/update-lxc.sh" "${ORIG_ARGS[@]}"
fi

# ---- 1. this checkout ------------------------------------------------------
# Pull first and re-run the new copy, so the host scripts and the container
# are always the same version.
if [[ "$CONFIRM" == yes && "$SELF_PULL" == yes && -e "$ROOT/.git" ]]; then
  if [[ -z "$(git -C "$ROOT" status --porcelain --untracked-files=no)" ]]; then
    before=$(git -C "$ROOT" rev-parse --short HEAD)
    git -C "$ROOT" pull --ff-only -q || die "could not pull $ROOT"
    after=$(git -C "$ROOT" rev-parse --short HEAD)
    if [[ "$before" != "$after" ]]; then
      echo "host checkout $before -> $after, re-running the new version"
      exec "$ROOT/scripts/update-lxc.sh" "${ORIG_ARGS[@]}" --no-self-pull
    fi
  else
    echo "note: $ROOT has local edits - not pulling the host checkout"
  fi
fi

# ---- find the mon LXC ------------------------------------------------------
if [[ -z "$CTID" ]]; then
  found=()
  while read -r id; do
    pct exec "$id" -- test -f /srv/monitoring/.env 2>/dev/null && found+=("$id")
  done < <(pct list 2>/dev/null | awk 'NR>1 && $2=="running"{print $1}')
  [[ ${#found[@]} -eq 1 ]] || die "found ${#found[@]} mon LXCs on this node (${found[*]:-none}) - pass --ctid"
  CTID=${found[0]}
fi
[[ "$(pct status "$CTID" 2>/dev/null)" == "status: running" ]] || die "CT $CTID is not running"
pct exec "$CTID" -- test -f /srv/monitoring/.env || die "CT $CTID has no /srv/monitoring/.env"

ct_env() { pct exec "$CTID" -- sh -c "grep -E '^$1=' /srv/monitoring/.env | head -1 | cut -d= -f2-" 2>/dev/null | sed 's/^"//; s/"$//' || true; }

HN=$(pct config "$CTID" | awk '/^hostname:/ {print $2}')
CT_IP=$(pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{print $1}')
PEER=$(ct_env PEER_IP)
pct exec "$CTID" -- git -C /srv/monitoring fetch -q 2>/dev/null || true
CURRENT=$(pct exec "$CTID" -- git -C /srv/monitoring rev-parse --short HEAD 2>/dev/null || echo "?")
LATEST=$(pct exec "$CTID" -- git -C /srv/monitoring rev-parse --short '@{u}' 2>/dev/null || echo "?")
case "$(ct_env ALERTING_DIR)" in *alerting-disabled*) CUR_ROLE=standby ;; *) CUR_ROLE=primary ;; esac
TZ_HOST=$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo UTC)
SNAPNAME="pre_hm_update_$(date +%Y%m%d_%H%M)"

# Cron lines. Output goes to syslog: a cron job whose output is discarded
# fails silently, which is how both stopped unnoticed.
CRON_TARGETS="*/5 * * * * ${ROOT}/scripts/gen-targets.sh --ctid ${CTID} --quiet 2>&1 | logger -t gen-targets"
CRON_SNAPS="7 * * * * ${ROOT}/scripts/report-snapshots.sh --target ${CT_IP} --quiet 2>&1 | logger -t report-snapshots"
CR=$(crontab -l 2>/dev/null || true)
cron_todo=()
grep -q 'MAILTO=""' <<<"$CR" || cron_todo+=('MAILTO=""')
# A cron line that exists but runs a script from somewhere else (an old
# copied-in folder) is replaced: it would keep running the old version.
if ! grep -qF "${ROOT}/scripts/gen-targets.sh" <<<"$CR"; then
  grep -q 'gen-targets' <<<"$CR" && cron_todo+=("gen-targets (repoint to $ROOT)") || cron_todo+=("gen-targets every 5 min")
fi
if ! grep -qF "${ROOT}/scripts/report-snapshots.sh" <<<"$CR"; then
  grep -q 'report-snapshots' <<<"$CR" && cron_todo+=("report-snapshots (repoint to $ROOT)") || cron_todo+=("report-snapshots hourly")
fi

cat <<PLAN

  Plan
  ----
  host scripts  $ROOT $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo "(not a git checkout - clone the repo here so it can update itself)")
  mon LXC       $CTID  ($HN, ${CT_IP:-no ip})
  version       $CURRENT -> $LATEST
  role          $CUR_ROLE$( [[ -n "$ROLE" && "$ROLE" != "$CUR_ROLE" ]] && echo " -> $ROLE" )
  snapshot      $( [[ "$SNAPSHOT" == yes ]] && echo "$SNAPNAME" || echo "none (pass --snapshot for a rollback point)" )
  crons         $( [[ ${#cron_todo[@]} -eq 0 ]] && echo "already installed" || echo "add: ${cron_todo[*]}" )
  targets       regenerate guests.json now (only guests answering on :9100)
  guest logs    $( [[ "$LOGGING" == yes ]] && echo "re-apply to every running guest -> ${CT_IP}, this host's journal -> ${PEER:-$CT_IP}; Docker switched to journald (restarts Docker in those guests)" || echo "unchanged (pass --logging to re-apply)" )
  timezone      $TZ_HOST (used for ALERT_TIMEZONE if .env has none)
$( for old in /srv/homelab-monitoring /home/script/scripts /home/script/monitoring /home/scripts/monitoring; do [[ -e "$old" && "$old" != "$ROOT" ]] && echo "  old copy      $old is no longer used once the crons are repointed - delete it when this run is done"; done; true )

PLAN

if [[ "$CONFIRM" != "yes" ]]; then
  echo "  Dry run. Nothing was changed. Re-run with --yes to apply."
  exit 0
fi

# ---- 2. snapshot -----------------------------------------------------------
if [[ "$SNAPSHOT" == yes ]]; then
  say "Snapshot $SNAPNAME"
  pct snapshot "$CTID" "$SNAPNAME" --description "before homelab-monitoring update ($CURRENT -> $LATEST)"
fi

# ---- 3. the stack ----------------------------------------------------------
# The container's code is brought up to date FROM HERE first, then its own
# update.sh runs. Otherwise a checkout older than update.sh (mon-eiyan2 sat
# at 5a025e5) has no update.sh to run, and could never update itself.
say "Pulling the code in CT $CTID"
pct exec "$CTID" -- bash -c '
  set -e
  cd /srv/monitoring
  git rev-parse --git-dir >/dev/null 2>&1 || { echo "  /srv/monitoring is not a git checkout - re-run bootstrap-lxc.sh"; exit 1; }
  # Hand edits to tracked files would block the pull. Stashed, not thrown
  # away: "git -C /srv/monitoring stash list" shows them, "stash pop" restores.
  if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    echo "  local edits in tracked files - stashed:"
    git status --short --untracked-files=no | sed "s/^/    /"
    git stash push -q -m "update-lxc $(date +%F_%H%M)"
  fi
  before=$(git rev-parse --short HEAD)
  git fetch -q origin
  # Bootstrap clones with --depth 1; a fast-forward can still fail on a
  # shallow history, and the tree is clean by now, so reset is safe.
  git merge -q --ff-only "@{u}" 2>/dev/null || git reset -q --hard "@{u}"
  after=$(git rev-parse --short HEAD)
  if [ "$before" = "$after" ]; then
    echo "  at $after (no new commits)"
  else
    echo "  $before -> $after"
    git --no-pager log --oneline "$before..$after" 2>/dev/null | sed "s/^/    /" | head -20 || true
  fi
'

say "Updating the stack in CT $CTID"
ROLE_ARG=(); [[ -n "$ROLE" ]] && ROLE_ARG=(--role "$ROLE")
pct exec "$CTID" -- env HM_TIMEZONE="$TZ_HOST" bash /srv/monitoring/scripts/update.sh --no-pull "${ROLE_ARG[@]}"

# ---- 4. host jobs ----------------------------------------------------------
say "Host jobs"
chmod +x "$ROOT"/scripts/*.sh
if [[ ${#cron_todo[@]} -gt 0 ]]; then
  {
    grep -q 'MAILTO=""' <<<"$CR" || echo 'MAILTO=""'
    # Every other line is kept as it is; ours are replaced, not duplicated.
    [[ -n "$CR" ]] && grep -vE 'gen-targets|report-snapshots' <<<"$CR" || true
    echo "$CRON_TARGETS"
    echo "$CRON_SNAPS"
  } | crontab -
  echo "  crons installed: ${cron_todo[*]}"
else
  echo "  crons already installed"
fi
"$ROOT/scripts/gen-targets.sh" --ctid "$CTID" | sed 's/^/  /'
"$ROOT/scripts/report-snapshots.sh" --target "$CT_IP" --quiet || echo "  warning: report-snapshots failed"

# ---- 5. guest logging ------------------------------------------------------
if [[ "$LOGGING" == yes ]]; then
  say "Guest logging"
  HOST_ARGS=(); [[ -n "$PEER" ]] && HOST_ARGS=(--host-collector "$PEER")
  "$ROOT/scripts/setup-guest-logging.sh" --collector "$CT_IP" "${HOST_ARGS[@]}" --docker-journald --yes
  echo "  Docker guests switched to journald: recreate their containers"
  echo "  (docker compose up -d --force-recreate in each project) to move them over."
fi

say "Status"
"$ROOT/scripts/status.sh" --mon "$CT_IP" --ctid "$CTID" || true

say "After-update check"
# Read-only; it never rolls back by itself.
if ! "$ROOT/scripts/smoke.sh" "http://$CT_IP"; then
  echo >&2
  echo "  error: the after-update check failed (the FAIL lines above). The update is in place." >&2
  if [[ "$SNAPSHOT" == yes ]]; then
    echo "  To go back: pct rollback $CTID $SNAPNAME" >&2
  else
    echo "  There is no snapshot from this run (it was started without --snapshot)." >&2
  fi
  exit 1
fi

if [[ "$SNAPSHOT" == yes ]]; then
  cat <<SNAP

  Roll back:         pct rollback $CTID $SNAPNAME
  Delete when happy: pct delsnapshot $CTID $SNAPNAME
  (snapshots older than 14 days raise a monitoring alert)
SNAP
fi
}

main "$@"
