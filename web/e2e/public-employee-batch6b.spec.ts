import { expect, test, type Page } from '@playwright/test';
import { context, employeeBaseUrl, job, mockEmployeeApi, signIn, statements2026, tenantQuery, type EmployeeMock } from './employee-fixtures';

// Batch 6b, worker app, at 390 and 1280 px with every call mocked and made-up
// people: a tax form's main amounts beside Download, the 1099-NEC business
// name answer in Help, which payday the next amount is for, and the note when
// a later payday isn't in a stub's year totals.
//
// CAPTURE_EVIDENCE=1 writes screenshots to evidence/batch6-client-worker/
// (CAPTURE_PREFIX=before- with this spec run against main's screens, which
// only takes the pictures).
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../evidence/batch6-client-worker';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const after = PREFIX !== 'before-';

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
test.use({ baseURL: employeeBaseUrl, timezoneId: 'Pacific/Guam', reducedMotion: 'reduce' });

async function shot(page: Page, name: string, fullPage = false): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  const width = page.viewportSize()?.width ?? 390;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${width}-employee-${name}.png`, fullPage });
}

async function open(page: Page, path: string, mock: EmployeeMock = {}): Promise<void> {
  await signIn(page);
  await page.clock.setFixedTime(new Date('2027-01-25T09:00:00+10:00'));
  await mockEmployeeApi(page, { ...mock, context: { ...context, ...(mock.context ?? {}) } });
  await page.goto(`${path}${path.includes('?') ? '&' : '?'}${tenantQuery}`);
}

async function noSidewaysScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
}

const w2 = {
  id: 12, tax_year: 2026, kind: 'w2gu', status: 'posted', corrected: false, posted_at: '2027-01-20T00:00:00Z', pdf_available: true, available_through: '2027-10-15',
  amounts: { box1: '48024.00', box2: '3582.78', box3: '48024.00', box4: '2977.49', box5: '48024.00', box6: '696.35' },
};

for (const width of [390, 1280]) {
  test.describe(`worker batch 6b at ${width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
    });

    test('Tax forms show the W-2GU\'s main amounts beside Download, behind Show amounts', async ({ page }) => {
      await open(page, '/taxes', { taxForms: [w2] });
      await expect(page.getByRole('heading', { name: '2026 W-2GU' })).toBeVisible();
      if (after) {
        const show = page.getByRole('button', { name: 'Show amounts' });
        await show.focus();
        await page.keyboard.press('Enter');
      }
      await shot(page, 'tax-forms-amounts');
      if (!after) return;
      const amounts = page.getByLabel('Amounts on your 2026 W-2GU');
      await expect(amounts).toContainText('Wages (Box 1)$48,024.00');
      await expect(amounts).toContainText('Guam income tax withheld (Box 2)$3,582.78');
      await expect(page.getByRole('button', { name: /Download W-2GU/ })).toBeVisible();
      await expect(page.locator('main')).not.toContainText(/\d{3}-\d{2}-\d{4}/);
      await noSidewaysScroll(page);
    });

    test('a contractor finds the 1099-NEC business name answer in Help', async ({ page }) => {
      await open(page, '/help', { context: { worker_type: '1099' } });
      const question = page.locator('details[data-question="1099-name"]');
      if (after) {
        await question.locator('summary').focus();
        await page.keyboard.press('Enter');
      }
      await expect(page.getByRole('heading', { level: 1, name: 'Help' })).toBeVisible();
      await shot(page, 'help-1099-name');
      if (!after) return;
      await expect(question).toContainText('Can my 1099-NEC be under my business name?');
      await expect(question).toContainText('will need a new W-9 from you with your business name.');
      await noSidewaysScroll(page);
    });

    test('My job says which payday the next amount is for', async ({ page }) => {
      await open(page, '/my-info', {
        job: { ...job, pay: { type: 'hourly', rates: [{ label: null, rate: '650.00', change: { rate: '2275.00', effective_on: null, pay_date: '2027-01-29' } }] } },
      });
      await expect(page.getByRole('heading', { name: 'My job' })).toBeVisible();
      await page.getByRole('button', { name: 'Show amounts' }).first().click();
      await page.getByRole('heading', { name: 'My job' }).scrollIntoViewIfNeeded();
      await shot(page, 'my-job-payday');
      if (!after) return;
      await expect(page.getByText('Your Jan 29 paycheck uses $2,275.00 an hour')).toBeVisible();
      await noSidewaysScroll(page);
    });

    test('a stub says when a later payday isn\'t in its year totals yet', async ({ page }) => {
      // Dec 17's stub, with the Dec 31 payday already paid and counted on the W-2GU.
      const dec17 = { ...statements2026[0], id: 907, check_date: '2026-12-17', later_payday_on: '2026-12-31',
        pay_period: { start_date: '2026-11-29', end_date: '2026-12-12', pay_date: '2026-12-17', run_purpose: 'regular' } };
      await open(page, '/pay/907', { statements: () => [dec17, ...statements2026] });
      await expect(page.getByRole('heading', { name: 'This year so far' })).toBeVisible();
      await page.getByRole('heading', { name: 'This year so far' }).scrollIntoViewIfNeeded();
      await shot(page, 'stub-later-payday');
      if (!after) return;
      await expect(page.getByRole('region', { name: 'This year so far' })).toContainText("These totals don't include your Dec 31 payday yet. Your 2026 W-2GU counts every payday in 2026.");
      await noSidewaysScroll(page);
    });
  });
}
