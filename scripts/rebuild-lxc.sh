#!/usr/bin/env bash
# Rebuilds one node's mon LXC from scratch - same CTID, IP, hostname - and puts
# its data back. Used to shrink the disk (an LXC rootfs can grow, never
# shrink) or to start again from a clean container.
#
# RUN THIS ON THE PROXMOX HOST that owns the container, from the host checkout
# (/home/scripts/monitoring). Rebuild one node at a time: the OTHER node must
# be up, because the metrics come from it.
#
#   ./scripts/rebuild-lxc.sh --ctid 200 --peer-ctid 201                 # plan only
#   ./scripts/rebuild-lxc.sh --ctid 200 --peer-ctid 201 --yes           # rebuild at 20 GB
#   ./scripts/rebuild-lxc.sh --ctid 201 --peer-ctid 200 --role standby --yes
#
# Where each piece of data comes from:
#   metrics   the PEER's VictoriaMetrics (vmagent writes every sample to both
#             nodes, so the peer holds a full copy, including whatever arrives
#             while this node is down - its vmagent buffers that and replays it)
#   logs      THIS container, saved before it is destroyed (guests ship logs to
#             their own node only - the peer does not have them)
#   Grafana, .env, targets, vmagent's queue   THIS container, saved likewise
#
# Steps, each recorded in the work folder when it finishes:
#   record  -> stop -> backup (vzdump) -> save -> destroy -> create (20 GB)
#   -> restore -> metrics (from peer) -> start -> verify
# If a run stops part-way, run the same command again: it carries on from the
# step that did not finish. A half-made new container from a failed create is
# removed and made again automatically. Nothing needs cleaning up by hand.
#
# Options:
#   --disk N           new rootfs size in GB (default 20)
#   --role R           primary|standby after the rebuild (default: keep current)
#   --dump-storage S   where the vzdump rollback copy goes (default local)
#   --workdir D        where saved data and progress live
#                      (default /var/lib/vz/hm-rebuild/<ctid>)
#   --peer-host IP     the peer's Proxmox host, if it cannot be found from
#                      /etc/pve/.members
#
# Nothing is changed until you pass --yes.
set -euo pipefail

main() {
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
CTID=""; PEER_CTID=""; DISK=""; ROLE=""; DUMP_STORAGE="local"; WORKDIR=""
PEER_HOST=""; CONFIRM="no"; SELF_PULL="yes"
ORIG_ARGS=("$@")
PROJ="homelab-monitoring"              # compose project name -> volume prefix
SAVED_VOLUMES="vl-data grafana-data vmagent-buffer"
CT_TMP="/var/tmp/hm-vmbackup"          # metrics copy in transit, in each CT

die()  { printf '\n\033[31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }
say()  { printf '\n\033[36m==>\033[0m %s\n' "$*"; }
warn() { printf '  \033[33mwarning:\033[0m %s\n' "$*"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ctid)         CTID="$2"; shift 2 ;;
    --peer-ctid)    PEER_CTID="$2"; shift 2 ;;
    --disk)         DISK="$2"; shift 2 ;;
    --role)         ROLE="$2"; shift 2 ;;
    --dump-storage) DUMP_STORAGE="$2"; shift 2 ;;
    --workdir)      WORKDIR="$2"; shift 2 ;;
    --peer-host)    PEER_HOST="$2"; shift 2 ;;
    --yes)          CONFIRM="yes"; shift ;;
    --no-self-pull) SELF_PULL="no"; shift ;;
    -h|--help)      sed -n '2,42p' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

command -v pct >/dev/null || die "pct not found - run this on the Proxmox host"
[[ -n "$CTID" ]]      || die "--ctid is required (the mon LXC to rebuild)"
[[ -n "$PEER_CTID" ]] || die "--peer-ctid is required (the OTHER node's mon LXC - the metrics come from it)"
[[ "$CTID" != "$PEER_CTID" ]] || die "--ctid and --peer-ctid are the same"
[[ -z "$ROLE" || "$ROLE" == primary || "$ROLE" == standby ]] || die "--role must be primary or standby"
[[ -z "$DISK" || "$DISK" =~ ^[0-9]+$ ]] || die "--disk is a whole number of GB"
WORKDIR=${WORKDIR:-/var/lib/vz/hm-rebuild/$CTID}
STATE="$WORKDIR/state"; PARAMS="$WORKDIR/params"

