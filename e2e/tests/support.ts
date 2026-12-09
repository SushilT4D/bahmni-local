import { expect, Page } from '@playwright/test';

/** Letters only: Bahmni rejects digits and spaces in patient names. */
export function uniqueName(prefix: string): string {
  const letters = 'abcdefghijklmnopqrstuvwxyz';
  let s = '';
  for (let i = 0; i < 6; i++) s += letters[Math.floor(Math.random() * letters.length)];
  return prefix + s;
}

/** The phone attribute must match ^\+91[1-9][0-9]{9}$. */
export function uniquePhone(): string {
  let digits = '9';
  for (let i = 0; i < 9; i++) digits += Math.floor(Math.random() * 10);
  return '+91' + digits;
}

export type Patient = {
  givenName: string;
  familyName: string;
  gender: 'Male' | 'Female';
  birthdate: string; // yyyy-mm-dd
  phone: string;
  identifier?: string;
  uuid?: string;
};

export const IDENTIFIER_PREFIX = process.env.BAHMNI_ID_PREFIX ?? 'RAW';

/** Buttons in Bahmni forms carry an icon glyph before their label. */
export function labelled(label: string): RegExp {
  return new RegExp('^\\W*' + label.replace(/[.*+?^${}()|[\]\\]/g, '\\$&') + '$');
}

/** Dismisses Bahmni's error popup if one is showing, and returns its text. */
export async function dismissError(page: Page): Promise<string | null> {
  const ok = page.getByRole('button', { name: 'OK' }).filter({ visible: true });
  if (!(await ok.count())) return null;
  const text = await page.locator('.message-container, .messages').filter({ visible: true }).first().innerText().catch(() => '');
  await ok.first().click();
  return text;
}

export async function registerPatient(page: Page, p: Patient): Promise<Patient> {
  await page.goto('/bahmni/registration/index.html#/patient/new');
  await expect(page.getByText('NEW PATIENT')).toBeVisible();

  await page.locator('select').filter({ has: page.locator('option', { hasText: new RegExp(`^${IDENTIFIER_PREFIX}$`) }) })
    .selectOption({ label: IDENTIFIER_PREFIX });
  await page.getByRole('textbox', { name: /first name should contain/ }).fill(p.givenName);
  await page.getByRole('textbox', { name: /last name should contain/ }).fill(p.familyName);
  await page.getByRole('combobox', { name: 'Gender *' }).selectOption({ label: p.gender });
  await page.locator('input[type=date][ng-model="patient.birthdate"]').fill(p.birthdate);
  await page.getByRole('textbox', { name: 'Phone Number *', exact: true }).fill(p.phone);

  await page.getByRole('button', { name: 'Save', exact: true }).click();
  await expect(page).toHaveURL(/#\/patient\/[0-9a-f-]{36}/);
  const idText = await page.getByText(/Patient Identifier\s*:?\s*[A-Z]+\d+/).first().innerText();
  const identifier = idText.match(/[A-Z]+\d+/)![0];
  const uuid = page.url().match(/patient\/([0-9a-f-]{36})/)![1];
  return { ...p, identifier, uuid };
}

export async function searchByNameOrPhone(page: Page, field: 'Enter Name' | 'Enter Phone Number', value: string) {
  await page.goto('/bahmni/registration/index.html#/search');
  await page.getByPlaceholder(field).fill(value);
  // The second Search button belongs to the name/phone/file-number form.
  await page.getByRole('button', { name: 'Search' }).nth(1).click();
}

export async function startOpdVisit(page: Page, p: Patient) {
  await page.goto(`/bahmni/registration/index.html#/patient/${p.uuid}`);
  await page.getByRole('button', { name: 'Start OPD visit' }).click();
  await expect(page).toHaveURL(/\/visit$/);
  await expect(page.getByText('Close Visit')).toBeVisible();
}

/** Opens a consultation, fills every mandatory Adult Case Sheet field and saves it. */
export async function recordAdultCaseSheet(page: Page, p: Patient) {
  await page.goto(`/bahmni/clinical/index.html#/default/patient/${p.uuid}/dashboard`);
  await expect(page.getByText(p.identifier!).filter({ visible: true }).first()).toBeVisible();

  await page.locator('a[ng-click="openConsultation()"]').filter({ visible: true }).first().click();
  await expect(page).toHaveURL(/concept-set-group\/observations/);

  await page.getByRole('button', { name: 'Add New Obs Form' }).click();
  await page.getByText('Adult Case Sheet', { exact: true }).filter({ visible: true }).first().click();
  await expect(page.getByRole('spinbutton', { name: 'Weight' })).toBeVisible();
  expect(await dismissError(page), 'error shown when the form opened').toBeNull();

  await page.getByRole('button', { name: labelled('New') }).click();
  await page.getByRole('button', { name: labelled('Clinic') }).click();
  await page.getByRole('spinbutton', { name: 'Weight' }).fill(String(45 + Math.floor(Math.random() * 40)));
  await page.getByRole('spinbutton', { name: 'Height' }).fill(String(150 + Math.floor(Math.random() * 35)));
  await page.getByRole('spinbutton', { name: 'Hemoglobin' }).fill(String(9 + Math.floor(Math.random() * 7)));
  await page.getByRole('button', { name: labelled('Negative (-)') }).click();

  // react-select v1 overlays its placeholder on the input, so focus it and type.
  const diagnosis = page.getByRole('combobox', { name: 'Diagnosis' });
  await diagnosis.focus();
  await diagnosis.pressSequentially('Fever', { delay: 80 });
  await expect(page.locator('.Select-menu-outer')).toContainText('Fever');
  await page.keyboard.press('Enter');

  // Severe illness, referred, admitted, subscription card, consulted on call.
  const no = page.getByRole('button', { name: labelled('No') });
  await expect(no).toHaveCount(5);
  for (let i = 0; i < 5; i++) await no.nth(i).click();

  await page.getByRole('spinbutton', { name: 'Receipt_number' }).fill(String(1000 + Math.floor(Math.random() * 9000)));
  await page.getByRole('spinbutton', { name: 'Fees_Amount' }).fill('50');
  await page.getByRole('button', { name: labelled('Dr. Pavitra') }).click();

  // The nurse list filters on whole first names, not short prefixes.
  const nurse = page.getByRole('combobox', { name: 'Nurse_Name' });
  await nurse.focus();
  await nurse.pressSequentially('Ramila', { delay: 80 });
  await expect(page.locator('.Select-menu-outer')).toContainText('Ramila');
  await page.keyboard.press('Enter');

  const saved = page.waitForResponse(r => /\/distro\/bahmniencounter$/.test(new URL(r.url()).pathname) && r.request().method() === 'POST');
  await page.getByRole('button', { name: /Save/ }).filter({ visible: true }).first().click();
  const response = await saved;
  expect(response.status(), await response.text()).toBe(200);
}
