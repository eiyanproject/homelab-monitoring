#!/usr/bin/env bash
# Installs or updates everything this repo puts on the OCI box, in one go:
#   1. makes /home/scripts/monitoring a checkout of the PUBLIC repo over plain
#      https - no GitHub login, no key, nothing stored - and pulls it
#   2. the watchdog: installs the current watchdog.py if it differs, adds the
#      delivery check to watchdog.env if missing, restarts it
#   3. runs setup-oci-host.sh: login alerts, node_exporter and the pusher
#
# Standalone, the first time (and any time after):
#
#   sudo mkdir -p /home/scripts/monitoring && cd /home/scripts/monitoring
#   sudo curl -fsSLO https://raw.githubusercontent.com/eiyanproject/homelab-monitoring/main/oci/update-oci.sh
#   sudo bash update-oci.sh            # plan only
#   sudo bash update-oci.sh --yes      # apply
#
# Later: sudo /home/scripts/monitoring/oci/update-oci.sh --yes
# Extra arguments go to setup-oci-host.sh (--ignore-users a,b, --no-login ...).
# HM_HOST_DIR=/some/where picks another folder for the checkout.
set -euo pipefail

main() {
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO="https://github.com/eiyanproject/homelab-monitoring.git"
BRANCH="main"
HOST_DIR="${HM_HOST_DIR:-/home/scripts/monitoring}"
CONFIRM="no"
for a in "$@"; do [[ "$a" == --yes ]] && CONFIRM="yes"; done

die() { echo "error: $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "run with sudo"

# ---- 1. the checkout --------------------------------------------------------
# Running from inside an up-to-date checkout? Then carry on. Otherwise make or
# update the checkout and hand over to the copy in it, so a curl'd copy never
# runs stale.
if [[ "${HM_OCI_HANDED_OVER:-}" != yes ]]; then
  command -v git >/dev/null || { apt-get update -qq && apt-get install -y -qq git >/dev/null; }
  if [[ -e "$HOST_DIR/.git" ]]; then
    echo "updating $HOST_DIR"
    if [[ -n "$(git -C "$HOST_DIR" status --porcelain --untracked-files=no)" ]]; then
      git -C "$HOST_DIR" stash push -q -m "update-oci $(date +%F_%H%M)"
      echo "  local edits stashed (git -C $HOST_DIR stash list)"
    fi
  else
    # In place, not cloned next to it: the folder may already hold this very
    # script. Same-named repo files are overwritten, anything else stays.
    echo "making $HOST_DIR a checkout of $REPO ($BRANCH) - public, no login"
    mkdir -p "$HOST_DIR"
    git -C "$HOST_DIR" init -q
    git -C "$HOST_DIR" remote add origin "$REPO" 2>/dev/null || git -C "$HOST_DIR" remote set-url origin "$REPO"
  fi
  # Anonymous https: a credential helper or a stored login is never asked for.
  GIT_TERMINAL_PROMPT=0 git -C "$HOST_DIR" -c credential.helper= fetch -q --depth 1 origin "$BRANCH" \
    || die "cannot fetch $REPO - is github.com reachable from this box?"
  git -C "$HOST_DIR" checkout -q -f -B "$BRANCH" FETCH_HEAD
  echo "  at $(git -C "$HOST_DIR" log -1 --format='%h %s')"
  [[ -f "$HOST_DIR/oci/update-oci.sh" ]] || die "$HOST_DIR has no oci/update-oci.sh after fetching"
  HM_OCI_HANDED_OVER=yes exec bash "$HOST_DIR/oci/update-oci.sh" "$@"
fi

OCI_DIR="$HOST_DIR/oci"
[[ "$SCRIPT_DIR" == "$OCI_DIR" ]] || die "expected to run from $OCI_DIR, not $SCRIPT_DIR"

# ---- 2. the watchdog --------------------------------------------------------
WD_PY=/opt/hm-watchdog/watchdog.py
WD_ENV=/etc/hm-watchdog/watchdog.env
if [[ -f "$WD_PY" ]]; then
  wd_new="no"; cmp -s "$OCI_DIR/watchdog.py" "$WD_PY" || wd_new="yes"
  dc_missing="no"; grep -q '^DELIVERY_CHECK=' "$WD_ENV" 2>/dev/null || dc_missing="yes"
  echo
  echo "  watchdog       new version: $wd_new, delivery check to add: $dc_missing"
  if [[ "$CONFIRM" == yes && ( "$wd_new" == yes || "$dc_missing" == yes ) ]]; then
    install -m 755 "$OCI_DIR/watchdog.py" "$WD_PY"
    if [[ "$dc_missing" == yes ]]; then
      printf '%s\n' "# Added by update-oci.sh: ask the polled VictoriaMetrics whether Grafana's" \
        "# notifications are failing, and say so through this box's own ntfy." \
        "DELIVERY_CHECK=yes" "DELIVERY_INTERVAL=600" >> "$WD_ENV"
    fi
    systemctl restart hm-watchdog
    sleep 2
    systemctl is-active --quiet hm-watchdog || die "watchdog failed after update - journalctl -u hm-watchdog"
    echo "  watchdog       updated and running"
  fi
else
  echo "  watchdog       not installed - run $OCI_DIR/setup-oci.sh first (ntfy + watchdog)"
fi

# ---- 3. the box itself ------------------------------------------------------
exec bash "$OCI_DIR/setup-oci-host.sh" "$@"
}

main "$@"
