# Bahmni UI end-to-end tests

Playwright tests that drive the clinic's Bahmni UI through the proxy: registration
(create patients, search by name, phone and identifier, start an OPD visit) and
clinical (active-visit list, consultation with an Adult Case Sheet).

```bash
cd e2e
npm install
npx playwright install chromium
npx playwright test          # runs against https://localhost
npx playwright show-report   # HTML report, with traces and video for failures
```

| Variable | Default | Purpose |
|---|---|---|
| `BAHMNI_URL` | `https://localhost` | Base URL of the clinic proxy |
| `BAHMNI_USER` / `BAHMNI_PASSWORD` | `superman` / `Admin123` | Login |
| `BAHMNI_LOCATION` | `Location-15` | Login location |
| `BAHMNI_ID_PREFIX` | `RAW` | Identifier prefix chosen at registration |

Every run registers two new patients with random letter-only names and `+91`
phone numbers, in the database the stack points at.

`tests/auth.setup.ts` logs in once and saves the session to `.auth/`; the
scenarios in `tests/scenarios.spec.ts` run in order and share one patient.
