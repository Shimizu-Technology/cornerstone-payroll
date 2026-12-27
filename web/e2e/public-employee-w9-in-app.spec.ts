import { expect, test, type Page, type Route } from '@playwright/test';
import { REVERIFY, context, employeeBaseUrl, json, mockEmployeeApi, signIn, tenantQuery, type EmployeeMock, type EmployeeMockLog } from './employee-fixtures';

// Piece 3b, the W-9 in the employee app: a contractor sees a waiting W-9 on Home and in
// Tax forms, signs it in the app with the tax number on its own step, or gets the paper
// path when signing online is off. At 390px and 1280px, every call mocked with fictional
// people. Set E2E_SCREENSHOT_DIR to save screenshots; set E2E_BEFORE=1 to only take the
// Home and Tax forms ones (for the screens as they were before this change).
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const before = process.env.E2E_BEFORE === '1';

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
test.use({ baseURL: employeeBaseUrl, deviceScaleFactor: 2, timezoneId: 'Pacific/Guam', reducedMotion: 'reduce' });

// A test number the IRS never issues to anyone (area 899 is unassigned, never real).
const NUMBER = '899431010';
const CERTIFICATION = [
  'Under penalties of perjury, I certify that:',
  '1. The number shown on this form is my correct taxpayer identification number (or I am waiting for a number to be issued to me); and',
  '2. I am not subject to backup withholding because (a) I am exempt from backup withholding, or (b) I have not been notified by the Internal Revenue Service (IRS) that I am subject to backup withholding as a result of a failure to report all interest or dividends, or (c) the IRS has notified me that I am no longer subject to backup withholding; and',
  '3. I am a U.S. citizen or other U.S. person (defined below); and',
  '4. The FATCA code(s) entered on this form (if any) indicating that I am exempt from FATCA reporting is correct.',
].join('\n');
const NOTICE = 'When you select Sign Form W-9, you are making the Part II certification above under penalties of perjury.';
const ceremony = { id: 7, certification_text: CERTIFICATION, program_notice: NOTICE, digest: 'a'.repeat(64), status: 'approved' };
const contractor = { ...context, first_name: 'Casey', worker_type: '1099' };
const OPEN_ONLINE = { state: 'open', requested_on: '2026-12-22', can_sign_online: true };
const OPEN_PAPER = { state: 'open', requested_on: '2026-12-22', can_sign_online: false };
const SIGNED = { state: 'signed', signed_on: '2026-12-26' };
const GROUP_ZERO = 'The 4th and 5th digits of a Social Security number are never 00. Check them.';

async function snap(page: Page, name: string, fullPage = false): Promise<void> {
  if (!screenshotDir) return;
  const width = page.viewportSize()?.width ?? 390;
  await page.screenshot({ path: `${screenshotDir}/${before ? 'before' : 'after'}-${width}-${name}.png`, fullPage });
}

async function check(fn: () => Promise<void>): Promise<void> {
  if (!before) await fn();
}

async function noSidewaysScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
}

function record(value: unknown): Record<string, unknown> {
  return value !== null && typeof value === 'object' ? value as Record<string, unknown> : {};
}

