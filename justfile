# `just check` - everything that can run without Docker or a live cluster.
check: lint-rules syntax test

# Alert rules: uid/title unique, severity, runbook, refIds, balanced PromQL.
lint-rules:
    python3 tests/lint_alert_rules.py

# Shell scripts parse (POSIX sh for render-alerting.sh, bash for the rest).
syntax:
    sh -n scripts/render-alerting.sh
    for f in scripts/*.sh; do [ "$f" = scripts/render-alerting.sh ] || bash -n "$f"; done
    python3 -m py_compile control/app.py

test:
    python3 -m unittest discover -s tests
