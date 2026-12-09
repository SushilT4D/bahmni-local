import { test, expect } from '@playwright/test';
import fs from 'fs';
import path from 'path';
import { Patient, recordAdultCaseSheet, registerPatient, searchByNameOrPhone, startOpdVisit, uniqueName, uniquePhone } from './support';

// Simulated clinic users, each looping through a front-desk and consultation cycle
// until LOAD_MINUTES elapse. Every step's duration and outcome is appended to
// LOAD_LOG as one JSON line, for the memory report to line up against.
const MINUTES = Number(process.env.LOAD_MINUTES ?? 40);
const USERS = Number(process.env.LOAD_USERS ?? 3);
const LOG = process.env.LOAD_LOG ?? path.join('load-results', 'steps.jsonl');
const COMMON_NAMES = ['Ram', 'Kumar', 'Meena', 'Sita', 'Devi', 'Singh', 'Damor', 'Patel', 'Lal', 'Bai'];

fs.mkdirSync(path.dirname(LOG), { recursive: true });
test.describe.configure({ mode: 'parallel' });

for (let user = 1; user <= USERS; user++) {
  test(`simulated user ${user}`, async ({ page }) => {
    test.setTimeout((MINUTES + 10) * 60_000);
    const deadline = Date.now() + MINUTES * 60_000;
    let iteration = 0;

    const step = async (name: string, fn: () => Promise<unknown>): Promise<boolean> => {
      const started = Date.now();
      let ok = true;
      let error: string | undefined;
      try {
        await fn();
      } catch (e) {
        ok = false;
        error = String(e).split('\n')[0].slice(0, 240);
      }
      fs.appendFileSync(LOG, JSON.stringify({ ts: new Date().toISOString(), user, iteration, step: name, ms: Date.now() - started, ok, error }) + '\n');
      if (!ok) await page.goto('about:blank').catch(() => {});
      return ok;
    };

    while (Date.now() < deadline) {
      iteration++;
      let p: Patient | undefined;
      const registered = await step('register', async () => {
        p = await registerPatient(page, {
          givenName: uniqueName('Ld'),
          familyName: uniqueName('Load'),
          gender: Math.random() < 0.5 ? 'Male' : 'Female',
          birthdate: `${1950 + Math.floor(Math.random() * 55)}-0${1 + Math.floor(Math.random() * 9)}-1${Math.floor(Math.random() * 9)}`,
          phone: uniquePhone(),
        });
      });
      if (!registered || !p) continue;
      const patient = p;

      await step('search-name', async () => {
        await searchByNameOrPhone(page, 'Enter Name', patient.givenName);
        await expect(page.getByRole('row').filter({ hasText: patient.identifier! })).toBeVisible();
      });
      await step('search-phone', async () => {
        await searchByNameOrPhone(page, 'Enter Phone Number', patient.phone);
        await expect(page.getByRole('row').filter({ hasText: patient.identifier! })).toBeVisible();
      });
      await step('search-common-name', async () => {
        // Results are filtered to the login location, so a common name can match nothing;
        // the server-side search is what this step exercises.
        const searched = page.waitForResponse(r => /\/patient\/search$/.test(new URL(r.url()).pathname));
        await searchByNameOrPhone(page, 'Enter Name', COMMON_NAMES[Math.floor(Math.random() * COMMON_NAMES.length)]);
        expect((await searched).status()).toBe(200);
      });
      await step('search-id', async () => {
        await page.goto('/bahmni/registration/index.html#/search');
        await page.locator('#registrationNumber').fill(patient.identifier!);
        await page.getByRole('button', { name: 'Search' }).first().click();
        await expect(page).toHaveURL(new RegExp(`#/patient/${patient.uuid}`));
      });
      if (!(await step('start-visit', () => startOpdVisit(page, patient)))) continue;
      await step('clinical-active-list', async () => {
        await page.goto('about:blank');
        await page.goto('/bahmni/clinical/index.html#/default/patient/search');
        await expect(page.getByRole('link', { name: /Active \(\d+\)/ })).toBeVisible();
      });
      await step('case-sheet', () => recordAdultCaseSheet(page, patient));
      await step('dashboard', async () => {
        await page.goto('about:blank');
        await page.goto(`/bahmni/clinical/index.html#/default/patient/${patient.uuid}/dashboard`);
        await expect(page.getByRole('heading', { name: /^Forms/ })).toBeVisible();
      });
    }
  });
}