/** Like W9Controller in the app: the form only when asked, check_tin with its plain reason, preview and sign behind step-up. */
async function mockW9(page: Page, log: EmployeeMockLog): Promise<void> {
  let signedOn: string | null = null;
  const answer = async (route: Route): Promise<void> => {
    const request = route.request();
    const path = new URL(request.url()).pathname.replace(/^.*\/api\/v1/, '');
    const body: unknown = request.postData() ? JSON.parse(request.postData()!) : null;
    log.requests.push({ method: request.method(), path, headers: request.headers(), body });
    const entries = record(record(body).w9);
    const verified = request.headers().authorization === 'Bearer dev-preview-token-verified';
    if (path === '/employee/w9' && request.method() === 'GET') {
      return json(route, { data: {
        company_name: 'Coral Kitchen', can_sign: true, form_label: 'Form W-9 (Rev. March 2024)',
        official_form_url: 'https://www.irs.gov/pub/irs-pdf/fw9.pdf', ceremony, submissions: [],
      } });
    }
    if (path === '/employee/w9/check_tin') {
      if (String(entries.tin).replace(/\D/g, '').slice(3, 5) === '00') {
        return json(route, { error: GROUP_ZERO, code: 'w9_ssn_group_zero', details: { tin: [GROUP_ZERO] } }, 422);
      }
      return json(route, { data: { ok: true } });
    }
    if (!verified) return json(route, REVERIFY, 403);
    if (path === '/employee/w9/preview') {
      return json(route, { data: {
        canonical_payload: { ...entries, tin: undefined, tin_last4: '1010' }, payload_sha256: 'b'.repeat(64),
        preview_token: 'p'.repeat(43), masked_tin: '***-**-1010', ceremony,
      } });
    }
    if (path === '/employee/w9/sign') {
      signedOn = '2026-12-27';
      return json(route, { data: { submission_id: 1, received_on: '2026-12-27', tin_type: 'ssn', masked_tin: '***-**-1010',
        backup_withholding_item2_struck: false, applied_for: false, status: 'pending', receipt_emailed: true } }, 201);
    }
    return route.fulfill({ status: 404 });
  };
  // Registered after the shared mock, so these answer first. Once signed, the
  // context says so, as ContextController does while the W-9 waits for review.
  await page.route('**/api/v1/employee/context', (route) => (signedOn
    ? json(route, { ...contractor, ...context, w9_request: { state: 'signed', signed_on: signedOn } })
    : route.fallback()));
  await page.route('**/api/v1/employee/w9', answer);
  await page.route('**/api/v1/employee/w9/**', answer);
}

async function open(page: Page, path: string, w9Request: unknown, mock: EmployeeMock = {}): Promise<EmployeeMockLog> {
  await signIn(page);
  await page.clock.setFixedTime(new Date('2026-12-27T09:00:00+10:00'));
  const log = await mockEmployeeApi(page, { taxForms: [], ...mock, context: { ...contractor, ...(w9Request ? { w9_request: w9Request } : {}), ...(mock.context ?? {}) } });
  await mockW9(page, log);
  await page.goto(`${path}${path.includes('?') ? '&' : '?'}${tenantQuery}`);
  return log;
}

function w9Calls(log: EmployeeMockLog): string[] {
  return log.requests.filter((request) => request.path.startsWith('/employee/w9')).map((request) => `${request.method} ${request.path}`);
}

