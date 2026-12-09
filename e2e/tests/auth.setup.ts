import { test as setup, expect } from '@playwright/test';

const username = process.env.BAHMNI_USER ?? 'superman';
const password = process.env.BAHMNI_PASSWORD ?? 'Admin123';
const location = process.env.BAHMNI_LOCATION ?? 'Location-15';

setup('log in and choose a login location', async ({ page }) => {
  await page.goto('/bahmni/home/index.html#/login');
  await page.getByPlaceholder('Enter your username').fill(username);
  await page.getByPlaceholder('Enter your password').fill(password);
  await page.getByRole('button', { name: 'Login' }).click();

  await expect(page).toHaveURL(/#\/loginLocation/);
  await page.getByRole('combobox', { name: 'Location *' }).selectOption({ label: location });
  await page.getByRole('button', { name: 'Continue' }).click();

  await expect(page).toHaveURL(/#\/dashboard/);
  await expect(page.locator('[id="bahmni.registration"]')).toBeVisible();
  await page.context().storageState({ path: '.auth/superman.json' });
});
