"""OpenMRS clinic -> cloud: create, update, delete, visits/encounters, merge, purge.

Every change is made through OpenMRS itself (REST, and the legacy merge page),
then the clinic's rows are compared column-for-column with the cloud's. The
tests run in name order and share the patients they create; tearDownClass
purges whatever is left.
"""
import datetime
import random
import string
import unittest

import syncenv as env

PATIENT_ID_TYPE = "81433852-3f10-11e4-adec-0800271c1b75"   # "Patient Identifier"
MOBILE_ATTR = "c1f7fd17-3f10-11e4-adec-0800271c1b75"       # "Mobile No"
WEIGHT = "5089AAAAAAAAAAAAAAAAAAAAAAAAAAAA"                 # numeric
HAEMOGLOBIN = "fe769568-16da-4d9e-9c99-fbed0a8a60f5"       # LabTest
ALBENDAZOLE = "f8b27938-33d6-4de1-b767-d6d399948577"       # drug
TABLETS = "86239663-7b04-4563-b877-d7efc4fe6c46"           # "Tablet(s)"
OUTPATIENT = "6f0c9a92-6f24-11e3-af88-005056821db0"
TB_PROGRAM = "b968ecad-8451-4193-af0c-dd0072c911a9"
TB_STATE = "53c56005-9bad-47ce-bb02-4cb6f674e7d6"          # Initial Treatment Phase


def tag():
    return "".join(random.choices(string.ascii_lowercase, k=6))