# ---- this checkout ---------------------------------------------------------
# Same as update-lxc.sh: pull first and re-run the new copy, so the scripts
# this one drives (bootstrap-lxc.sh, update.sh) are the current version.
if [[ "$CONFIRM" == yes && "$SELF_PULL" == yes && -e "$ROOT/.git" ]]; then
  if [[ -z "$(git -C "$ROOT" status --porcelain --untracked-files=no)" ]]; then
    before=$(git -C "$ROOT" rev-parse --short HEAD)
    git -C "$ROOT" pull --ff-only -q || die "could not pull $ROOT"
    after=$(git -C "$ROOT" rev-parse --short HEAD)
    if [[ "$before" != "$after" ]]; then
      echo "host checkout $before -> $after, re-running the new version"
      exec "$ROOT/scripts/rebuild-lxc.sh" "${ORIG_ARGS[@]}" --no-self-pull
    fi
  else
    echo "note: $ROOT has local edits - not pulling the host checkout"
  fi
fi
[[ -x "$ROOT/scripts/bootstrap-lxc.sh" || -f "$ROOT/scripts/bootstrap-lxc.sh" ]] \
  || die "no scripts/bootstrap-lxc.sh next to this script"

# ---- progress --------------------------------------------------------------
done_step() { [[ -f "$STATE" ]] && grep -qx "$1" "$STATE"; }
mark()      { echo "$1" >> "$STATE"; }
param()     { grep -E "^$1=" "$PARAMS" 2>/dev/null | head -1 | cut -d= -f2- || true; }
STEPS=(record stop backup save destroy create restore metrics start verify)

# A finished run leaves its folder behind; a new run on the same CTID starts
# over and keeps the old one under a dated name.
if [[ -f "$STATE" ]] && done_step verify; then
  if [[ "$CONFIRM" == yes ]]; then
    mv "$WORKDIR" "$WORKDIR.done-$(date +%Y%m%d_%H%M)"
  else
    echo "  A previous rebuild of CT $CTID finished; --yes starts a new one (the old folder is kept)."
    STATE="/nonexistent"; PARAMS="/nonexistent"
  fi
fi

ct()  { pct exec "$CTID" -- "$@"; }
ct_sh() { pct exec "$CTID" -- sh -c "$1"; }
ct_env() { ct_sh "grep -E '^$1=' /srv/monitoring/.env | head -1 | cut -d= -f2-" 2>/dev/null | sed 's/^"//; s/"$//' || true; }
ct_running() { [[ "$(pct status "$CTID" 2>/dev/null)" == "status: running" ]]; }

