#!/usr/bin/env bash
# Tests scripts/register-probe.sh with a fake `pct` that stores the CT's file
# in a temp dir. Also checks that scrape.yml, blackbox.yml, the compose file
# and the alert rules agree with each other. Runs anywhere with bash+awk (and
# python3 for the JSON checks); no Docker, no Proxmox.
#
#   bash tests/test-register-probe.sh
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir "$W/bin"
cat > "$W/bin/pct" <<'EOF'
#!/usr/bin/env bash
# fake pct: CT file lives at $FAKE_CT_FILE
case "$1" in
  status) [[ "${FAKE_CT_RUNNING:-yes}" == yes ]] && echo "status: running" || echo "status: stopped" ;;
  exec)   shift 2; [[ "$1" == "--" ]] && shift
          case "$1" in
            cat) [[ -f "$FAKE_CT_FILE" ]] && cat "$FAKE_CT_FILE" || exit 1 ;;
            cp)  cp "$FAKE_CT_FILE" "$FAKE_CT_FILE.bak" 2>/dev/null ;;
          esac ;;
  push)   cp "$3" "$FAKE_CT_FILE" ;;
esac
EOF
chmod +x "$W/bin/pct"
export PATH="$W/bin:$PATH" FAKE_CT_FILE="$W/probes.json"
RP="$ROOT/scripts/register-probe.sh"
fail=0
ok()  { echo "ok   - $1"; }
bad() { echo "FAIL - $1"; fail=1; }
check() { local name=$1; shift; if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi; }
valid_json() { python3 -I -c 'import json,sys;json.load(open(sys.argv[1]))' "$1"; }
count() { python3 -I -c 'import json,sys;print(len(json.load(open(sys.argv[1]))))' "$1"; }

# --- register-probe.sh -------------------------------------------------------
"$RP" --ctid 1 --service kakeibo --url http://10.0.0.5:3000/ >/dev/null
check "plan-only changes nothing"            test ! -e "$FAKE_CT_FILE"
"$RP" --ctid 1 --service kakeibo --url http://10.0.0.5:3000/ --yes >/dev/null
check "first entry into a missing file"      valid_json "$FAKE_CT_FILE"
[[ $(count "$FAKE_CT_FILE") == 1 ]] && ok "one entry" || bad "one entry"
echo '[]' > "$FAKE_CT_FILE"
"$RP" --ctid 1 --service a --url https://a.example/healthz --yes >/dev/null
[[ $(count "$FAKE_CT_FILE") == 1 ]] && ok "entry into []" || bad "entry into []"
"$RP" --ctid 1 --service b --url http://10.0.0.6/ --module http_not_5xx --yes >/dev/null
check "second entry is valid JSON (comma)"   valid_json "$FAKE_CT_FILE"
[[ $(count "$FAKE_CT_FILE") == 2 ]] && ok "two entries" || bad "two entries"
"$RP" --ctid 1 --service b --url http://10.0.0.6/ --module http_not_5xx --yes | grep -q "nothing to do" \
  && ok "idempotent per URL" || bad "idempotent per URL"
"$RP" --ctid 1 --service b --url http://10.0.0.6/readyz --yes >/dev/null
[[ $(count "$FAKE_CT_FILE") == 3 ]] && ok "same service, second URL allowed" || bad "same service, second URL allowed"
"$RP" --ctid 1 --service db --url 10.0.0.9:5432 --module tcp_connect --yes >/dev/null
[[ $(count "$FAKE_CT_FILE") == 4 ]] && ok "tcp_connect host:port" || bad "tcp_connect host:port"
check "module label recorded"                grep -q '"module": "http_not_5xx"' "$FAKE_CT_FILE"
check ".bak kept"                            test -f "$FAKE_CT_FILE.bak"

before=$(cat "$FAKE_CT_FILE")
rej() { local name=$1; shift; if "$RP" --ctid 1 "$@" --yes >/dev/null 2>&1; then bad "rejects $name"; else ok "rejects $name"; fi; }
rej "URL without scheme"       --service x --url example.com/
rej "URL with a quote"         --service x --url 'http://a/"b'
rej "URL with a space"         --service x --url 'http://a/b c'
rej "file:// URL"              --service x --url file:///etc/passwd
rej "uppercase service"        --service X --url http://a/
rej "unknown module"           --service x --url http://a/ --module nope
rej "tcp_connect with a URL"   --service x --url http://a:1/ --module tcp_connect
rej "missing --service"        --url http://a/
[[ "$(cat "$FAKE_CT_FILE")" == "$before" ]] && ok "rejections left the file untouched" || bad "rejections left the file untouched"
FAKE_CT_RUNNING=no "$RP" --ctid 1 --service x --url http://a/ --yes >/dev/null 2>&1 && bad "refuses a stopped CT" || ok "refuses a stopped CT"
echo '{"a":1}' > "$FAKE_CT_FILE"
"$RP" --ctid 1 --service x --url http://a/ --yes >/dev/null 2>&1 && bad "refuses a non-array file" || ok "refuses a non-array file"

# --- config consistency ------------------------------------------------------
valid_json "$ROOT/targets/probes.json.example" && ok "probes.json.example is JSON" || bad "probes.json.example is JSON"
for m in http_2xx http_not_5xx tcp_connect; do
  grep -qE "^  $m:" "$ROOT/config/blackbox/blackbox.yml" && ok "module $m defined" || bad "module $m defined"
done
grep -q 'job_name: blackbox$' "$ROOT/config/vmagent/scrape.yml" && ok "scrape job blackbox" || bad "scrape job blackbox"
grep -q 'metrics_path: /probe' "$ROOT/config/vmagent/scrape.yml" && ok "scrape uses /probe" || bad "scrape uses /probe"
grep -q 'blackbox:9115' "$ROOT/config/vmagent/scrape.yml" && ok "scrape reaches the exporter" || bad "scrape reaches the exporter"
grep -q 'targets/probes.json$' "$ROOT/.gitignore" && ok "probes.json gitignored (host-specific)" || bad "probes.json gitignored"
if grep -A12 '^  blackbox:' "$ROOT/docker-compose.yml" | grep -q 'ports:'; then bad "exporter is NOT published"; else ok "exporter is NOT published"; fi
grep -c 'uid: hm-probe-' "$ROOT/config/grafana/provisioning/alerting/rules.yml" | grep -q '^2$' && ok "two probe alert rules" || bad "two probe alert rules"
python3 -I -c 'import json,sys;json.load(open(sys.argv[1]))' "$ROOT/dashboards/probes.json" && ok "probes dashboard is JSON" || bad "probes dashboard is JSON"

exit $fail
