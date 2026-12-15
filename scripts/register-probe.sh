#!/usr/bin/env bash
# Adds one URL to a mon LXC's black-box probe list (targets/probes.json), so
# blackbox_exporter checks its status and latency. Needs nothing from the
# service: use it for anything with a web page and no /metrics.
#
# RUN THIS ON THE PROXMOX HOST, once per node, pointing at that node's own mon
# LXC (both vmagents probe, like register-service.sh - one node down must not
# lose the check).
#
#   ./register-probe.sh --ctid 201 --service kakeibo --url http://192.168.0.50:3000/
#   ./register-probe.sh --ctid 201 --service kakeibo --url http://192.168.0.50:3000/ --yes
#   ./register-probe.sh --ctid 201 --service grafana --url https://x.example/login --module http_not_5xx --yes
#
# --module  http_2xx (default) | http_not_5xx (login-gated: 401/403 is fine)
#           | tcp_connect (--url is then host:port)
#
# Idempotent per URL. Appends with awk (no jq/python3 needed), keeps a .bak.
set -euo pipefail

CTID=""; SERVICE=""; URL=""; MODULE="http_2xx"; APPLY="no"
FILE="/srv/monitoring/targets/probes.json"

die() { echo "error: $*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ctid)    CTID="${2:-}"; shift 2 ;;
    --service) SERVICE="${2:-}"; shift 2 ;;
    --url)     URL="${2:-}"; shift 2 ;;
    --module)  MODULE="${2:-}"; shift 2 ;;
    --file)    FILE="${2:-}"; shift 2 ;;
    --yes)     APPLY="yes"; shift ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

command -v pct >/dev/null || die "pct not found - run this on the Proxmox host"
[[ -n "$CTID"    ]] || die "--ctid is required (the mon LXC on this node)"
[[ -n "$SERVICE" ]] || die "--service is required"
[[ -n "$URL"     ]] || die "--url is required"
[[ "$SERVICE" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die "--service must be lowercase alphanumeric, - or _"
case "$MODULE" in
  http_2xx|http_not_5xx)
    [[ "$URL" =~ ^https?://[^[:space:]\"\\]+$ ]] || die "--url must be http(s)://..., without spaces, quotes or backslashes, got: $URL" ;;
  tcp_connect)
    [[ "$URL" =~ ^[A-Za-z0-9._-]+:[0-9]+$ ]] || die "tcp_connect takes --url host:port, got: $URL" ;;
  *) die "--module must be http_2xx, http_not_5xx or tcp_connect" ;;
esac

pct status "$CTID" 2>/dev/null | grep -q running || die "CT $CTID is not running"

CUR=$(pct exec "$CTID" -- cat "$FILE" 2>/dev/null || echo "")
STRIPPED="${CUR//[[:space:]]/}"
if [[ -z "$STRIPPED" || "$STRIPPED" == "[]" ]]; then
  CUR=$(printf '[\n]\n')
elif [[ "$STRIPPED" != \[*\] ]]; then
  die "$FILE in CT $CTID is not a JSON array - fix it by hand"
fi

if grep -qF "\"targets\": [\"${URL}\"]" <<<"$CUR"; then
  echo "${URL} is already probed in CT ${CTID} - nothing to do"
  exit 0
fi

ENTRY="  { \"targets\": [\"${URL}\"], \"labels\": { \"service\": \"${SERVICE}\", \"module\": \"${MODULE}\" } }"

RESULT=$(awk -v entry="$ENTRY" '
  { line[NR] = $0 }
  END {
    close_at = 0
    for (i = NR; i >= 1; i--) if (line[i] ~ /^[[:space:]]*\]/) { close_at = i; break }
    if (close_at == 0) exit 1
    body = ""; last = 0
    for (i = 1; i < close_at; i++) {
      t = line[i]; gsub(/[[:space:]]/, "", t)
      body = body t
      if (t != "") last = i
    }
    sub(/^\[/, "", body)
    if (body == "") { print "["; print entry; print "]"; exit 0 }
    for (i = 1; i < close_at; i++) {
      if (i == last) { sub(/[[:space:]]+$/, "", line[i]); print line[i] "," }
      else print line[i]
    }
    print entry
    print "]"
  }
' <<<"$CUR") || die "could not find the closing ] in $FILE"

echo "CT ${CTID}  ${FILE}"
echo "adding probe: ${SERVICE} -> ${URL} (${MODULE})"
echo
echo "--- resulting file ---"
echo "$RESULT"
echo "----------------------"

if [[ "$APPLY" != "yes" ]]; then
  echo
  echo "plan only. re-run with --yes to apply."
  exit 0
fi

TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT
printf '%s\n' "$RESULT" > "$TMP"

pct exec "$CTID" -- cp "$FILE" "${FILE}.bak" 2>/dev/null || true
pct push "$CTID" "$TMP" "$FILE" --perms 644
echo "pushed. vmagent picks it up within 60 s (-promscrape.fileSDCheckInterval); no restart."
