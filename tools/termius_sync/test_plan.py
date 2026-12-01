from copy import deepcopy
from unittest import TestCase

from .plan import device_report, plan


class SyncPlanTests(TestCase):
    def setUp(self):
        scope = {"termius_vault": "personal", "atermius_vault": "fixture-uuid"}
        self.row = dict(protocol="ssh", address="test.example", port=22,
                        username="alice", label="SSH", tags=["test"])
        self.snap = {"schema": 1, "scope": scope}
        for key in ("base", "termius", "atermius"):
            self.snap[key] = {"scope": scope.copy(), "hosts": {"linked": deepcopy(self.row)}}

    def test_merge_independent_changes_both_ways(self):
        self.snap["atermius"]["hosts"]["linked"]["label"] = "Renamed"
        self.snap["termius"]["hosts"]["linked"]["port"] = 2222
        self.assertEqual(plan(self.snap), [
            {"link": "linked", "action": "update_termius", "fields": ["label"]},
            {"link": "linked", "action": "update_atermius", "fields": ["port"]},
        ])

    def test_conflict_does_not_overwrite_either_side(self):
        for side in ("termius", "atermius"):
            self.snap[side]["hosts"]["linked"]["label"] = side
        self.assertEqual(plan(self.snap), [{"link": "linked", "action": "conflict", "fields": ["label"]}])

    def test_ignore_unsupported_without_delete(self):
        self.snap["atermius"]["hosts"]["linked"]["protocol"] = "rdp"
        self.snap["atermius"]["hosts"]["other"] = {"protocol": "vnc"}
        self.assertEqual(plan(self.snap), [])

    def test_new_missing_and_idempotent(self):
        self.assertEqual(plan(self.snap), [])
        del self.snap["termius"]["hosts"]["linked"]
        self.assertEqual(plan(self.snap)[0]["action"], "review_missing")
        del self.snap["base"]["hosts"]["linked"]
        self.assertEqual(plan(self.snap)[0]["action"], "create_in_termius")

    def test_cross_vault_baseline_rejected(self):
        self.snap["base"]["scope"]["atermius_vault"] = "other"
        with self.assertRaises(ValueError):
            plan(self.snap)

    def test_linux_device_reports_connector_identity(self):
        report = device_report("own-test-id", "1")
        self.assertEqual(report["mobile_type"], "Desktop")
        self.assertEqual(report["name"], "Atermius Vault Sync")
        self.assertEqual(report["token"], "own-test-id")
