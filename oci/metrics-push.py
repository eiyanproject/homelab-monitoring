#!/usr/bin/env python3
"""
Pushes this host's node_exporter metrics into the homelab's VictoriaMetrics.

Why push: the homelab cannot reach this host. A Tailscale subnet router gives
the OCI VM a route INTO the LAN, but the LAN has no route back to the tailnet
(the same reason the watchdog polls instead of being pushed to). So vmagent
cannot scrape us; we post to each store ourselves.

Why each STORE and not a vmagent: every vmagent replicates to both stores, so
posting to both agents would land every sample twice. Posting once to each
store gives each store exactly one copy, and the same `timestamp` on both
keeps the copies identical.

Standard library only, ~15 MB, nothing to keep patched.

Config (environment, see /etc/hm-oci/push.env):
    SOURCE_URL     node_exporter, default http://127.0.0.1:9100/metrics
    PUSH_TARGETS   comma-separated VictoriaMetrics base URLs
    PUSH_INTERVAL  seconds, default 30 (the stack's scrape interval)
    INSTANCE       instance label, default "oci"
    JOB            job label, default "oci"
"""
import gzip
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

SOURCE_URL = os.environ.get("SOURCE_URL", "http://127.0.0.1:9100/metrics")
TARGETS = [t.strip().rstrip("/") for t in os.environ.get("PUSH_TARGETS", "").split(",") if t.strip()]
INTERVAL = max(5, int(os.environ.get("PUSH_INTERVAL", "30")))
INSTANCE = os.environ.get("INSTANCE", "oci")
JOB = os.environ.get("JOB", "oci")

# Go runtime and exporter self-metrics: ~100 series nobody looks at.
DROP_PREFIXES = ("go_", "promhttp_", "process_")


def log(msg):
    print(msg, file=sys.stderr, flush=True)


def fetch():
    with urllib.request.urlopen(SOURCE_URL, timeout=10) as r:
        text = r.read().decode("utf-8", "replace")
    keep = []
    for line in text.splitlines():
        name = line.split(" ", 3)[2] if line.startswith("# ") and line.count(" ") >= 2 else line
        if name.startswith(DROP_PREFIXES):
            continue
        keep.append(line)
    # A sample that says "I pushed": lets a rule tell "the box is down" from
    # "node_exporter is down" (this would be missing too, then the box is).
    keep.append("# TYPE oci_push_up gauge")
    keep.append("oci_push_up 1")
    return ("\n".join(keep) + "\n").encode()


def push(base, body, ts_ms):
    q = urllib.parse.urlencode(
        [("extra_label", f"job={JOB}"), ("extra_label", f"instance={INSTANCE}"), ("timestamp", str(ts_ms))]
    )
    req = urllib.request.Request(
        f"{base}/api/v1/import/prometheus?{q}",
        data=body,
        method="POST",
        headers={"Content-Encoding": "gzip", "Content-Type": "text/plain"},
    )
    with urllib.request.urlopen(req, timeout=10) as r:
        r.read()


def main():
    if not TARGETS:
        log("PUSH_TARGETS is empty - nothing to push to")
        sys.exit(2)
    log(f"pushing {SOURCE_URL} every {INTERVAL}s to {', '.join(TARGETS)} as job={JOB} instance={INSTANCE}")
    failing = {}  # target -> True while failing, so the log says it once
    while True:
        started = time.time()
        try:
            body = gzip.compress(fetch())
        except Exception as e:  # noqa: BLE001 - a bad scrape must not kill the loop
            log(f"cannot read {SOURCE_URL}: {e}")
            body = None
        if body is not None:
            ts_ms = int(started * 1000)
            for t in TARGETS:
                try:
                    push(t, body, ts_ms)
                    if failing.pop(t, False):
                        log(f"{t}: recovered")
                except (urllib.error.URLError, OSError) as e:
                    if not failing.get(t):
                        log(f"{t}: push failed: {e}")
                    failing[t] = True
        time.sleep(max(1, INTERVAL - (time.time() - started)))


if __name__ == "__main__":
    main()
