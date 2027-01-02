import { readFileSync } from 'node:fs';
import { expect, test, type Page } from '@playwright/test';
import { context, employeeBaseUrl, json, mockEmployeeApi, profile, signIn, tenantQuery, type EmployeeMock } from './employee-fixtures';

// Worker help (round 1, H1-I4, M1): "Something looks wrong?" on every pay stub and under the
// phone PDF, contacts printed beside their buttons, Help answers that follow what the company has
// on, when the W-2GU and 1099-NEC come, the W-4 change and paper paths, and who asked for a waiting
// change. At 390px and 1280px, every call mocked with fictional data. Set E2E_SCREENSHOT_DIR to save
// screenshots; set E2E_BEFORE=1 to only take them (for the screens as they were before this change).
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const before = process.env.E2E_BEFORE === '1';

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
test.use({ baseURL: employeeBaseUrl, deviceScaleFactor: 2, timezoneId: 'Pacific/Guam', reducedMotion: 'reduce' });

const DUE = { tax_year: 2026, due_on: '2027-02-01' };
const allOn = { ...context.features, withholding: true, w4_drafts: true, phone_clock: true, leave_requests: true };
const formText: unknown = JSON.parse(readFileSync(new URL('../../api/lib/assets/irs_form_w4_2026_text.json', import.meta.url), 'utf8'));
const fewOn = { stubs: true, tax_forms: false, profile_requests: false, delivery_consent: false, withholding: true };

async function snap(page: Page, name: string, fullPage = false): Promise<void> {
  if (!screenshotDir) return;
  const width = page.viewportSize()?.width ?? 390;
  await page.screenshot({ path: `${screenshotDir}/${before ? 'before' : 'after'}-${width}-${name}.png`, fullPage });
}

async function check(fn: () => Promise<void>): Promise<void> {
  if (!before) await fn();
}

async function open(page: Page, path: string, mock: EmployeeMock = {}, more?: () => Promise<void>): Promise<void> {
  await signIn(page);
  await page.clock.setFixedTime(new Date('2026-12-27T09:00:00+10:00'));
  await mockEmployeeApi(page, { ...mock, context: { ...context, tax_forms_due: DUE, ...(mock.context ?? {}) } });
  await more?.();
  await page.goto(`${path}${path.includes('?') ? '&' : '?'}${tenantQuery}`);
}

async function noSidewaysScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
}