for (const width of [390, 1280]) {
  test.describe(`the W-9 in the employee app at ${width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
    });

    test('Home shows the waiting W-9, who asked and why, with one button, and opens nothing', async ({ page }) => {
      const log = await open(page, '/', OPEN_ONLINE);
      await expect(page.getByRole('heading', { level: 1 })).toBeVisible();
      await check(async () => {
        const card = page.getByRole('region', { name: 'Coral Kitchen asked you for a W-9' });
        await expect(card).toBeVisible();
        await expect(card).toContainText('Form W-9 gives Coral Kitchen your name, address and taxpayer number.');
        await expect(card).toContainText('Asked on Dec 22, 2026.');
        await expect(card.getByRole('link', { name: 'Fill out your W-9' })).toHaveAttribute('href', /\/taxes\/w9/);
        await expect(page.getByText(/W-4|W-2GU/)).toHaveCount(0);
        await noSidewaysScroll(page);
        expect(w9Calls(log)).toEqual([]);
      });
      await snap(page, 'home-w9-open', true);
    });

    test('Tax forms shows the same card above the 1099-NEC list', async ({ page }) => {
      const log = await open(page, '/taxes', OPEN_ONLINE);
      await expect(page.getByRole('heading', { level: 1, name: 'Tax forms' })).toBeVisible();
      await check(async () => {
        await expect(page.getByRole('region', { name: 'Coral Kitchen asked you for a W-9' }).getByRole('link', { name: 'Fill out your W-9' })).toBeVisible();
        await expect(page.getByText(/W-4|W-2GU/)).toHaveCount(0);
        await noSidewaysScroll(page);
        expect(w9Calls(log)).toEqual([]);
      });
      await snap(page, 'taxes-w9-open', true);
    });

    test('with signing online off, the card gives the paper path and no button', async ({ page }) => {
      const log = await open(page, '/taxes', OPEN_PAPER);
      await expect(page.getByRole('heading', { level: 1, name: 'Tax forms' })).toBeVisible();
      await check(async () => {
        const card = page.getByRole('region', { name: 'Coral Kitchen asked you for a W-9' });
        const paper = card.getByTestId('paper-w9');
        await expect(paper).toContainText('Fill out a paper Form W-9 and give it to Rina Calvo');
        await expect(paper.getByRole('link', { name: 'Blank Form W-9 (IRS, PDF)' })).toHaveAttribute('href', 'https://www.irs.gov/pub/irs-pdf/fw9.pdf');
        await expect(card.getByRole('link', { name: 'Fill out your W-9' })).toHaveCount(0);
        await expect(card.getByRole('button')).toHaveCount(0);
        await noSidewaysScroll(page);
        expect(w9Calls(log)).toEqual([]);
      });
      await snap(page, 'taxes-w9-paper', true);
    });

    test('after signing, Home says when and what happens next', async ({ page }) => {
      await open(page, '/', SIGNED);
      await expect(page.getByRole('heading', { level: 1 })).toBeVisible();
      await check(async () => {
        const card = page.getByRole('region', { name: 'Your W-9 for Coral Kitchen' });
        await expect(card).toContainText('Signed on Dec 26, 2026.');
        await expect(card).toContainText("Coral Kitchen checks it next. You don't need to do anything else.");
        await expect(card.getByRole('link')).toHaveCount(0);
      });
      await snap(page, 'home-w9-signed', true);
    });

    test('an employee sees nothing new', async ({ page }) => {
      const log = await open(page, '/', null, { context: { worker_type: 'w2', w9_request: OPEN_ONLINE } });
      await expect(page.getByRole('heading', { level: 1 })).toBeVisible();
      await check(async () => {
        await expect(page.getByText(/W-9/)).toHaveCount(0);
        expect(w9Calls(log)).toEqual([]);
      });
    });

    test('a contractor signs the W-9 by keyboard only, the number checked on its own step', async ({ page }) => {
      test.skip(before, 'The form is new in this change');
      const log = await open(page, '/taxes', OPEN_ONLINE);
      const press = (key: string) => page.keyboard.press(key);
      const typeInto = async (label: string | RegExp, text: string) => {
        await expect(page.getByLabel(label, { exact: typeof label === 'string' })).toBeFocused();
        await page.keyboard.type(text);
      };
      const tabTo = async (target: ReturnType<Page['getByRole']>) => {
        for (let tries = 0; tries < 40; tries += 1) {
          if (await target.evaluate((element) => element === document.activeElement)) return;
          await press('Tab');
        }
        throw new Error('Never reached by Tab');
      };

      await tabTo(page.getByRole('link', { name: 'Fill out your W-9' }));
      await press('Enter');
      await expect(page.getByRole('heading', { level: 1, name: 'Your name and tax classification' })).toBeFocused();
      expect(w9Calls(log)).toEqual(['GET /employee/w9']);
      await expect(page.getByTestId('w9-disregarded-help')).toContainText('a business with one owner, such as a one-owner LLC');
      await expect(page.getByTestId('w9-fatca-help')).toContainText('If this form isn\'t for an account outside the United States, you can leave it blank.');
      await expect(page.getByRole('radio', { checked: true })).toHaveCount(0);
      await noSidewaysScroll(page);
      await snap(page, 'w9-step1-about', true);

      await tabTo(page.getByLabel('Line 1 · Name, as shown on your income tax return'));
      await page.keyboard.type('Casey Fictional');
      await tabTo(page.getByRole('radio', { name: 'Individual/sole proprietor' }));
      await press('Space');
      await tabTo(page.getByRole('button', { name: 'Continue' }));
      await press('Enter');

      await expect(page.getByRole('heading', { level: 1, name: 'Your address' })).toBeFocused();
      await tabTo(page.getByLabel('Line 5 · Street address, with apartment or suite'));
      await page.keyboard.type('123 Example Lane');
      await press('Tab');
      await typeInto('Line 6 · City or town', 'Hagåtña');
      await press('Tab');
      await expect(page.getByLabel('State or territory')).toHaveValue('GU');
      await press('Tab');
      await typeInto('ZIP code', '96910');
      await tabTo(page.getByRole('button', { name: 'Continue' }));
      await press('Enter');

      await expect(page.getByRole('heading', { level: 1, name: 'Your taxpayer number' })).toBeFocused();
      await tabTo(page.getByRole('radio', { name: 'Social Security number (SSN)' }));
      await press('Space');
      await press('Tab');
      const number = page.getByLabel('Social Security number', { exact: true });
      await expect(number).toBeFocused();
      // Drawn as dots without type="password", so no password manager offers a saved password or to save the number.
      await expect(number).toHaveAttribute('type', 'text');
      await expect(number).toHaveAttribute('autocomplete', 'off');
      await expect(page.locator('input[type="password"]')).toHaveCount(0);
      expect(await number.evaluate((element) => getComputedStyle(element).getPropertyValue('-webkit-text-security'))).toBe('disc');
      await page.keyboard.type('899-00-1010');
      await press('Enter');

      // The server's reason beside the field, named for a screen reader, and the cursor back in it.
      await expect(number).toHaveAttribute('aria-invalid', 'true');
      await expect(number).toHaveAccessibleDescription(new RegExp(GROUP_ZERO.replace(/[.]/g, '\\.')));
      await expect(number).toBeFocused();
      await noSidewaysScroll(page);
      // The tab bar sits over a full-page shot, so show the field and its reason in the window instead.
      await page.getByText(GROUP_ZERO).evaluate((element) => element.scrollIntoView({ block: 'center' }));
      await snap(page, 'w9-step3-number-reason');

      await page.keyboard.press(process.platform === 'darwin' ? 'Meta+A' : 'Control+A');
      await page.keyboard.type(NUMBER);
      await press('Enter');

      await expect(page.getByRole('heading', { level: 1, name: 'The statements you sign' })).toBeFocused();
      await expect(page.getByTestId('w9-certification')).toContainText('Under penalties of perjury, I certify that:');
      await tabTo(page.getByRole('radio', { name: "Yes, I'm a U.S. citizen or other U.S. person" }));
      await press('Space');
      await snap(page, 'w9-step4-certify', true);
      await tabTo(page.getByRole('button', { name: 'Confirm it’s you and review' }));
      await press('Enter');
      const confirm = page.getByTestId('dev-preview-step-up').getByRole('button', { name: 'Confirm' });
      await expect(confirm).toBeVisible();
      await confirm.focus();
      await press('Enter');

      await expect(page.getByRole('heading', { level: 1, name: 'Check and sign your W-9' })).toBeFocused();
      await expect(page.getByTestId('w9-review')).toContainText('***-**-1010');
      await expect(page.getByText(NOTICE)).toBeVisible();
      await noSidewaysScroll(page);
      await snap(page, 'w9-step5-sign', true);
      await tabTo(page.getByLabel('Type your full legal name to sign'));
      await page.keyboard.type('Casey Fictional');
      await press('Enter');

      await expect(page.getByRole('heading', { level: 1, name: 'W-9 signed' })).toBeFocused();
      await expect(page.getByTestId('w9-receipt')).toContainText('Signed on Dec 27, 2026.');
      await snap(page, 'w9-done', true);

      // The number went only in the bodies of the three checks (preview twice: before and after
      // confirming it's you), never a URL, the page or the browser's storage.
      const withNumber = log.requests.filter((request) => JSON.stringify(request.body ?? '').includes(NUMBER)).map((request) => request.path);
      expect([...new Set(withNumber)]).toEqual(['/employee/w9/check_tin', '/employee/w9/preview', '/employee/w9/sign']);
      expect(log.requests.every((request) => !request.path.includes('899'))).toBe(true);
      expect(page.url()).not.toContain('899');
      await expect(page.locator('body')).not.toContainText(NUMBER);
      expect(await page.evaluate(() => JSON.stringify({ ...localStorage }) + JSON.stringify({ ...sessionStorage }))).not.toContain('1010');

      // Back on Tax forms, the card says it was signed.
      await page.getByRole('link', { name: 'Back to Tax forms' }).focus();
      await press('Enter');
      await expect(page.getByRole('region', { name: 'Your W-9 for Coral Kitchen' })).toContainText('Signed on Dec 27, 2026.');
      await snap(page, 'taxes-w9-signed', true);
    });
  });
}
