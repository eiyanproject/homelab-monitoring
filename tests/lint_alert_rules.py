#!/usr/bin/env python3
"""Lint the Grafana alert rule files. Standard library only (no PyYAML here).

Every rule in config/grafana/provisioning/alerting/rules*.yml must:
  - have a unique `hm-` uid and a unique title
  - carry severity critical|warning, a summary and a runbook (the header of
    rules.yml: "if you cannot write one, it is a dashboard panel")
  - set for / noDataState / execErrState explicitly
  - name a `condition` refId that exists in its data list
  - query only the `victoriametrics` datasource or the `__expr__` expression
  - have a PromQL expr with balanced brackets and quotes
The files are regular enough that a line-based reader is exact; a rule layout
it does not understand fails loudly rather than passing silently.
"""
import re
import sys
from pathlib import Path

ALERT_DIR = Path(__file__).resolve().parent.parent / "config/grafana/provisioning/alerting"
SEVERITIES = {"critical", "warning"}
DATASOURCES = {"victoriametrics", "__expr__"}
STATES = {"OK", "NoData", "Alerting", "Error", "KeepLast"}
DURATION = re.compile(r"^\d+(s|m|h|d)$")


def unquote(v):
    v = v.strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
        return v[1:-1]
    return v


def split_rules(text):
    """Return [(group_name_or_None, interval_or_None, [lines of one rule])]."""
    out, group, interval, cur = [], None, None, None
    for line in text.splitlines():
        m = re.match(r"^  - orgId: \d+", line)
        if m:
            cur = None
            group = interval = None
            continue
        m = re.match(r"^    name: (\S.*)$", line)
        if m and cur is None:
            group = unquote(m.group(1))
            continue
        m = re.match(r"^    interval: (\S+)", line)
        if m and cur is None:
            interval = m.group(1)
            continue
        if re.match(r"^      - uid:", line):
            cur = []
            out.append((group, interval, cur))
        if cur is not None:
            cur.append(line)
    return out


def field(lines, key, indent=8):
    pat = re.compile(r"^ {%d}%s: ?(.*)$" % (indent, re.escape(key)))
    for l in lines:
        m = pat.match(l)
        if m:
            return m.group(1)
    return None


def balanced(expr):
    stack, quote = [], None
    pairs = {")": "(", "]": "[", "}": "{"}
    for ch in expr:
        if quote:
            if ch == quote:
                quote = None
        elif ch in "\"`":
            quote = ch
        elif ch in "([{":
            stack.append(ch)
        elif ch in pairs:
            if not stack or stack.pop() != pairs[ch]:
                return False
    return not stack and quote is None


def lint_text(text, name="<rules>"):
    errs = []
    if "\t" in text:
        errs.append(f"{name}: tab character (YAML forbids tabs)")
    if not text.lstrip().startswith(("apiVersion: 1", "#")) and "apiVersion: 1" not in text:
        errs.append(f"{name}: missing 'apiVersion: 1'")
    rules = split_rules(text)
    if not rules:
        errs.append(f"{name}: no rules found (layout not understood?)")
    for group, interval, lines in rules:
        uid = unquote(field(lines, "- uid", 6) or "?")
        where = f"{name}:{uid}"
        if group is None or interval is None:
            errs.append(f"{where}: rule outside a group with name and interval")
        elif not DURATION.match(interval):
            errs.append(f"{where}: group interval '{interval}' is not a duration")
        if not re.match(r"^hm-[a-z0-9]+(-[a-z0-9]+)*$", uid):
            errs.append(f"{where}: uid must look like hm-some-name")
        if len(uid) > 40:
            errs.append(f"{where}: uid longer than Grafana's 40 characters")
        if not unquote(field(lines, "title") or ""):
            errs.append(f"{where}: no title")
        cond = unquote(field(lines, "condition") or "")
        if not cond:
            errs.append(f"{where}: no condition")
        for_ = field(lines, "for")
        if for_ is None or not DURATION.match(unquote(for_)):
            errs.append(f"{where}: 'for' missing or not a duration ({for_!r})")
        for k in ("noDataState", "execErrState"):
            v = field(lines, k)
            if v is None or unquote(v) not in STATES:
                errs.append(f"{where}: {k} missing or unknown ({v!r})")
        # severity: block form or inline `labels: {severity: x}`
        body = "\n".join(lines)
        m = re.search(r"labels:\s*\{[^}]*severity:\s*(\w+)", body) or re.search(
            r"^ {10}severity: (\w+)", body, re.M)
        if not m or m.group(1) not in SEVERITIES:
            errs.append(f"{where}: severity must be one of {sorted(SEVERITIES)}")
        for k in ("summary", "runbook"):
            m = re.search(r"^ {10}%s: (.*)$" % k, body, re.M)
            if not m or not unquote(m.group(1)).strip():
                errs.append(f"{where}: annotation '{k}' missing or empty")
        refs = re.findall(r"^ {10}- refId: (\w+)", body, re.M)
        if len(refs) != len(set(refs)):
            errs.append(f"{where}: duplicate refId")
        if cond and cond not in refs:
            errs.append(f"{where}: condition {cond} is not a refId in data ({refs})")
        if len(refs) < 2:
            errs.append(f"{where}: needs a query and a threshold/reduce expression")
        for ds in re.findall(r"datasourceUid: (\S+)", body):
            if ds not in DATASOURCES:
                errs.append(f"{where}: unknown datasourceUid {ds}")
        exprs = re.findall(r"expr: ('(?:[^']|'')*'|\"[^\"]*\"|[^,}\n]+)", body)
        if not exprs:
            errs.append(f"{where}: no PromQL expr")
        for e in exprs:
            e = unquote(e).replace("''", "'")
            if not e.strip():
                errs.append(f"{where}: empty expr")
            elif not balanced(e):
                errs.append(f"{where}: unbalanced brackets or quotes in expr: {e}")
    uids = [unquote(field(l, "- uid", 6) or "?") for _, _, l in rules]
    titles = [unquote(field(l, "title") or "") for _, _, l in rules]
    for label, vals in (("uid", uids), ("title", titles)):
        for v in sorted({x for x in vals if vals.count(x) > 1}):
            errs.append(f"{name}: duplicate {label} '{v}'")
    return errs, uids, titles


def lint_dir(directory=ALERT_DIR):
    errs, uids, titles = [], [], []
    files = sorted(Path(directory).glob("rules*.yml"))
    if not files:
        errs.append(f"{directory}: no rules*.yml files")
    for f in files:
        e, u, t = lint_text(f.read_text(), f.name)
        errs += e
        uids += u
        titles += t
    for label, vals in (("uid", uids), ("title", titles)):
        for v in sorted({x for x in vals if vals.count(x) > 1}):
            errs.append(f"duplicate {label} '{v}' across files")
    return errs, len(uids)


if __name__ == "__main__":
    problems, n = lint_dir(sys.argv[1] if len(sys.argv) > 1 else ALERT_DIR)
    for p in problems:
        print("FAIL", p)
    print(f"{n} rules checked, {len(problems)} problem(s)")
    sys.exit(1 if problems else 0)
