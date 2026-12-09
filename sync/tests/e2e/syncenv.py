"""Shared access for the end-to-end sync tests: clinic and cloud databases,
Kafka topics, Kafka Connect, and the clinic's OpenMRS.

The clinic is reached through the local container runtime; the cloud through
SSH (one multiplexed connection) and `docker exec`. SQL always travels on
stdin, never argv. Settings come from E2E_* environment variables; see
README.md for the list and defaults.
"""
import base64
import http.cookiejar
import json
import os
import re
import shlex
import ssl
import subprocess
import time
import urllib.error
import urllib.parse
import urllib.request

E = os.environ.get
CLINIC_RUNTIME = E("E2E_CLINIC_RUNTIME", "podman")
CLINIC_MYSQL = E("E2E_CLINIC_MYSQL", "clinic_bahmni-mysql_1")
CLINIC_PG = E("E2E_CLINIC_PG", "clinic_bahmni-postgres_1")
CLINIC_KAFKA = E("E2E_CLINIC_KAFKA", "kafka")
CLINIC_CONNECT = E("E2E_CLINIC_CONNECT", "http://localhost:8083")
CLOUD_SSH = E("E2E_CLOUD_SSH", "ubuntu@bhs-sandbox.bahmni.in")
CLOUD_SSH_KEY = os.path.expanduser(E("E2E_CLOUD_SSH_KEY", "~/.ssh/id_rsa"))
CLOUD_PREFIX = E("E2E_CLOUD_PREFIX", "bahmni-std-cloud-package-master")
OPENMRS_URL = E("E2E_OPENMRS_URL", "https://localhost/openmrs")
OPENMRS_USER = E("E2E_OPENMRS_USER", "superman")
OPENMRS_PASSWORD = E("E2E_OPENMRS_PASSWORD", "Admin123")
IDGEN_SOURCE = E("E2E_IDGEN_SOURCE", "d23bbf05-803a-46f6-95f3-d28179e2a5bb")
RESIDUE = int(E("E2E_RESIDUE", "4"))
CLINIC_SLUG = E("E2E_CLINIC_SLUG", "rawach")
TIMEOUT = int(E("E2E_TIMEOUT", "240"))

CLOUD_MYSQL = f"{CLOUD_PREFIX}-openmrsdb-1"
CLOUD_ODOO_PG = f"{CLOUD_PREFIX}-odoodb-1"
CLOUD_ELIS_PG = f"{CLOUD_PREFIX}-openelisdb-1"

_SSH = ["ssh", "-i", CLOUD_SSH_KEY, "-o", "BatchMode=yes", "-o", "ControlMaster=auto",
        "-o", "ControlPersist=300", "-o", "ControlPath=" + os.path.expanduser("~/.ssh/cm-e2e-%C"), CLOUD_SSH]


def _run(cmd, stdin=""):
    r = subprocess.run(cmd, input=stdin, capture_output=True, text=True, timeout=300)
    if r.returncode != 0:
        raise RuntimeError(f"{cmd[0]} failed ({r.returncode}): {r.stderr.strip()[-500:]}")
    return r.stdout


def _cloud(remote_cmd, stdin=""):
    return _run(_SSH + [remote_cmd], stdin)


def _rows(out):
    rows = []
    for line in out.splitlines():
        if line.startswith("mysql: [Warning]"):
            continue
        rows.append(tuple(None if v in ("NULL", "\\N") else v for v in line.split("\t")))
    return rows


_MYSQL = 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -N -B openmrs 2>&1'


def clinic_mysql(sql):
    return _rows(_run([CLINIC_RUNTIME, "exec", "-i", CLINIC_MYSQL, "sh", "-c", _MYSQL], sql))


def cloud_mysql(sql):
    return _rows(_cloud(f"docker exec -i {CLOUD_MYSQL} sh -c '{_MYSQL}'", sql))


def clinic_pg(db, sql):
    return _rows(_run([CLINIC_RUNTIME, "exec", "-i", CLINIC_PG, "psql", "-U", "postgres", "-d", db,
                       "-At", "-F", "\t", "-v", "ON_ERROR_STOP=1", "-q"], sql))


