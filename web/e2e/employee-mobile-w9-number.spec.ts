import { expect, test } from '@playwright/test';
import { context, employeeBaseUrl, json, mockEmployeeApi, signIn, tenantQuery } from './employee-fixtures';

// The W-9 taxpayer number box on a phone, in Chromium (Pixel) and WebKit (iPhone):
// drawn as dots without type="password", so no password manager offers a saved
// password or to save the number, while Show/Hide and the field's name still work.
// Fictional people and an unissued test number only.
test.use({ baseURL: employeeBaseUrl, viewport: { width: 390, height: 844 }, reducedMotion: 'reduce' });

const ceremony = {
  id: 7, digest: 'a'.repeat(64), status: 'approved',
  certification_text: 'Under penalties of perjury, I certify that:\n1. The number shown on this form is my correct taxpayer identification number; and',
  program_notice: 'When you select Sign Form W-9, you are making the Part II certification above under penalties of perjury.',
};

test('the number box hides the number without being a password box', async ({ page }) => {
  await signIn(page);
  await mockEmployeeApi(page, {
    context: { ...context, first_name: 'Casey', worker_type: '1099', w9_request: { state: 'open', requested_on: '2026-12-22', can_sign_online: true } },
    taxForms: [],
  });
  await page.route('**/api/v1/employee/w9', (route) => json(route, { data: {
    company_name: 'Coral Kitchen', can_sign: true, form_label: 'Form W-9 (Rev. March 2024)',
    official_form_url: 'https://www.irs.gov/pub/irs-pdf/fw9.pdf', ceremony, submissions: [],
  } }));
  await page.goto(`/taxes/w9?${tenantQuery}`);

  await page.getByLabel('Line 1 · Name, as shown on your income tax return').fill('Casey Fictional');
  await page.getByRole('radio', { name: 'Individual/sole proprietor' }).check();
  await page.getByRole('button', { name: 'Continue' }).click();
  await page.getByLabel('Line 5 · Street address, with apartment or suite').fill('123 Example Lane');
  await page.getByLabel('Line 6 · City or town', { exact: true }).fill('Hagatna');
  await page.getByLabel('ZIP code').fill('96910');
  await page.getByRole('button', { name: 'Continue' }).click();
  await page.getByRole('radio', { name: 'Social Security number (SSN)' }).check();

  const number = page.getByRole('textbox', { name: 'Social Security number' });
  await expect(number).toHaveAttribute('type', 'text');
  await expect(number).toHaveAttribute('autocomplete', 'off');
  await expect(page.locator('input[type="password"]')).toHaveCount(0);
  const security = () => number.evaluate((element) => getComputedStyle(element).getPropertyValue('-webkit-text-security'));
  expect(await security()).toBe('disc');
  await expect(number).toHaveAccessibleDescription(/Hidden as you type\./);

  // A number with spaces (as pasted) stays whole.
  await number.fill('  899 43 1010  ');
  await expect(number).toHaveValue('899431010');

  await page.getByRole('button', { name: 'Show number' }).click();
  await expect(page.getByRole('button', { name: 'Hide number' })).toHaveAttribute('aria-pressed', 'true');
  expect(await security()).toBe('none');
  await expect(number).toHaveAccessibleDescription(/Shown as you type\./);
  await page.getByRole('button', { name: 'Hide number' }).click();
  expect(await security()).toBe('disc');
});
