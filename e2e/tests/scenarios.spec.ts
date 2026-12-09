import { test, expect } from '@playwright/test';
import { Patient, recordAdultCaseSheet, registerPatient, searchByNameOrPhone, startOpdVisit, uniqueName, uniquePhone } from './support';

// One patient flows through registration, search, visit and consultation, so the
// scenarios run in order and share it.
test.describe.configure({ mode: 'serial' });

let patient: Patient;
let second: Patient;

test.describe('registration', () => {
  test('registers a new patient', async ({ page }) => {
    patient = await registerPatient(page, {
      givenName: uniqueName('Pw'),
      familyName: uniqueName('Test'),
      gender: 'Male',
      birthdate: '1990-05-15',
      phone: uniquePhone(),
    });
    expect(patient.identifier).toMatch(/^[A-Z]+\d+$/);
    expect(patient.uuid).toBeTruthy();
  });

  test('registers a second patient', async ({ page }) => {
    second = await registerPatient(page, {
      givenName: uniqueName('Pw'),
      familyName: uniqueName('Test'),
      gender: 'Female',
      birthdate: '1985-11-02',
      phone: uniquePhone(),
    });
    expect(second.identifier).not.toBe(patient.identifier);
  });

  test('finds a patient by name', async ({ page }) => {
    await searchByNameOrPhone(page, 'Enter Name', patient.givenName);
    const row = page.getByRole('row').filter({ hasText: patient.identifier! });
    await expect(row).toBeVisible();
    await expect(row).toContainText(`${patient.givenName} ${patient.familyName}`);
  });

  test('finds a patient by phone number', async ({ page }) => {
    await searchByNameOrPhone(page, 'Enter Phone Number', second.phone);
    const row = page.getByRole('row').filter({ hasText: second.identifier! });
    await expect(row).toBeVisible();
    await expect(row).toContainText(second.phone);
  });

  test('opens a patient by identifier', async ({ page }) => {
    await page.goto('/bahmni/registration/index.html#/search');
    await page.locator('#registrationNumber').fill(patient.identifier!);
    await page.getByRole('button', { name: 'Search' }).first().click();
    await expect(page).toHaveURL(new RegExp(`#/patient/${patient.uuid}`));
    await expect(page.getByText(patient.identifier!).first()).toBeVisible();
  });

  test('starts an OPD visit', async ({ page }) => {
    await startOpdVisit(page, patient);
  });
});

test.describe('clinical', () => {
  test('lists the patient among active visits', async ({ page }) => {
    await page.goto('/bahmni/clinical/index.html#/default/patient/search');
    await expect(page.getByRole('link', { name: /Active \(\d+\)/ })).toBeVisible();
    await expect(page.getByText(`${patient.givenName} ${patient.familyName}`).first()).toBeVisible();
  });

  test('records an Adult Case Sheet in a consultation', async ({ page }) => {
    await recordAdultCaseSheet(page, patient);

    const forms = await page.request.get(`/openmrs/ws/rest/v1/bahmnicore/patient/${patient.uuid}/forms?formType=v2&numberOfVisits=1`);
    expect(forms.status()).toBe(200);
    const recorded = (await forms.json()) as { formName: string }[];
    expect(recorded.map(f => f.formName)).toContain('Adult Case Sheet');

    // A fresh load: a hash-only navigation would keep the dashboard rendered before the save.
    await page.goto('about:blank');
    await page.goto(`/bahmni/clinical/index.html#/default/patient/${patient.uuid}/dashboard`);
    const formsPanel = page.getByRole('heading', { name: /^Forms/ })
      .locator('xpath=ancestor::*[contains(concat(" ", normalize-space(@class), " "), " dashboard-section ") or self::section][1]');
    await expect(formsPanel).toContainText('Adult Case Sheet');
  });
});
