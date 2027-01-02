import { expect, test, type Page } from '@playwright/test';
import { context, employeeBaseUrl, json, mockEmployeeApi, signIn, tenantQuery } from './employee-fixtures';

// What the third round of testers still got stuck on in the worker app, at 390
// and 1280 px: this year's total on the Pay list, a message that says which
// payment it's about, and the W-9's name, number and words. Every call mocked,
// fictional people only.
//
// Set CAPTURE_EVIDENCE=1 to write screenshots to evidence/round3-easier/
// (CAPTURE_PREFIX=before- against main's screens only takes the pictures).
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../evidence/round3-easier';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const after = PREFIX !== 'before-';

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
test.use({ baseURL: employeeBaseUrl, timezoneId: 'Pacific/Guam', reducedMotion: 'reduce' });

// 900-70-… is in the ITIN range: no Social Security number starts with 9.
const ITIN = '900701234';
const LOOKS_LIKE_ITIN = 'This looks like an ITIN. A Social Security number never starts with 9.';
const ceremony = { id: 7, certification_text: 'Under penalties of perjury, I certify that:', program_notice: 'Notice.', digest: 'a'.repeat(64), status: 'approved' };
const stub = {
  id: 701, pay_period: { start_date: '2026-11-01', end_date: '2026-11-14', pay_date: '2026-11-20', run_purpose: 'regular' }, check_date: '2026-11-20',
  gross_pay: '500.00', net_pay: '500.00', total_hours: null, payment: { method: 'direct_deposit', status: 'issued', issued_on: '2026-11-20', check_number_last4: null }, pdf_available: true,
};