def cloud_pg(db, sql):
    container, user = (CLOUD_ODOO_PG, "odoo") if db == "odoo" else (CLOUD_ELIS_PG, "postgres")
    return _rows(_cloud(f"docker exec -i {container} psql -U {user} -d {db} -At -F '\t' -v ON_ERROR_STOP=1 -q", sql))


def wait_until(probe, timeout=TIMEOUT, interval=5):
    """Call probe() until it returns a truthy value; return (value, seconds)."""
    start = time.time()
    while True:
        value = probe()
        if value:
            return value, round(time.time() - start)
        if time.time() - start > timeout:
            return value, round(time.time() - start)
        time.sleep(interval)


# --- Kafka -----------------------------------------------------------------

# Kafka CLI tools are JVMs. Run inside the broker's container they share its
# memory limit, so they get a small heap here (clinic) or their own container (cloud).
_TOOL_HEAP = ["-e", "KAFKA_HEAP_OPTS=-Xmx64m"]
_CLOUD_TOOLS = (f"docker run --rm -m 512m --network {CLOUD_PREFIX}_default "
                f"{E('E2E_CLOUD_KAFKA_TOOLS_IMAGE', 'confluentinc/cp-kafka:7.6.0')}")


def clinic_topic_end(topic):
    out = _run([CLINIC_RUNTIME, "exec", *_TOOL_HEAP, CLINIC_KAFKA, "kafka-get-offsets", "--bootstrap-server",
                "localhost:9092", "--topic", topic])
    return sum(int(l.rsplit(":", 1)[1]) for l in out.splitlines() if l.startswith(topic + ":"))


def cloud_topic_end(topic):
    out = _cloud(f"{_CLOUD_TOOLS} kafka-run-class kafka.tools.GetOffsetShell --bootstrap-server kafka:29092 --topic {topic} 2>/dev/null")
    return sum(int(l.rsplit(":", 1)[1]) for l in out.splitlines() if l.startswith(topic + ":"))


def _events(out):
    events = []
    for line in out.splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        p = json.loads(line).get("payload") or {}
        row = p.get("after") or p.get("before") or {}
        events.append((p.get("source", {}).get("table"), p.get("op"), row.get("id")))
    return events


def clinic_topic_events(topic, from_offset):
    """(table, op, id) for every Debezium event in partition 0 from from_offset."""
    out = _run([CLINIC_RUNTIME, "exec", *_TOOL_HEAP, CLINIC_KAFKA, "kafka-console-consumer", "--bootstrap-server",
                "localhost:9092", "--topic", topic, "--partition", "0", "--offset", str(from_offset),
                "--timeout-ms", "15000"])
    return _events(out)


def cloud_topic_events(topic, from_offset):
    out = _cloud(f"{_CLOUD_TOOLS} kafka-console-consumer --bootstrap-server kafka:29092 --topic {topic} "
                 f"--partition 0 --offset {from_offset} --timeout-ms 15000 2>/dev/null")
    return _events(out)


# --- Kafka Connect ---------------------------------------------------------

def clinic_connect(path):
    with urllib.request.urlopen(CLINIC_CONNECT + path, timeout=60) as r:
        return json.loads(r.read())


def cloud_connect(path):
    return json.loads(_cloud("docker exec kafka-connect curl -s " + shlex.quote(f"localhost:8083{path}")))


# --- OpenMRS ---------------------------------------------------------------

