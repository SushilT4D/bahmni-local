"""Odoo and OpenELIS, both directions: insert, update, delete, and no echo.

Up: a row written at the clinic (id ends in the clinic's residue) reaches the
cloud, and the cloud never publishes it back down. Down: a row written in the
cloud (id ends in 0) reaches the clinic, and the clinic never publishes it back
up. Rows are written with plain SQL as the database superuser, so they are
ordinary local writes on their side; each carries a CLAUDE-E2E marker and is
deleted by the test itself.
"""
import unittest

import syncenv as env

MARK = "CLAUDE-E2E"


class OdooSync(unittest.TestCase):
    db, schema, table = "odoo", "public", "product_category"
    cloud_outbound = "bahmni-cloud.odoo.all"     # what the cloud publishes down
    clinic_outbound = f"bahmni-{env.CLINIC_SLUG}.odoo.all"    # what the clinic publishes up

    def insert_sql(self, side):
        return (f"insert into product_category (name, complete_name, parent_id, create_uid, write_uid, "
                f"create_date, write_date) values ('{MARK}-{side}', 'All / {MARK}-{side}', 1, 2, 2, now(), now()) "
                f"returning id")

    def update_sql(self, row_id):
        return f"update product_category set name = name || '-upd', write_date = now() where id={row_id}"

    def marker_sql(self, row_id):
        return f"select name from product_category where id={row_id}"

    def _q(self, side, sql):
        return (env.clinic_pg if side == "clinic" else env.cloud_pg)(self.db, sql)

    def _count(self, side, row_id):
        return int(self._q(side, f"select count(*) from {self.schema}.{self.table} where id={row_id}")[0][0])

    def _roundtrip(self, origin, other, residue, other_topic_end, other_topic_events):
        """Insert at origin, see it at other, update, delete; other must never re-publish it."""
        echo_from = other_topic_end()
        row_id = int(self._q(origin, self.insert_sql(origin))[0][0])
        self.assertEqual(row_id % 10, residue, f"{origin} minted id {row_id}, expected residue {residue}")
        try:
            ok, secs = env.wait_until(lambda: self._count(other, row_id) == 1)
            self.assertTrue(ok, f"{self.table} {row_id} written at {origin} not at {other} after {secs}s")
            self._q(origin, self.update_sql(row_id))
            want = self._q(origin, self.marker_sql(row_id))
            ok, secs = env.wait_until(lambda: self._q(other, self.marker_sql(row_id)) == want)
            self.assertTrue(ok, f"update of {self.table} {row_id} not at {other} after {secs}s")
        finally:
            self._q(origin, f"delete from {self.schema}.{self.table} where id={row_id}")
        ok, secs = env.wait_until(lambda: self._count(other, row_id) == 0)
        self.assertTrue(ok, f"delete of {self.table} {row_id} not applied at {other} after {secs}s")
        echoes = [e for e in other_topic_events(echo_from) if e[0] == self.table and e[2] == row_id]
        self.assertEqual(echoes, [], f"{other} re-published {self.table} {row_id}: {echoes}")

    def test_clinic_to_cloud(self):
        self._roundtrip("clinic", "cloud", env.RESIDUE,
                        lambda: env.cloud_topic_end(self.cloud_outbound),
                        lambda off: env.cloud_topic_events(self.cloud_outbound, off))

    def test_cloud_to_clinic(self):
        self._roundtrip("cloud", "clinic", 0,
                        lambda: env.clinic_topic_end(self.clinic_outbound),
                        lambda off: env.clinic_topic_events(self.clinic_outbound, off))


class OpenELISSync(OdooSync):
    db, schema, table = "openelis", "clinlims", "sample"
    cloud_outbound = "bahmni-cloud.clinlims.all"
    clinic_outbound = f"bahmni-{env.CLINIC_SLUG}.clinlims.all"

    def insert_sql(self, side):
        return (f"insert into clinlims.sample (id, accession_number, entered_date, received_date, uuid) "
                f"values (nextval('clinlims.sample_seq'), '{MARK}-{side[:2]}', now(), now(), gen_random_uuid()) "
                f"returning id")

    def update_sql(self, row_id):
        return f"update clinlims.sample set accession_number = accession_number || '-u' where id={row_id}"

    def marker_sql(self, row_id):
        return f"select accession_number from clinlims.sample where id={row_id}"


if __name__ == "__main__":
    unittest.main(verbosity=2)