async function shot(page: Page, name: string, fullPage = false): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${page.viewportSize()?.width}-${name}.png`, fullPage });
}
async function noSidewaysScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
}

async function asContractor(page: Page, ytd: { gross: string | null; net: string | null } = { gross: '6000.00', net: '6000.00' }): Promise<void> {
  await signIn(page);
  await page.clock.setFixedTime(new Date('2026-12-27T09:00:00+10:00'));
  await mockEmployeeApi(page, {
    context: { ...context, first_name: 'Casey', worker_type: '1099', w9_request: { state: 'open', requested_on: '2026-12-22', can_sign_online: true } },
    statements: () => [stub], taxForms: [],
  });
  await page.route('**/api/v1/employee/statements/701', route => json(route, {
    ...stub, earnings: [{ label: 'Contract Fee', hours: null, rate: '500.00', pay_basis: 'contractor', amount: '500.00', ytd: '6000.00', kind: 'regular' }],
    taxes: [], deductions: [], other_pay: [], ytd, earlier_versions: [],
  }));
  await page.route('**/api/v1/employee/w9', route => json(route, { data: {
    company_name: 'Coral Kitchen', name_on_record: 'Casey Fictional', can_sign: true, form_label: 'Form W-9 (Rev. March 2024)',
    official_form_url: 'https://www.irs.gov/pub/irs-pdf/fw9.pdf', ceremony, submissions: [],
  } }));
  // Like W9TinCheck: a number starting with 9 is never taken as a Social Security number.
  await page.route('**/api/v1/employee/w9/check_tin', route => {
    const { w9 } = route.request().postDataJSON() as { w9: { tin: string; tin_type: string } };
    return w9.tin_type === 'ssn' && w9.tin.startsWith('9')
      ? json(route, { error: LOOKS_LIKE_ITIN, code: 'w9_ssn_area_nine', details: { tin: [LOOKS_LIKE_ITIN] } }, 422)
      : json(route, { data: { ok: true } });
  });
}

for (const width of [390, 1280]) {
  test.describe(`what round 3 testers got stuck on in the worker app, at ${width}px`, () => {
    test.use({ viewport: { width, height: width === 390 ? 844 : 800 } });

    test('the Pay list says what was paid this year, hidden until Show amounts', async ({ page }) => {
      await asContractor(page);
      await page.goto(`/pay?year=2026&${tenantQuery}`);
      await expect(page.getByRole('list', { name: 'Paychecks' })).toBeVisible();
      if (after) {
        const paid = page.getByTestId('paid-to-you');
        await expect(paid).toContainText('Paid to you in 2026:');
        await expect(paid).not.toContainText('6,000');
      }
      await page.getByRole('button', { name: 'Show amounts' }).first().click();
      if (after) await expect(page.getByTestId('paid-to-you')).toContainText('$6,000.00');
      await noSidewaysScroll(page);
      await shot(page, 'worker-pay-list');
    });

    test('the Pay list says nothing when the stub has no year total', async ({ page }) => {
      test.skip(!after, 'New on this branch');
      await asContractor(page, { gross: null, net: null });
      await page.goto(`/pay?year=2026&${tenantQuery}`);
      await expect(page.getByRole('list', { name: 'Paychecks' })).toBeVisible();
      await page.waitForLoadState('networkidle');
      await expect(page.getByTestId('paid-to-you')).toHaveCount(0);
    });

    test('Something looks wrong? starts the text and email with which payment it is', async ({ page }) => {
      await asContractor(page);
      await page.goto(`/pay/701?${tenantQuery}`);
      const section = page.getByTestId('stub-something-wrong');
      await section.scrollIntoViewIfNeeded();
      if (after) {
        const email = decodeURIComponent((await section.getByRole('link', { name: /^Email/ }).first().getAttribute('href'))!);
        expect(email).toContain('something looks wrong with my payment dated Nov 20, 2026');
        expect(email).not.toContain('$');
        await expect(section).toContainText('A text or email starts with which payment it is.');
      }
      await noSidewaysScroll(page);
      await shot(page, 'worker-something-wrong');
    });

    test('the W-9 starts with their name, explains its words, and turns a 9-number into an ITIN in one tap', async ({ page }) => {
      await asContractor(page);
      await page.goto(`/taxes/w9?${tenantQuery}`);
      const name = page.getByRole('textbox', { name: /Line 1 · Name/ });
      await expect(name).toBeVisible();
      if (after) await expect(name).toHaveValue('Casey Fictional');
      await shot(page, 'w9-name', true);
      await name.fill(after ? 'Cas' : 'Casey Fictional');
      await page.getByRole('radio', { name: /^Individual/ }).check();
      await page.getByRole('button', { name: 'Continue' }).click();
      if (after) {
        await expect(page.getByTestId('w9-name-question')).toContainText('Is this your full legal name?');
        await shot(page, 'w9-name-question');
        await page.getByRole('button', { name: 'Continue' }).click();
      }
      await page.getByRole('textbox', { name: /Line 5 · Street address/ }).fill('100 Marine Corps Dr');
      await page.getByRole('textbox', { name: /Line 6 · City or town/ }).fill('Hagatna');
      await page.getByRole('textbox', { name: /ZIP code/ }).fill('96910');
      await page.getByRole('button', { name: 'Continue' }).click();

      await page.getByRole('radio', { name: 'Social Security number (SSN)' }).check();
      await page.getByLabel('Social Security number', { exact: true }).fill(ITIN);
      await page.getByRole('button', { name: 'Continue' }).click();
      await expect(page.getByText(LOOKS_LIKE_ITIN)).toBeVisible();
      await noSidewaysScroll(page);
      await shot(page, 'w9-looks-like-itin');
      if (!after) return;
      await page.getByRole('button', { name: "It's an ITIN. Keep my number." }).click();
      await expect(page.locator('#w9-tin')).toHaveValue(/^900-?70-?1234$/);
      await expect(page.getByRole('radio', { name: /ITIN/ })).toBeChecked();
      await page.getByRole('button', { name: 'Continue' }).click();
      await expect(page.getByRole('heading', { level: 1, name: 'The statements you sign' })).toBeVisible();
      await expect(page.getByTestId('w9-backup-help')).toContainText('24%');
      await shot(page, 'w9-statements', true);
    });
  });
}
