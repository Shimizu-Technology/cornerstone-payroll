import { expect, test, type Page } from '@playwright/test';
import { employeeBaseUrl, mockEmployeeApi, tenantQuery } from './employee-fixtures';

// A business contractor (EIN on file, no SSN) signs up from its emailed invite
// with the business's full EIN in place of date of birth and SSN last 4
// (Leon, Dec 22 2026: every contractor gets the app). Fictional data only.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const TOKEN = 't'.repeat(40);

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
test.use({ baseURL: employeeBaseUrl });

async function shot(page: Page, name: string, width: number): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${width}-${name}.png`, fullPage: true });
}

for (const width of [390, 1280]) {
  test(`a business signs up with its EIN instead of a birth date and SSN at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    const log = await mockEmployeeApi(page);
    await page.goto(`/activate?${tenantQuery}#token=${TOKEN}`);
    await expect(page.getByLabel('Last 4 of your Social Security number')).toBeVisible();

    await page.getByRole('button', { name: 'Signing up for a business? Use its EIN instead' }).click();
    await expect(page.getByText('Your invite link is ready. Enter your business’s EIN to continue.')).toBeVisible();
    await expect(page.getByLabel('Month')).toHaveCount(0);
    await expect(page.getByLabel('Last 4 of your Social Security number')).toHaveCount(0);
    const ein = page.getByLabel(/Business EIN/);
    await ein.fill('123456789');
    await expect(ein).toHaveValue('12-3456789');
    await shot(page, 'business-01-ein-step', width);
    await ein.fill('12345');
    await page.getByRole('button', { name: 'Continue' }).click();
    await expect(page.getByText('Enter all 9 digits of the business’s EIN.')).toBeVisible();
    await ein.fill('123456789');

    await page.getByRole('button', { name: 'Continue' }).click();
    await expect(page.getByRole('heading', { level: 1, name: 'Your email' })).toBeVisible();
    await page.getByLabel('Your email').fill('books@example.net');
    await page.getByRole('checkbox', { name: /Employee App Terms/ }).check();
    await page.getByRole('button', { name: 'Create account' }).click();

    await expect.poll(() => log.requests.filter((request) => request.path === '/employee/activation').length).toBe(1);
    const body = log.requests.find((request) => request.path === '/employee/activation')!.body as Record<string, unknown>;
    expect(body).toMatchObject({ token: TOKEN, ein: '123456789', email: 'books@example.net' });
    expect(body).not.toHaveProperty('date_of_birth');
    expect(body).not.toHaveProperty('ssn_last4');
  });
}
