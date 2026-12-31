#!/usr/bin/env python3
"""Offline checks for dashboards/app-health.json (no Grafana or store needed).

    python3 -I scripts/test-app-health.py
"""
import json, pathlib, re, sys

path = pathlib.Path(__file__).resolve().parent.parent / "dashboards" / "app-health.json"
d = json.loads(path.read_text())
panels = d["panels"]
errs = []
ids = [p["id"] for p in panels]
if len(ids) != len(set(ids)):
    errs.append("duplicate panel ids")
rows = [p["title"] for p in panels if p["type"] == "row"]
for app in ("learnbox", "catalog", "wardrobe", "vault-loop", "web-video-editor"):
    if app not in rows:
        errs.append(f"no row for {app}")
for p in panels:
    for t in p.get("targets", []):
        e = t["expr"]
        # services are scraped by both nodes: collapse before aggregating
        if re.search(r"\b(learnbox|catalog|wardrobe)_", e) and "max without(node)" not in e:
            errs.append(f"{p['title']}: service series not collapsed with max without(node)")
    if p["type"] == "stat":
        if p["fieldConfig"]["defaults"].get("noValue") != "not reporting":
            errs.append(f"{p['title']}: a missing metric must read 'not reporting'")
        if not t.get("instant"):
            errs.append(f"{p['title']}: stat should be an instant query")
print("FAIL: " + "; ".join(errs) if errs else f"ok: {len(panels)} panels, rows {rows}")
sys.exit(1 if errs else 0)
