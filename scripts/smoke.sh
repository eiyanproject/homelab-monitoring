#!/usr/bin/env bash
# After-update check for one monitoring LXC: read-only, no login.
#
#   scripts/smoke.sh http://192.168.0.200        # mon-eiyan2
#   scripts/smoke.sh http://192.168.0.201        # mon-eiyan
#
# The address is the LXC, without a port: each part is checked on its own
# port (VictoriaMetrics 8428, VictoriaLogs 9428, vmagent 8429, Grafana 3000).
# One line per check, "ok <check>" or "FAIL <check>: <why>"; exit 0 only if
# every check passed, 1 if one failed, 2 on bad usage. update-lxc.sh runs it
# last, and homelab's update playbook runs it after each update. There is no
# CI here: run it against `docker compose up` before pushing a change to the
# stack. SMOKE_WAIT: seconds to wait for VictoriaMetrics (default 60).
set -uo pipefail

[[ $# -eq 1 ]] || { echo "usage: smoke.sh <lxc-url, no port>" >&2; exit 2; }
BASE=${1%/}
WAIT=${SMOKE_WAIT:-60}
OK=0 FAILED=0

pass() { echo "ok $1"; OK=$((OK + 1)); }
fail() { echo "FAIL $1: $2"; FAILED=$((FAILED + 1)); }
get() { curl -fsS -m 10 "$1" 2>/dev/null; }

# check NAME URL [MARKER]: 2xx and, when given, MARKER in the body.
check() {
  local body
  if ! body=$(get "$2"); then fail "$1" "$2 did not answer 2xx"; return; fi
  if [[ -n "${3:-}" && "$body" != *"$3"* ]]; then fail "$1" "$2 has no '$3'"; return; fi
  pass "$1"
}

# wait_health URL: retry every 3 s until it answers 2xx or WAIT runs out.
wait_health() {
  local end=$((SECONDS + WAIT)) body
  while :; do
    get "$1" >/dev/null && { pass health; return; }
    if ((SECONDS >= end)); then
      body=$(curl -sS -m 10 "$1" 2>&1 | head -c 300)
      fail health "$1 not ready within ${WAIT}s: ${body:-no answer}"
      return
    fi
    sleep 3
  done
}

wait_health "$BASE:8428/health"
if ((FAILED == 0)); then
  check victorialogs "$BASE:9428/health"
  check vmagent "$BASE:8429/health"
  health=$(get "$BASE:3000/api/health") || health=""
  version=$(grep -o '"version": *"[^"]*"' <<<"$health" | head -1)
  version=${version#*:}; version=${version//[\" ]/}
  if [[ -n "$version" ]]; then pass "grafana $version"; else fail grafana "$BASE:3000/api/health did not answer with a version"; fi
  check main-page "$BASE:3000/login" "<title>Grafana"
  # A real read: the scrape results VictoriaMetrics holds.
  check query "$BASE:8428/api/v1/query?query=up" '"result":[{'
fi

echo "smoke: $OK ok, $FAILED failed"
((FAILED == 0))
