"""Tests for the alert-rule lint, and the lint run against the real rules.

Viewpoints: V-01 normal (shipped rules pass), V-03 bad input (each mutation
below is a mistake that would provision and then do nothing), V-04 duplicate
uid/title, V-02 empty file.
"""
import re
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import lint_alert_rules as L  # noqa: E402

GOOD = """apiVersion: 1
groups:
  - orgId: 1
    name: g
    folder: Homelab Alerts
    interval: 1m
    rules:
      - uid: hm-one
        title: One
        condition: B
        for: 3m
        noDataState: OK
        execErrState: OK
        labels:
          severity: critical
        annotations:
          summary: "{{ $labels.instance }} is down"
          runbook: "restart it"
        data:
          - refId: A
            relativeTimeRange: {from: 600, to: 0}
            datasourceUid: victoriametrics
            model:
              expr: 'up{component="monitoring"} == 0'
              refId: A
          - refId: B
            datasourceUid: __expr__
            model:
              type: threshold
              expression: A
              refId: B
"""


def problems(text):
    return L.lint_text(text, "t")[0]


class RealRules(unittest.TestCase):
    def test_shipped_rules_pass(self):
        errs, n = L.lint_dir()
        self.assertEqual(errs, [])
        self.assertGreater(n, 40)  # a layout the reader misreads yields 0, not a pass

    def test_every_rule_in_the_files_was_seen(self):
        seen = sum(len(re.findall(r"^      - uid:", p.read_text(), re.M))
                   for p in L.ALERT_DIR.glob("rules*.yml"))
        self.assertEqual(L.lint_dir()[1], seen)


class Mutations(unittest.TestCase):
    def test_good_fixture_is_clean(self):
        self.assertEqual(problems(GOOD), [])

    def assertCaught(self, text, needle):
        errs = problems(text)
        self.assertTrue(any(needle in e for e in errs), (needle, errs))

    def test_missing_runbook(self):
        self.assertCaught(GOOD.replace('          runbook: "restart it"\n', ""), "runbook")

    def test_empty_runbook(self):
        self.assertCaught(GOOD.replace('"restart it"', '""'), "runbook")

    def test_missing_summary(self):
        self.assertCaught(GOOD.replace('          summary: "{{ $labels.instance }} is down"\n', ""), "summary")

    def test_bad_severity(self):
        self.assertCaught(GOOD.replace("severity: critical", "severity: urgent"), "severity")

    def test_condition_not_a_refid(self):
        self.assertCaught(GOOD.replace("condition: B", "condition: C"), "condition C")

    def test_unknown_datasource(self):
        self.assertCaught(GOOD.replace("victoriametrics", "prometheus"), "datasourceUid")

    def test_unbalanced_expr(self):
        self.assertCaught(GOOD.replace("== 0'", "== 0'".replace("0", "(0")), "unbalanced")

    def test_unbalanced_quote_in_expr(self):
        self.assertCaught(GOOD.replace('"monitoring"', '"monitoring'), "unbalanced")

    def test_missing_for(self):
        self.assertCaught(GOOD.replace("        for: 3m\n", ""), "'for'")

    def test_bad_for(self):
        self.assertCaught(GOOD.replace("for: 3m", "for: soon"), "'for'")

    def test_missing_nodata_state(self):
        self.assertCaught(GOOD.replace("        noDataState: OK\n", ""), "noDataState")

    def test_bad_uid(self):
        self.assertCaught(GOOD.replace("hm-one", "One_Rule"), "uid must look")

    def test_missing_interval(self):
        self.assertCaught(GOOD.replace("    interval: 1m\n", ""), "interval")

    def test_tab(self):
        self.assertCaught(GOOD.replace("title: One", "title:\tOne"), "tab")

    def test_duplicate_uid_and_title(self):
        rule = GOOD.split("    rules:\n")[1]
        dup = GOOD + rule
        self.assertCaught(dup, "duplicate uid")
        self.assertCaught(dup, "duplicate title")

    def test_empty_file(self):
        self.assertCaught("apiVersion: 1\n", "no rules found")

    def test_single_query_only(self):
        cut = GOOD.split("          - refId: B")[0]
        self.assertCaught(cut, "needs a query")

    def test_inline_labels_form_accepted(self):
        text = GOOD.replace("        labels:\n          severity: critical\n",
                            "        labels: {severity: warning}\n")
        self.assertEqual(problems(text), [])


if __name__ == "__main__":
    unittest.main()
