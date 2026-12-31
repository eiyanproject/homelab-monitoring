#!/usr/bin/env python3
"""Check that every service dashboard shows uptime % over 7 d and 30 d.

    python3 -I scripts/check-uptime-panels.py        # from the repo root

Offline: reads dashboards/*.json only. Exit 0 if all checks pass, 1 if not.
"""
import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent / "dashboards"
SERVICES = {"catalog": "catalog-api", "jellyfin": "jellyfin", "learnbox": "learnbox",
            "vault-loop": "vault-loop", "wardrobe": "wardrobe"}
bad = []

for name, svc in SERVICES.items():
    panels = json.loads((ROOT / f"{name}.json").read_text())["panels"]
    ids = [p["id"] for p in panels]
    if len(ids) != len(set(ids)):
        bad.append(f"{name}: duplicate panel ids")
    for window in ("7d", "30d"):
        want = f'avg_over_time((max without(node) (up{{service="{svc}"}}))[{window}:5m])'
        hit = [p for p in panels if any(t.get("expr") == want for t in p.get("targets", []))]
        if len(hit) != 1:
            bad.append(f"{name}: expected one panel with {want}, found {len(hit)}")
        elif hit[0]["fieldConfig"]["defaults"]["unit"] != "percentunit":
            bad.append(f"{name}: {window} panel is not percentunit")
    # No two stat/timeseries panels may overlap (rows are full-width bands).
    boxes = [(p["gridPos"], p["id"]) for p in panels]
    for i, (a, ia) in enumerate(boxes):
        for b, ib in boxes[i + 1:]:
            if a["x"] < b["x"] + b["w"] and b["x"] < a["x"] + a["w"] and \
               a["y"] < b["y"] + b["h"] and b["y"] < a["y"] + a["h"]:
                bad.append(f"{name}: panels {ia} and {ib} overlap")

for line in bad:
    print("FAIL", line)
print("FAILED" if bad else "ok: uptime panels on", ", ".join(SERVICES))
sys.exit(1 if bad else 0)
