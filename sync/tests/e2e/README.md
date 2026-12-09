# End-to-end sync tests

Live tests of clinic ↔ cloud sync against a running clinic stack and the cloud
server. They create real rows (marked `Zz…`/`Synctest` patients, `CLAUDE-E2E`
Odoo categories and OpenELIS samples), check them on the other side, and
remove them again.

```bash
python3 -m unittest discover -s sync/tests/e2e -v           # everything
python3 -m unittest discover -s sync/tests/e2e -p 'test_connectors.py' -v   # one file
```

| File | Covers |
|---|---|
| `test_connectors.py` | every connector task RUNNING on both nodes; live cloud configs equal the rendered `cloud/connectors/*.json`; MySQL sinks key on the record key and apply deletes; Postgres loop guard (sink origins, `origin=none` sources, origins exist). Read-only. |
| `test_openmrs.py` | through OpenMRS REST and the legacy merge page: create patient; edit name, address, attribute; purge an attribute; visit + encounter + provider + obs + lab and drug orders, then purge; program enrollment with a state, then purge; merge; purge patients. After each step every row of the involved patients in 15 tables must match column-for-column on the cloud. |
| `test_odoo_openelis.py` | Odoo `product_category` and OpenELIS `sample`, both directions: insert, update, delete reach the other side, ids carry the right residue, and the receiving side never re-publishes the row. |

Merging a patient that has obs/orders ran OpenMRS out of heap (see `TASKS.md`),
so that case is opt-in: `E2E_MERGE_CLINICAL=1`.

## Settings

| Variable | Default |
|---|---|
| `E2E_CLINIC_RUNTIME` | `podman` |
| `E2E_CLINIC_MYSQL` / `E2E_CLINIC_PG` / `E2E_CLINIC_KAFKA` | `clinic_bahmni-mysql_1` / `clinic_bahmni-postgres_1` / `kafka` |
| `E2E_CLINIC_CONNECT` | `http://localhost:8083` |
| `E2E_CLOUD_SSH` / `E2E_CLOUD_SSH_KEY` | `ubuntu@bhs-sandbox.bahmni.in` / `~/.ssh/id_rsa` |
| `E2E_CLOUD_PREFIX` | `bahmni-std-cloud-package-master` |
| `E2E_CLOUD_KAFKA_TOOLS_IMAGE` | `confluentinc/cp-kafka:7.6.0` |
| `E2E_OPENMRS_URL` / `E2E_OPENMRS_USER` / `E2E_OPENMRS_PASSWORD` | `https://localhost/openmrs` / `superman` / `Admin123` |
| `E2E_IDGEN_SOURCE` | Rawach's identifier source |
| `E2E_RESIDUE` | `4` |
| `E2E_TIMEOUT` | `240` seconds per sync wait |

Kafka CLI tools never run inside a broker container with a default heap: on
the clinic they get `-Xmx64m`, on the cloud they run in a throwaway container.
A full-size tool JVM inside the broker's container shares its memory limit and
once got the clinic broker OOM-killed.