class OpenMRSSync(unittest.TestCase):
    om = None
    patients = {}   # label -> {"uuid", "id"}

    @classmethod
    def setUpClass(cls):
        cls.om = env.OpenMRS()
        cls.location = cls.om.rest("GET", "location?tag=Login%20Location")["results"][0]["uuid"]
        cls.visit_type = cls.om.rest("GET", "visittype")["results"][0]["uuid"]
        cls.encounter_type = cls.om.rest("GET", "encountertype")["results"][0]["uuid"]
        cls.encounter_role = cls.om.rest("GET", "encounterrole")["results"][0]["uuid"]
        cls.provider = cls.om.rest("GET", "provider?limit=1")["results"][0]["uuid"]

    @classmethod
    def tearDownClass(cls):
        for p in cls.patients.values():
            cls._purge_everything(p)

    @classmethod
    def _purge_everything(cls, p):
        """Purge a patient's rows children-first, each through OpenMRS."""
        pid = int(p["id"])
        steps = [
            ("obs", f"select uuid from obs where person_id={pid} order by obs_id desc"),
            ("order", f"select uuid from orders where patient_id={pid} order by order_id desc"),
            ("encounter", f"select uuid from encounter where patient_id={pid}"),
            ("visit", f"select uuid from visit where patient_id={pid}"),
            ("programenrollment", f"select uuid from patient_program where patient_id={pid}"),
        ]
        for resource, sql in steps:
            for (uuid,) in env.clinic_mysql(sql):
                try:
                    cls.om.rest("DELETE", f"{resource}/{uuid}?purge=true")
                except RuntimeError:
                    pass
        try:
            cls.om.rest("DELETE", f"patient/{p['uuid']}?purge=true")
        except RuntimeError:
            pass

    # --- helpers ----------------------------------------------------------

    def create_patient(self, label):
        t = tag()
        body = {
            "person": {
                "names": [{"givenName": f"Zz{t}", "familyName": "Synctest"}],
                "gender": "O", "birthdate": "1990-01-01",
                "addresses": [{"cityVillage": f"Testville {t}"}],
                "attributes": [{"attributeType": MOBILE_ATTR, "value": "+919000000000"}],
            },
            "identifiers": [{"identifier": self.om.new_identifier(), "identifierType": PATIENT_ID_TYPE,
                             "location": self.location, "preferred": True}],
        }
        uuid = self.om.rest("POST", "patient", body)["uuid"]
        pid = int(env.clinic_mysql(f"select person_id from person where uuid='{uuid}'")[0][0])
        self.assertEqual(pid % 10, env.RESIDUE, f"clinic minted person_id {pid} outside residue {env.RESIDUE}")
        self.patients[label] = {"uuid": uuid, "id": pid}
        return self.patients[label]

    def assert_in_sync(self, person_ids, what):
        diff, secs = env.wait_until(lambda: not env.openmrs_diff(person_ids) or None)
        remaining = env.openmrs_diff(person_ids)
        self.assertEqual(remaining, {}, f"{what}: cloud differs from clinic after {secs}s")

    @staticmethod
    def _now():
        # a few minutes back: OpenMRS rejects encounters dated after its own clock
        return (datetime.datetime.now() - datetime.timedelta(minutes=5)).strftime("%Y-%m-%dT%H:%M:%S.000+0530")

    def add_visit_with_encounter(self, p):
        now = self._now()
        visit = self.om.rest("POST", "visit", {"patient": p["uuid"], "visitType": self.visit_type,
                                               "startDatetime": now, "location": self.location})
        enc = self.om.rest("POST", "encounter", {"patient": p["uuid"], "encounterType": self.encounter_type,
                                                 "location": self.location, "encounterDatetime": now,
                                                 "visit": visit["uuid"],
                                                 "encounterProviders": [{"provider": self.provider,
                                                                         "encounterRole": self.encounter_role}]})
        return visit["uuid"], enc["uuid"]

    def add_clinical_data(self, p, enc):
        """A weight obs, a lab order and a drug order on the encounter."""
        now = self._now()
        obs = self.om.rest("POST", "obs", {"person": p["uuid"], "concept": WEIGHT, "obsDatetime": now,
                                           "value": 70, "encounter": enc})
        test = self.om.rest("POST", "order", {"type": "testorder", "patient": p["uuid"], "encounter": enc,
                                              "careSetting": OUTPATIENT, "orderer": self.provider,
                                              "concept": HAEMOGLOBIN})
        drug = self.om.rest("POST", "order", {"type": "drugorder", "patient": p["uuid"], "encounter": enc,
                                              "careSetting": OUTPATIENT, "orderer": self.provider,
                                              "drug": ALBENDAZOLE,
                                              "dosingType": "org.openmrs.FreeTextDosingInstructions",
                                              "dosingInstructions": "1 tablet once", "quantity": 1,
                                              "quantityUnits": TABLETS, "numRefills": 0})
        return obs["uuid"], test["uuid"], drug["uuid"]

    # --- tests ------------------------------------------------------------

    def test_01_create_patient(self):
        p = self.create_patient("A")
        self.assert_in_sync([p["id"]], "new patient")
        for table in ("person", "patient", "patient_identifier", "person_name", "person_address", "person_attribute"):
            self.assertTrue(env.openmrs_rows("cloud", table, [p["id"]]), f"no {table} row on cloud")

    def test_02_update_patient(self):
        p = self.patients["A"]
        person = self.om.rest("GET", f"person/{p['uuid']}?v=full")
        self.om.rest("POST", f"person/{p['uuid']}/name/{person['preferredName']['uuid']}",
                     {"givenName": f"Zz{tag()}"})
        self.om.rest("POST", f"person/{p['uuid']}/address/{person['preferredAddress']['uuid']}",
                     {"cityVillage": f"Moved {tag()}"})
        attr = person["attributes"][0]["uuid"]
        self.om.rest("POST", f"person/{p['uuid']}/attribute/{attr}", {"value": "+919111111111"})
        self.assert_in_sync([p["id"]], "updated name, address, attribute")

    def test_03_delete_attribute(self):
        p = self.patients["A"]
        attr = self.om.rest("GET", f"person/{p['uuid']}/attribute")["results"][0]["uuid"]
        attr_id = env.clinic_mysql(f"select person_attribute_id from person_attribute where uuid='{attr}'")[0][0]
        self.om.rest("DELETE", f"person/{p['uuid']}/attribute/{attr}?purge=true")
        self.assertEqual(env.clinic_mysql(f"select count(*) from person_attribute where person_attribute_id={attr_id}")[0][0], "0")
        gone, secs = env.wait_until(lambda: env.cloud_mysql(
            f"select count(*) from person_attribute where person_attribute_id={attr_id}")[0][0] == "0")
        self.assertTrue(gone, f"purged person_attribute {attr_id} still on cloud after {secs}s")
        self.assert_in_sync([p["id"]], "after attribute purge")

    def test_04_visit_encounter_then_purge(self):
        p = self.patients["A"]
        visit, enc = self.add_visit_with_encounter(p)
        obs, test, drug = self.add_clinical_data(p, enc)
        for table, sql in (("obs", f"select count(*) from obs where uuid='{obs}'"),
                           ("test_order", f"select count(*) from test_order t join orders o using (order_id) where o.uuid='{test}'"),
                           ("drug_order", f"select count(*) from drug_order d join orders o using (order_id) where o.uuid='{drug}'")):
            self.assertEqual(env.clinic_mysql(sql)[0][0], "1", f"no {table} row created on the clinic")
        self.assert_in_sync([p["id"]], "new visit, encounter, obs, lab and drug orders")
        clinical = (f"select (select count(*) from obs where person_id={p['id']}) + "
                    f"(select count(*) from orders where patient_id={p['id']})")
        self.assertNotEqual(env.cloud_mysql(clinical)[0][0], "0", "obs/orders did not reach the cloud")
        for (uuid,) in env.clinic_mysql(f"select uuid from obs where person_id={p['id']}"):
            self.om.rest("DELETE", f"obs/{uuid}?purge=true")
        for (uuid,) in env.clinic_mysql(f"select uuid from orders where patient_id={p['id']} order by order_id desc"):
            self.om.rest("DELETE", f"order/{uuid}?purge=true")
        self.assertEqual(env.clinic_mysql(clinical)[0][0], "0", "purge left obs/orders on the clinic")
        gone, secs = env.wait_until(lambda: env.cloud_mysql(clinical)[0][0] == "0")
        self.assertTrue(gone, f"purged obs/orders still on cloud after {secs}s")
        enc_id = env.clinic_mysql(f"select encounter_id from encounter where uuid='{enc}'")[0][0]
        visit_id = env.clinic_mysql(f"select visit_id from visit where uuid='{visit}'")[0][0]
        ep_ids = [r[0] for r in env.clinic_mysql(f"select encounter_provider_id from encounter_provider where encounter_id={enc_id}")]
        self.assertTrue(ep_ids, "encounter was created without an encounter_provider row")
        self.om.rest("DELETE", f"encounter/{enc}?purge=true")
        self.om.rest("DELETE", f"visit/{visit}?purge=true")
        count = (f"select (select count(*) from encounter where encounter_id={enc_id}) + "
                 f"(select count(*) from visit where visit_id={visit_id}) + "
                 f"(select count(*) from encounter_provider where encounter_provider_id in ({','.join(ep_ids)}))")
        self.assertEqual(env.clinic_mysql(count)[0][0], "0", "purge left encounter/visit/encounter_provider rows on the clinic")
        gone, secs = env.wait_until(lambda: env.cloud_mysql(count)[0][0] == "0")
        self.assertTrue(gone, f"purged encounter {enc_id} / visit {visit_id} / providers {ep_ids} still on cloud after {secs}s")
        self.assert_in_sync([p["id"]], "after encounter and visit purge")

    def test_04b_program_enrollment_then_purge(self):
        p = self.patients["A"]
        today = datetime.date.today().isoformat()
        enr = self.om.rest("POST", "programenrollment", {"patient": p["uuid"], "program": TB_PROGRAM,
                                                         "dateEnrolled": today,
                                                         "states": [{"state": TB_STATE, "startDate": today}]})
        n = env.clinic_mysql(f"select count(*) from patient_state s join patient_program pp using (patient_program_id) where pp.uuid='{enr['uuid']}'")[0][0]
        self.assertNotEqual(n, "0", "enrollment created no patient_state row on the clinic")
        self.assert_in_sync([p["id"]], "program enrollment with a state")
        self.om.rest("DELETE", f"programenrollment/{enr['uuid']}?purge=true")
        programs = (f"select (select count(*) from patient_program where patient_id={p['id']}) + "
                    f"(select count(*) from patient_state where patient_program_id in "
                    f"(select patient_program_id from patient_program where patient_id={p['id']}))")
        self.assertEqual(env.clinic_mysql(programs)[0][0], "0", "purge left program rows on the clinic")
        self.assert_in_sync([p["id"]], "after program purge")

    def test_05_merge_patients(self):
        a = self.patients["A"]
        b = self.create_patient("B")
        self.add_visit_with_encounter(b)
        self.assert_in_sync([a["id"], b["id"]], "second patient with visit")
        self.om.merge(a["id"], b["id"])
        voided = env.clinic_mysql(f"select voided from person where person_id={b['id']}")[0][0]
        self.assertEqual(voided, "1", "merge did not void the non-preferred patient on the clinic")
        moved = env.clinic_mysql(f"select count(*) from encounter where patient_id={a['id']}")[0][0]
        self.assertNotEqual(moved, "0", "merge did not move the encounter to the preferred patient")
        self.assert_in_sync([a["id"], b["id"]], "after merge")

    @unittest.skipUnless(env.E("E2E_MERGE_CLINICAL") == "1",
                         "merging a patient with obs/orders ran OpenMRS out of heap on 2026-10-08; set E2E_MERGE_CLINICAL=1 to run")
    def test_05b_merge_patients_with_clinical_data(self):
        a = self.patients["A"]
        c = self.create_patient("C")
        _, enc = self.add_visit_with_encounter(c)
        self.add_clinical_data(c, enc)
        self.assert_in_sync([a["id"], c["id"]], "third patient with obs and orders")
        self.om.merge(a["id"], c["id"])
        moved = env.clinic_mysql(f"select (select count(*) from obs where person_id={a['id']}), "
                                 f"(select count(*) from orders where patient_id={a['id']})")[0]
        self.assertNotIn("0", moved, f"merge did not move obs/orders to the preferred patient: {moved}")
        self.assert_in_sync([a["id"], c["id"]], "after merge with clinical data")

    def test_06_purge_patients(self):
        ids = [p["id"] for p in self.patients.values()]
        for p in list(self.patients.values()):
            self._purge_everything(p)
        for t in env.OPENMRS_TABLES:
            self.assertEqual(env.openmrs_rows("clinic", t, ids), [], f"clinic still has {t} rows after purge")
        self.assert_in_sync(ids, "after purge")
        self.patients.clear()


if __name__ == "__main__":
    unittest.main(verbosity=2)
