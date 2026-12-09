"""Connector health and configuration drift, both nodes. Read-only.

- every connector task on the clinic and on the cloud is RUNNING
- every rendered cloud/connectors/*.json is registered on the cloud with the
  same settings (passwords excluded), so the repo describes what runs
- the cloud MySQL sinks key on the record key and apply deletes
- the cloud Postgres sinks claim a replication origin, the cloud Postgres
  sources skip origin-tagged changes, and those origins exist
"""
import glob
import json
import os
import unittest

import syncenv as env

CLOUD_CONNECTORS = os.path.join(os.path.dirname(__file__), "..", "..", "..", "cloud", "connectors")


def _repo_connectors():
    out = {}
    for path in sorted(glob.glob(os.path.join(CLOUD_CONNECTORS, "*.json"))):
        d = json.load(open(path))
        if "name" in d and "config" in d:
            out[d["name"]] = d["config"]
    return out


class ConnectorHealth(unittest.TestCase):
    maxDiff = None

    def _not_running(self, statuses):
        bad = {}
        for name, v in statuses.items():
            tasks = v["status"]["tasks"]
            if v["status"]["connector"]["state"] != "RUNNING" or not tasks or any(t["state"] != "RUNNING" for t in tasks):
                bad[name] = [t["state"] for t in tasks] or v["status"]["connector"]["state"]
        return bad

    def test_clinic_tasks_running(self):
        self.assertEqual(self._not_running(env.clinic_connect("/connectors?expand=status")), {})

    def test_cloud_tasks_running(self):
        self.assertEqual(self._not_running(env.cloud_connect("/connectors?expand=status")), {})


class CloudConfigDrift(unittest.TestCase):
    maxDiff = None

    @classmethod
    def setUpClass(cls):
        cls.repo = _repo_connectors()
        cls.live = {n: v["info"]["config"] for n, v in env.cloud_connect("/connectors?expand=info").items()}

    def test_every_repo_connector_is_registered(self):
        self.assertEqual(sorted(set(self.repo) - set(self.live)), [])

    def test_live_matches_repo(self):
        drift = {}
        for name, want in self.repo.items():
            have = self.live.get(name)
            if have is None:
                continue
            for k in set(want) | set(have):
                if "password" in k or k == "name":
                    continue
                if want.get(k) != have.get(k):
                    drift.setdefault(name, {})[k] = {"repo": want.get(k), "live": have.get(k)}
        self.assertEqual(drift, {})

    def test_mysql_sinks_key_and_delete(self):
        for name, c in self.live.items():
            if name.startswith("openmrs-") and name.endswith("-sink"):
                with self.subTest(name):
                    self.assertEqual(c.get("primary.key.mode"), "record_key")
                    self.assertEqual(c.get("delete.enabled"), "true")

    def test_pg_loop_guard(self):
        for name in (f"odoo-{env.CLINIC_SLUG}-sink", f"clinlims-{env.CLINIC_SLUG}-sink"):
            with self.subTest(name):
                self.assertIn("pg_replication_origin_session_setup", self.live[name].get("hibernate.agroal.initialSQL", ""))
        for name in ("odoo-cloud-source", "clinlims-cloud-source"):
            with self.subTest(name):
                self.assertEqual(self.live[name].get("slot.stream.params"), "origin=none")
        self.assertEqual(env.cloud_pg("odoo", f"select count(*) from pg_replication_origin where roname='clinic_{env.CLINIC_SLUG}_odoo'")[0][0], "1")
        self.assertEqual(env.cloud_pg("openelis", f"select count(*) from pg_replication_origin where roname='clinic_{env.CLINIC_SLUG}_clinlims'")[0][0], "1")


if __name__ == "__main__":
    unittest.main(verbosity=2)