for (const width of [390, 1280]) {
  test.describe(`worker help at ${width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
    });

    test('a pay stub ends with who to tell, printed and linked', async ({ page }) => {
      await open(page, '/pay/906');
      const stub = page.getByRole('article');
      await expect(stub.getByText('Take-home pay', { exact: false }).first()).toBeVisible();
      const section = page.getByTestId('stub-something-wrong');
      await check(async () => {
        await section.scrollIntoViewIfNeeded();
        await expect(section.getByRole('heading', { name: 'Something looks wrong?' })).toBeVisible();
        await expect(section.getByText('Have these ready: the payday (Nov 20, 2026), and what looks wrong')).toBeVisible();
        await expect(section.getByText('Rina Calvo')).toBeVisible();
        await expect(section.getByText('(671) 555-0110')).toBeVisible();
        await expect(section.getByText('rina@example.com')).toBeVisible();
        const call = section.getByRole('link', { name: /^Call Rina Calvo/ });
        await expect(call).toHaveAttribute('href', 'tel:6715550110');
        await expect(section.getByRole('link', { name: /^Email Rina Calvo/ })).toHaveAttribute('href', /^mailto:rina@example\.com\?subject=Question%20about%20my%20Nov%2020/);
        await page.context().grantPermissions(['clipboard-read', 'clipboard-write']);
        const copy = section.getByRole('button', { name: 'Copy number for Rina Calvo' });
        await call.focus();
        await page.keyboard.press('Tab');
        await expect(copy).toBeFocused();
        await copy.press('Enter');
        await expect(section.getByText('Number copied.')).toBeVisible();
        expect(await page.evaluate(() => navigator.clipboard.readText())).toBe('(671) 555-0110');
        await noSidewaysScroll(page);
      });
      await snap(page, 'stub-something-wrong', true);
    });

    test('with no Help contact, the stub uses Help\'s fallback and the main line', async ({ page }) => {
      await open(page, '/pay/906', { helpContacts: [] });
      const section = page.getByTestId('stub-something-wrong');
      await check(async () => {
        await section.scrollIntoViewIfNeeded();
        await expect(section.getByText('Ask your manager at Coral Kitchen.')).toBeVisible();
        await expect(section.getByText("Coral Kitchen's main line: (671) 555-0100")).toBeVisible();
        await expect(section).not.toContainText('Cornerstone');
      });
    });

    test('Help prints each number and email beside its buttons', async ({ page }) => {
      await open(page, '/help');
      await expect(page.getByRole('heading', { level: 1, name: 'Help' })).toBeVisible();
      await check(async () => {
        await expect(page.getByTestId('contact-phone').first()).toHaveText('(671) 555-0110');
        await expect(page.getByTestId('contact-email').first()).toHaveText('rina@example.com');
        await expect(page.getByTestId('contact-phone').nth(1)).toHaveText('(671) 555-0111');
        const call = page.getByRole('link', { name: /^Call Rina Calvo/ });
        await call.focus();
        await page.keyboard.press('Tab');
        await expect(page.getByRole('button', { name: 'Copy number for Rina Calvo' })).toBeFocused();
        await noSidewaysScroll(page);
      });
      await snap(page, 'help');
    });

    test('Help answers follow what the company has off', async ({ page }) => {
      await open(page, '/help', { helpContacts: [], context: { features: fewOn } });
      await expect(page.getByRole('heading', { level: 1, name: 'Help' })).toBeVisible();
      await check(async () => {
        await page.getByText('My address or phone number changed').click();
        await expect(page.getByText("Tell your manager at Coral Kitchen. Your contact details can't be changed in this app.")).toBeVisible();
        await page.getByText('How do I change the tax taken from my pay?').click();
        await expect(page.getByRole('link', { name: 'blank form from the IRS' })).toHaveAttribute('href', 'https://www.irs.gov/pub/irs-pdf/fw4.pdf');
        await page.getByText('When do I get my W-2GU?').click();
        await expect(page.getByText(/Your 2026 W-2GU is due to you by Mon, Feb 1, 2027\./)).toBeVisible();
        await expect(page.getByText('How do I ask for time off?')).toBeVisible();
        await page.getByText('How do I ask for time off?').click();
        await expect(page.getByRole('link', { name: 'Time off' })).toHaveCount(0);
        await expect(page.getByText("Coral Kitchen's main line: (671) 555-0100")).toBeVisible();
      });
      await snap(page, 'help-switches-off', true);
    });

    test('Tax forms say when the W-2GU comes, and how to change the W-4 with signing off', async ({ page }) => {
      await open(page, '/taxes', { taxForms: [], context: { features: { ...context.features, withholding: true } } });
      await expect(page.getByRole('heading', { level: 1, name: 'Tax forms' })).toBeVisible();
      await check(async () => {
        await expect(page.getByTestId('tax-form-due-w2gu')).toHaveText(/Your 2026 W-2GU is due to you by Mon, Feb 1, 2027\. Jan 31 is a Sunday this time/);
        await expect(page.getByTestId('w2-paper-line')).toContainText('Your paper copy is mailed to your home address.');
        await expect(page.getByRole('link', { name: 'See what your W-4 says now' })).toBeVisible();
        await expect(page.getByRole('link', { name: 'View withholding and W-4 copies' })).toHaveCount(0);
        await expect(page.getByTestId('paper-w4')).toContainText('give it to Rina Calvo (General manager)');
        await noSidewaysScroll(page);
      });
      await snap(page, 'tax-forms-signing-off', true);
    });

    test('a returning worker still sees when this year\'s W-2GU comes, above last year\'s', async ({ page }) => {
      await open(page, '/taxes', {
        taxForms: [{ id: '9', tax_year: 2025, kind: 'w2gu', status: 'posted', corrected: false, posted_at: '2026-01-20T00:00:00Z', pdf_available: true, available_through: '2027-10-15' }],
        context: { features: { ...context.features, tax_forms: true, profile_requests: false } },
      });
      await expect(page.getByRole('heading', { name: '2025 W-2GU' })).toBeVisible();
      await check(async () => {
        await expect(page.getByRole('heading', { name: '2026 W-2GU', exact: true })).toBeVisible();
        await expect(page.getByTestId('tax-form-due-w2gu')).toHaveText(/Your 2026 W-2GU is due to you by Mon, Feb 1, 2027\./);
        await expect(page.getByRole('link', { name: 'Check your address' })).toHaveCount(0);
        await expect(page.getByTestId('w2-paper-line').first()).toContainText('If you moved, tell Rina Calvo (General manager).');
        await noSidewaysScroll(page);
      });
      await snap(page, 'tax-forms-returning-worker', true);
    });

    test('Tax forms lead to changing the W-4 when online signing is on', async ({ page }) => {
      await open(page, '/taxes', { taxForms: [], context: { features: allOn } });
      await expect(page.getByRole('heading', { level: 1, name: 'Tax forms' })).toBeVisible();
      await check(async () => {
        await expect(page.getByRole('link', { name: 'Change your W-4' })).toBeVisible();
        await expect(page.getByRole('link', { name: 'See what your W-4 says now' })).toBeVisible();
        await expect(page.getByTestId('paper-w4')).toHaveCount(0);
      });
      await snap(page, 'tax-forms-signing-on');
    });

    test('a contractor reads about the 1099-NEC only', async ({ page }) => {
      await open(page, '/taxes', { taxForms: [], context: { worker_type: '1099' } });
      await expect(page.getByRole('heading', { level: 1, name: 'Tax forms' })).toBeVisible();
      await check(async () => {
        await expect(page.getByTestId('tax-form-due-form_1099_nec')).toContainText('Your 2026 1099-NEC is due to you by Mon, Feb 1, 2027.');
        await expect(page.locator('main')).not.toContainText(/W-2GU|W-4|your manager/i);
      });
      await snap(page, 'contractor-tax-forms');
    });

    test('My info says who asked for a waiting change, and when', async ({ page }) => {
      await open(page, '/my-info', {
        profile: { ...profile, other_request_pending: true, other_request: { from: 'manager', address: true, sent_at: '2026-12-28T09:15:00+10:00' } },
      });
      const card = page.locator('section, div').filter({ has: page.getByRole('heading', { name: 'Home address' }) }).last();
      await card.scrollIntoViewIfNeeded();
      await check(async () => {
        await expect(page.getByTestId('other-request-note')).toHaveText(
          "A manager at Coral Kitchen asked for a change to your address on Dec 28, 2026. It's waiting for review. You can request a new address after it's decided.",
        );
      });
      await snap(page, 'my-info-waiting-change');
    });

    test('My info with contact updates off says who to tell', async ({ page }) => {
      await open(page, '/my-info', { context: { features: fewOn } });
      await expect(page.getByRole('heading', { level: 1, name: 'My info' })).toBeVisible();
      await check(async () => {
        await expect(page.getByText(/If any of them change, tell Rina Calvo \(General manager\)\./)).toBeVisible();
        await expect(page.getByText('Your contact details will show here')).toHaveCount(0);
      });
      await snap(page, 'my-info-updates-off', true);
    });

    test('W-4 page 1 says why the number is asked and explains the tax words', async ({ page }) => {
      await open(page, '/taxes/withholding/form', { context: { features: allOn } }, () => page.route('**/api/v1/employee/w4**', async (route) => {
        const path = new URL(route.request().url()).pathname.split('/employee/').pop();
        if (path === 'w4/draft') return json(route, {
          draft: null, ssn_on_file: true, legal_name: 'Tala Mendiola Reyes',
          suggested_entries: { first_name: 'Tala', middle_initial: 'M', last_name: 'Reyes', address_line1: '100 Example Rd', city: 'Tamuning', state: 'GU', zip: '96913' },
          editions: [{ year: 2026, source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf', text: formText }],
        });
        return json(route, { can_sign: true, has_draft: false, paper_copies: true, signatures: [], election: { filing_status: 'single', effective_on: '2026-10-11', default_withholding: true, nonresident_alien: false } });
      }));
      await expect(page.getByRole('heading', { level: 1, name: /Personal information/ })).toBeVisible();
      await page.getByText('Are you a nonresident alien for tax purposes?').scrollIntoViewIfNeeded();
      await check(async () => {
        await expect(page.getByText(/Why we ask: Form W-4 needs it/)).toBeVisible();
        await expect(page.getByTestId('w4-nra-help')).toContainText('Answer No if you’re a U.S. citizen or have a green card.');
        await expect(page.getByRole('link', { name: 'Form 8233' })).toHaveAttribute('href', 'https://www.irs.gov/pub/irs-pdf/f8233.pdf');
        await noSidewaysScroll(page);
      });
      await snap(page, 'w4-page1');
    });
  });
}
