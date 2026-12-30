"""Static checks for every dashboard (no Grafana needed). Run: python3 -I tests/test_dashboards.py"""
import glob, json, os, sys
root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
fail = []
uids = {}
for f in sorted(glob.glob(os.path.join(root, "dashboards", "*.json"))):
    n = os.path.basename(f)
    d = json.load(open(f))
    if d.get("uid") in uids: fail.append(f"{n}: uid {d.get('uid')} duplicates {uids[d['uid']]}")
    uids[d.get("uid")] = n
    ids = [p["id"] for p in d["panels"] if "id" in p]
    if len(ids) != len(set(ids)): fail.append(f"{n}: duplicate panel ids")
    for p in d["panels"]:
        for t in p.get("targets", []):
            e = t.get("expr", "")
            if e.count("(") != e.count(")"): fail.append(f"{n}: unbalanced parens in {p['title']}")

# status page: must answer up / last backup / deploy commit
s = json.load(open(os.path.join(root, "dashboards", "status.json")))
exprs = " ".join(t["expr"] for p in s["panels"] for t in p.get("targets", []))
for need in ('up{job="service"}', "backup_age_seconds", "_build_info"):
    if need not in exprs: fail.append(f"status.json: nothing queries {need}")
for p in s["panels"]:
    for t in p.get("targets", []):
        if "node" in t["expr"] and "without(node)" not in t["expr"] and "by (node)" not in t["expr"]:
            fail.append(f"status.json: {p['title']} does not collapse the node label")
if not any(p.get("description") for p in s["panels"] if p["type"] != "row"): fail.append("status.json: no panel notes")
print("\n".join(fail) or "ok: dashboards valid")
sys.exit(1 if fail else 0)