class OpenMRS:
    """REST client plus the legacy-UI merge (which needs a session and a CSRF token)."""

    def __init__(self):
        self.ctx = ssl._create_unverified_context()
        self.jar = http.cookiejar.CookieJar()
        self.opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(self.jar),
                                                  urllib.request.HTTPSHandler(context=self.ctx))
        self.auth = "Basic " + base64.b64encode(f"{OPENMRS_USER}:{OPENMRS_PASSWORD}".encode()).decode()

    def rest(self, method, path, body=None):
        req = urllib.request.Request(
            f"{OPENMRS_URL}/ws/rest/v1/{path}", method=method,
            data=None if body is None else json.dumps(body).encode(),
            headers={"Authorization": self.auth, "Content-Type": "application/json", "Accept": "application/json"})
        try:
            with self.opener.open(req, timeout=120) as r:
                text = r.read()
        except urllib.error.HTTPError as e:
            raise RuntimeError(f"{method} {path}: HTTP {e.code} {e.read()[:400]!r}") from None
        return json.loads(text) if text else None

    def new_identifier(self):
        return self.rest("POST", f"idgen/identifiersource/{IDGEN_SOURCE}/identifier", {})["identifier"]

    def merge(self, preferred_id, non_preferred_id):
        """Merge non_preferred into preferred through admin/patients/mergePatients.form."""
        self.rest("GET", "session")
        js = self.opener.open(urllib.request.Request(
            f"{OPENMRS_URL}/csrfguard", headers={"Referer": f"{OPENMRS_URL}/admin/index.htm"}), timeout=60).read().decode()
        name = re.search(r"var tokenName = '([^']+)'", js).group(1)
        value = re.search(r"var masterTokenValue = '([^']+)'", js).group(1)
        data = urllib.parse.urlencode({"preferred": preferred_id, "nonPreferred": non_preferred_id, name: value}).encode()
        req = urllib.request.Request(f"{OPENMRS_URL}/admin/patients/mergePatients.form", data=data, headers={
            name: value, "Referer": f"{OPENMRS_URL}/admin/patients/mergePatients.form",
            "Content-Type": "application/x-www-form-urlencoded"})
        with self.opener.open(req, timeout=300) as r:
            r.read()


# --- OpenMRS row comparison -------------------------------------------------

# table -> (primary key, condition selecting the rows of persons {ids})
OPENMRS_TABLES = {
    "person": ("person_id", "person_id in ({ids})"),
    "patient": ("patient_id", "patient_id in ({ids})"),
    "patient_identifier": ("patient_identifier_id", "patient_id in ({ids})"),
    "person_name": ("person_name_id", "person_id in ({ids})"),
    "person_address": ("person_address_id", "person_id in ({ids})"),
    "person_attribute": ("person_attribute_id", "person_id in ({ids})"),
    "visit": ("visit_id", "patient_id in ({ids})"),
    "encounter": ("encounter_id", "patient_id in ({ids})"),
    "encounter_provider": ("encounter_provider_id",
                           "encounter_id in (select encounter_id from encounter where patient_id in ({ids}))"),
    "obs": ("obs_id", "person_id in ({ids})"),
    "orders": ("order_id", "patient_id in ({ids})"),
    "drug_order": ("order_id", "order_id in (select order_id from orders where patient_id in ({ids}))"),
    "test_order": ("order_id", "order_id in (select order_id from orders where patient_id in ({ids}))"),
    "patient_program": ("patient_program_id", "patient_id in ({ids})"),
    "patient_state": ("patient_state_id",
                      "patient_program_id in (select patient_program_id from patient_program where patient_id in ({ids}))"),
}

_columns = {}


def openmrs_columns(table):
    if table not in _columns:
        rows = clinic_mysql(f"select column_name from information_schema.columns where table_schema='openmrs' "
                            f"and table_name='{table}' order by ordinal_position")
        _columns[table] = [r[0] for r in rows]
    return _columns[table]


def openmrs_rows(side, table, person_ids):
    pk, cond = OPENMRS_TABLES[table]
    cols = ", ".join(f"`{c}`" for c in openmrs_columns(table))
    ids = ",".join(str(int(i)) for i in person_ids)
    sql = f"select {cols} from {table} where {cond.format(ids=ids)} order by {pk}"
    return (clinic_mysql if side == "clinic" else cloud_mysql)(sql)


def openmrs_diff(person_ids, tables=OPENMRS_TABLES):
    """{table: (clinic_rows, cloud_rows)} for every table where the two sides differ."""
    diff = {}
    for t in tables:
        a, b = openmrs_rows("clinic", t, person_ids), openmrs_rows("cloud", t, person_ids)
        if a != b:
            diff[t] = (a, b)
    return diff
