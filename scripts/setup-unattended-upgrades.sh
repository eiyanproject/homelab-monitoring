#!/usr/bin/env bash
# Turns on automatic SECURITY updates for the Debian/Ubuntu system it runs on.
# Run as root INSIDE a container or host (bootstrap-lxc.sh and update.sh do it
# for the mon LXC; for other guests see "Patching" in the README):
#
#   scripts/setup-unattended-upgrades.sh
#
# Safe to re-run. Security origins only (the package's default), no automatic
# reboot - a container shares the host's kernel, and a reboot is a decision.
# Docker's own apt repo is not a security origin, so Docker is not upgraded
# behind your back; containers are updated by Dependabot PRs + update.sh.
set -euo pipefail

[[ "$(id -u)" -eq 0 ]] || { echo "error: run as root" >&2; exit 1; }
command -v apt-get >/dev/null || { echo "skip: no apt-get (not Debian/Ubuntu)"; exit 0; }

if ! dpkg -s unattended-upgrades >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends unattended-upgrades >/dev/null
fi

cat > /etc/apt/apt.conf.d/20auto-upgrades <<'CONF'
// Managed by homelab-monitoring/scripts/setup-unattended-upgrades.sh
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
CONF
cat > /etc/apt/apt.conf.d/52hm-unattended-upgrades <<'CONF'
// Managed by homelab-monitoring/scripts/setup-unattended-upgrades.sh
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
CONF

# Fail loudly here rather than silently never patching.
unattended-upgrade --dry-run >/dev/null 2>&1 \
  || { echo "error: unattended-upgrade --dry-run failed; see /var/log/unattended-upgrades/" >&2; exit 1; }
echo "unattended-upgrades: on (security only, no auto-reboot)"