# ---- the peer --------------------------------------------------------------
# VMIDs are cluster-wide; the folder its config sits in names its node.
PEER_CONF=$(ls /etc/pve/nodes/*/lxc/"$PEER_CTID".conf 2>/dev/null | head -1 || true)
[[ -n "$PEER_CONF" ]] || die "CT $PEER_CTID not found on any node of this cluster"
PEER_NODE=$(basename "$(dirname "$(dirname "$PEER_CONF")")")
THIS_NODE=$(hostname)
if [[ "$PEER_NODE" != "$THIS_NODE" && -z "$PEER_HOST" ]]; then
  PEER_HOST=$(sed -n "s/.*\"$PEER_NODE\": *{[^}]*\"ip\": *\"\([^\"]*\)\".*/\1/p" /etc/pve/.members 2>/dev/null | head -1 || true)
  [[ -n "$PEER_HOST" ]] || die "could not find $PEER_NODE's address in /etc/pve/.members - pass --peer-host"
fi
# `pct exec` only works on the CT's own host, so the peer is reached through
# its host over the cluster's root ssh.
peer_sh() {
  if [[ "$PEER_NODE" == "$THIS_NODE" ]]; then
    pct exec "$PEER_CTID" -- sh -c "$1"
  else
    ssh -o BatchMode=yes -o ConnectTimeout=10 "root@$PEER_HOST" "pct exec $PEER_CTID -- sh -c $(printf '%q' "$1")"
  fi
}
q_vm()   { printf "curl -fsS --max-time 20 http://127.0.0.1:8428/api/v1/query --data-urlencode %q" "query=$1"; }
q_logs() { printf "curl -fsS --max-time 20 http://127.0.0.1:9428/select/logsql/query --data-urlencode %q" "query=$1"; }
num_vm()   { grep -o '"value":\[[^]]*\]' | head -1 | sed 's/.*,"\([^"]*\)"\]/\1/' || true; }
num_logs() { grep -o '"n":"[0-9]*"' | head -1 | tr -dc '0-9' || true; }
# Series that had data 30 days ago: the same on both nodes if history is whole.
HIST_Q='count(last_over_time(up[1h] offset 30d))'
LOGS_Q='_time:30d | stats count() as n'

# ---- record ----------------------------------------------------------------
# Taken from the live container once, then read back on every resume - by
# then the container may no longer exist.
if ! done_step record; then
  pct config "$CTID" >/dev/null 2>&1 || die "CT $CTID does not exist on this node ($THIS_NODE)"
  ct_running || die "CT $CTID is not running - start it first, its data is read from inside"
  ct test -f /srv/monitoring/.env || die "CT $CTID has no /srv/monitoring/.env - is it a mon LXC?"
  CONF=$(pct config "$CTID")
  cget() { awk -v k="$1:" '$1==k {sub(/^[^ ]+ /,""); print; exit}' <<<"$CONF"; }
  NET0=$(cget net0)
  nget() { tr ',' '\n' <<<"$NET0" | sed -n "s/^$1=//p" | head -1; }
  ROOTFS=$(cget rootfs)
  case "$(ct_env ALERTING_DIR)" in *alerting-disabled*) CUR_ROLE=standby ;; *) CUR_ROLE=primary ;; esac
  # Keys bootstrap-lxc.sh does not set are listed so nothing is lost quietly.
  EXTRA=$(sed '/^\[/,$d' <<<"$CONF" | awk -F: '{print $1}' \
    | grep -vxE 'arch|cores|features|hostname|memory|net0|ostype|rootfs|swap|unprivileged|onboot|digest|parent|lock' \
    | tr '\n' ' ' || true)
  P_HOSTNAME=$(cget hostname); P_CORES=$(cget cores); P_MEMORY=$(cget memory)
  P_IP=$(nget ip); P_GW=$(nget gw); P_BRIDGE=$(nget bridge)
  P_STORAGE=${ROOTFS%%:*}; P_OLDSIZE=$(sed -n 's/.*size=\([^,]*\).*/\1/p' <<<"$ROOTFS")
  P_PEER_IP=$(ct_env PEER_IP); P_LEAN=$(ct_env LEAN_MODE)
  P_REPO=$(ct git -C /srv/monitoring remote get-url origin 2>/dev/null || echo "https://github.com/eiyanproject/homelab-monitoring.git")
  P_SNAPS=$(pct listsnapshot "$CTID" 2>/dev/null | grep -v current | awk '{print $2}' | tr '\n' ' ' || true)
  P_HIST=$(ct_sh "$(q_vm "$HIST_Q")" 2>/dev/null | num_vm)
  P_LOGS=$(ct_sh "$(q_logs "$LOGS_Q")" 2>/dev/null | num_logs)
  [[ -n "$P_IP" && -n "$P_GW" && -n "$P_HOSTNAME" && -n "$P_PEER_IP" ]] \
    || die "could not read hostname/ip/gw/PEER_IP from CT $CTID"
  [[ "$P_IP" == */* ]] || die "CT $CTID's ip ($P_IP) is not a static CIDR address"
  NEW_ROLE=${ROLE:-$CUR_ROLE}; NEW_DISK=${DISK:-20}
else
  P_HOSTNAME=$(param hostname); P_CORES=$(param cores); P_MEMORY=$(param memory)
  P_IP=$(param ip); P_GW=$(param gw); P_BRIDGE=$(param bridge); P_STORAGE=$(param storage)
  P_OLDSIZE=$(param oldsize); P_PEER_IP=$(param peer_ip); P_LEAN=$(param lean)
  P_REPO=$(param repo); P_SNAPS=$(param snaps); P_HIST=$(param hist); P_LOGS=$(param logs)
  CUR_ROLE=$(param cur_role); EXTRA=$(param extra)
  NEW_ROLE=$(param role); NEW_DISK=$(param disk)
  [[ -z "$ROLE" || "$ROLE" == "$NEW_ROLE" ]] || warn "resuming: keeping role $NEW_ROLE from the first run (ignoring --role $ROLE)"
  [[ -z "$DISK" || "$DISK" == "$NEW_DISK" ]] || warn "resuming: keeping ${NEW_DISK} GB from the first run (ignoring --disk $DISK)"
fi

# ---- peer health: checked on every run, before anything is changed ---------
peer_ok="yes"; PEER_HIST=""; PEER_VER=""
if ! peer_sh 'curl -fsS --max-time 5 http://127.0.0.1:8428/health' >/dev/null 2>&1; then
  peer_ok="no"
else
  PEER_HIST=$(peer_sh "$(q_vm "$HIST_Q")" 2>/dev/null | num_vm)
  PEER_VER=$(peer_sh "docker inspect hm-victoriametrics --format '{{.Config.Image}}'" 2>/dev/null | sed 's/.*://' || true)
fi

NEXT="(finished)"
for s in "${STEPS[@]}"; do done_step "$s" || { NEXT="$s"; break; }; done

cat <<PLAN

  Plan
  ----
  node          $THIS_NODE
  rebuild       CT $CTID  ($P_HOSTNAME, $P_IP)  ${P_OLDSIZE:-?} -> ${NEW_DISK} GB on ${P_STORAGE:-?}
  resources     ${P_CORES:-?} cores, ${P_MEMORY:-?} MB RAM, bridge ${P_BRIDGE:-?}, gw ${P_GW:-?}
  role          ${CUR_ROLE:-?}$( [[ "$NEW_ROLE" != "$CUR_ROLE" ]] && echo " -> $NEW_ROLE" )   lean: ${P_LEAN:-no}
  peer          CT $PEER_CTID on $PEER_NODE${PEER_HOST:+ ($PEER_HOST)}, mon at ${P_PEER_IP}  healthy: $peer_ok
  metrics from  the peer (series 30 days back: peer ${PEER_HIST:-?}, this node ${P_HIST:-?})
  saved here    logs (${P_LOGS:-?} lines in 30 days), Grafana, .env, targets, vmagent queue
  rollback      vzdump of CT $CTID to storage '$DUMP_STORAGE' before it is destroyed
  work folder   $WORKDIR
  next step     $NEXT
$( [[ -n "${P_SNAPS// /}" ]] && echo "  snapshots     ${P_SNAPS}- destroyed with the container (the vzdump keeps its current state only)" )
$( [[ -n "${EXTRA// /}" ]] && echo "  not carried   ${EXTRA}- set these again by hand afterwards" )

  The watchdog will report this node down until the rebuild finishes.

PLAN

[[ "$peer_ok" == yes ]] || die "the peer's VictoriaMetrics (CT $PEER_CTID) is not answering - the metrics come from it, so it must be up"
[[ -n "$PEER_VER" ]] || die "could not read the peer's VictoriaMetrics image version"

if [[ "$CONFIRM" != "yes" ]]; then
  echo "  Dry run. Nothing was changed. Re-run with --yes to apply."
  exit 0
fi

mkdir -p "$WORKDIR"; chmod 700 "$WORKDIR"; touch "$STATE"
if ! done_step record; then
  cat > "$PARAMS" <<EOF
hostname=$P_HOSTNAME
cores=$P_CORES
memory=$P_MEMORY
ip=$P_IP
gw=$P_GW
bridge=$P_BRIDGE
storage=$P_STORAGE
oldsize=$P_OLDSIZE
peer_ip=$P_PEER_IP
lean=$P_LEAN
repo=$P_REPO
snaps=$P_SNAPS
hist=$P_HIST
logs=$P_LOGS
cur_role=$CUR_ROLE
role=$NEW_ROLE
disk=$NEW_DISK
extra=$EXTRA
EOF
  mark record
fi

# ---- stop ------------------------------------------------------------------
if ! done_step stop; then
  say "Stopping the stack in CT $CTID"
  ct bash -lc 'cd /srv/monitoring && docker compose stop'
  mark stop
fi

# ---- backup ----------------------------------------------------------------
if ! done_step backup; then
  say "Rollback copy: vzdump CT $CTID -> $DUMP_STORAGE"
  out=$(vzdump "$CTID" --mode snapshot --compress zstd --storage "$DUMP_STORAGE" \
          --notes-template "before rebuild-lxc.sh ({{guestname}})" 2>&1 | tee /dev/stderr)
  dump=$(grep -o "creating vzdump archive '[^']*'" <<<"$out" | sed "s/.*'\(.*\)'/\1/" | tail -1 || true)
  [[ -n "$dump" ]] || die "vzdump did not report an archive - nothing was destroyed"
  echo "dump=$dump" >> "$PARAMS"
  mark backup
fi
DUMP=$(param dump)

# ---- save ------------------------------------------------------------------
if ! done_step save; then
  say "Saving this node's own data to $WORKDIR"
  ct_running || pct start "$CTID"
  for v in $SAVED_VOLUMES; do
    ct tar -C "/var/lib/docker/volumes/${PROJ}_${v}/_data" --numeric-owner -cf - . > "$WORKDIR/$v.tar.part"
    mv "$WORKDIR/$v.tar.part" "$WORKDIR/$v.tar"
    echo "  $v  $(du -h "$WORKDIR/$v.tar" | cut -f1)"
  done
  ct_sh 'cd /srv/monitoring && tar -cf - .env $(ls targets/*.json 2>/dev/null)' > "$WORKDIR/config.tar.part"
  mv "$WORKDIR/config.tar.part" "$WORKDIR/config.tar"
  grep -qx '.env' < <(tar -tf "$WORKDIR/config.tar") || die "config.tar has no .env - not destroying"
  mark save
fi

# ---- destroy ---------------------------------------------------------------
if ! done_step destroy; then
  [[ -n "$DUMP" ]] && { [[ -f "$DUMP" ]] || grep -qF "$(basename "$DUMP")" < <(pvesm list "$DUMP_STORAGE" --content backup 2>/dev/null); } \
    || die "the vzdump archive (${DUMP:-none}) cannot be found - not destroying"
  say "Destroying CT $CTID"
  ct_running && pct stop "$CTID"
  for s in $(param snaps); do pct delsnapshot "$CTID" "$s"; done
  pct destroy "$CTID"
  mark destroy
fi

# ---- create ----------------------------------------------------------------
if ! done_step create; then
  # A container under this id now can only be a half-made one from a create
  # that failed: the original was destroyed (and backed up) in the step above.
  if pct config "$CTID" >/dev/null 2>&1; then
    say "Removing the half-made CT $CTID from the last attempt"
    ct_running && pct stop "$CTID"
    pct destroy "$CTID"
  fi
  say "Creating CT $CTID at ${NEW_DISK} GB"
  LEAN_ARG=(); [[ "$P_LEAN" == yes ]] && LEAN_ARG=(--lean)
  bash "$ROOT/scripts/bootstrap-lxc.sh" --ctid "$CTID" --hostname "$P_HOSTNAME" \
    --ip "$P_IP" --gw "$P_GW" --peer "$P_PEER_IP" --role "$NEW_ROLE" \
    --storage "$P_STORAGE" --disk "$NEW_DISK" --memory "$P_MEMORY" --cores "$P_CORES" \
    --bridge "$P_BRIDGE" --repo "$P_REPO" "${LEAN_ARG[@]}" --no-start --yes
  mark create
fi

# ---- restore ---------------------------------------------------------------
if ! done_step restore; then
  say "Putting this node's own data back"
  ct_running || pct start "$CTID"
  ct bash -lc 'cd /srv/monitoring && docker compose stop' >/dev/null 2>&1 || true
  pct exec "$CTID" -- tar -C /srv/monitoring -xf - < "$WORKDIR/config.tar"
  ct chmod 600 /srv/monitoring/.env
  for v in $SAVED_VOLUMES; do
    d="/var/lib/docker/volumes/${PROJ}_${v}/_data"
    ct test -d "$d" || die "volume ${PROJ}_${v} was not created in CT $CTID"
    ct_sh "find '$d' -mindepth 1 -delete"
    pct exec "$CTID" -- tar -C "$d" --numeric-owner -xf - < "$WORKDIR/$v.tar"
    echo "  $v restored"
  done
  mark restore
fi

# ---- metrics ---------------------------------------------------------------
if ! done_step metrics; then
  say "Copying metrics from the peer (CT $PEER_CTID, VictoriaMetrics $PEER_VER)"
  # vmbackup asks the peer's running VictoriaMetrics for a snapshot (hard
  # links, nothing is stopped) and copies it out; the volume is mounted
  # read-only so the peer's data cannot be touched.
  peer_sh "set -e
    rm -rf $CT_TMP; mkdir -p $CT_TMP
    docker run --rm --network ${PROJ}_default -v ${PROJ}_vm-data:/storage:ro -v $CT_TMP:/backup \
      victoriametrics/vmbackup:$PEER_VER -storageDataPath=/storage \
      -snapshot.createURL=http://hm-victoriametrics:8428/snapshot/create -dst=fs:///backup/vm \
      -loggerLevel=ERROR"
  echo "  peer snapshot copied out ($(peer_sh "du -sh $CT_TMP | cut -f1"))"
  ct_sh "rm -rf $CT_TMP; mkdir -p $CT_TMP"
  peer_sh "tar -C $CT_TMP -cf - ." | pct exec "$CTID" -- tar -C "$CT_TMP" -xf -
  echo "  moved to CT $CTID"
  ct bash -lc 'cd /srv/monitoring && docker compose stop victoriametrics' >/dev/null 2>&1 || true
  ct_sh "set -e
    docker run --rm -v ${PROJ}_vm-data:/storage -v $CT_TMP:/backup \
      victoriametrics/vmrestore:$PEER_VER -src=fs:///backup/vm -storageDataPath=/storage \
      -loggerLevel=ERROR"
  ct_sh "rm -rf $CT_TMP"
  peer_sh "rm -rf $CT_TMP"
  echo "  restored"
  mark metrics
fi

# ---- start -----------------------------------------------------------------
# update.sh sets the role (and on a standby removes the alert rules Grafana
# holds from the old database), renders the generated config, starts the
# stack and waits for it to be healthy.
if ! done_step start; then
  say "Starting the stack as $NEW_ROLE"
  ct_running || pct start "$CTID"
  pct exec "$CTID" -- bash /srv/monitoring/scripts/update.sh --no-pull --role "$NEW_ROLE"
  # Only a standby may run without Grafana: on the primary, Grafana IS the
  # alerting. Promoting in the control panel leaves LEAN_MODE as it was, so a
  # lean node that was promoted must keep Grafana running here.
  if [[ "$P_LEAN" == yes && "$NEW_ROLE" == standby ]]; then
    ct docker stop hm-grafana >/dev/null && echo "  lean mode: Grafana stopped again"
  elif [[ "$P_LEAN" == yes ]]; then
    echo "  lean mode is set but this node is the primary - Grafana left running"
  fi
  mark start
fi

# ---- verify ----------------------------------------------------------------
if ! done_step verify; then
  say "Checking the data"
  sleep 10
  NEW_HIST=$(ct_sh "$(q_vm "$HIST_Q")" 2>/dev/null | num_vm)
  PEER_HIST=$(peer_sh "$(q_vm "$HIST_Q")" 2>/dev/null | num_vm)
  NEW_LOGS=$(ct_sh "$(q_logs "$LOGS_Q")" 2>/dev/null | num_logs)
  PENDING=$(peer_sh "curl -fsS --max-time 5 http://127.0.0.1:8429/metrics" 2>/dev/null \
    | awk '/^vmagent_remotewrite_pending_data_bytes/ {s+=$2} END {print s+0}')
  printf '  series 30 days back   this node %s, peer %s, before %s\n' "${NEW_HIST:-?}" "${PEER_HIST:-?}" "${P_HIST:-?}"
  printf '  log lines, 30 days    now %s, before %s\n' "${NEW_LOGS:-?}" "${P_LOGS:-?}"
  printf "  peer's queue for us   %s bytes (falls to near 0 as the outage backlog replays)\n" "${PENDING:-?}"
  bad=0
  [[ -n "$NEW_HIST" && "$NEW_HIST" == "$PEER_HIST" ]] || { warn "history differs from the peer"; bad=1; }
  [[ -z "$P_LOGS" || ( -n "$NEW_LOGS" && "$NEW_LOGS" -ge "$P_LOGS" ) ]] || { warn "fewer log lines than before"; bad=1; }
  if [[ "$bad" -eq 1 ]]; then
    echo
    echo "  The stack is running. Look at the numbers above; re-run this command to"
    echo "  check again, or roll back with: pct destroy $CTID && pct restore $CTID $DUMP --storage $P_STORAGE"
    exit 1
  fi
  mark verify
fi

[[ -x "$ROOT/scripts/status.sh" ]] && { say "Status"; "$ROOT/scripts/status.sh" --mon "${P_IP%%/*}" --ctid "$CTID" || true; }

cat <<DONE

  Done: CT $CTID rebuilt at ${NEW_DISK} GB as $NEW_ROLE.

  Kept until you delete them:
    rollback copy   $DUMP
                    (pct destroy $CTID && pct restore $CTID <that file> --storage $P_STORAGE)
    saved data      $WORKDIR

  Delete both once the node has run well for a few days.
DONE
}

main "$@"
