import { readFileSync } from 'node:fs';
import { expect, test, type Page, type Route } from '@playwright/test';
import { branding, context, employeeBaseUrl, json, mockEmployeeApi, signIn, tenantQuery, type EmployeeMock } from './employee-fixtures';

// Piece 4b of the wave 6 retest, employee app, at 390 and 1280 px with every
// call mocked and made-up people: the paper-or-paperless choice from Pay and
// Tax forms, "See what your W-4 says now", and Help for a new phone or a
// forgotten password (also before sign-in). Set E2E_SCREENSHOT_DIR to save
// screenshots; set E2E_BEFORE=1 to only take them (for main's screens).
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const before = process.env.E2E_BEFORE === '1';
const TODAY_AND_LATER = 'Today, choosing only saves your answer, and paper copies still come. When paperless delivery starts, saying yes means you get yours only in this app.';

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
test.use({ baseURL: employeeBaseUrl, timezoneId: 'Pacific/Guam', reducedMotion: 'reduce' });

async function snap(page: Page, name: string, fullPage = false): Promise<void> {
  if (!screenshotDir) return;
  const width = page.viewportSize()?.width ?? 390;
  await page.screenshot({ path: `${screenshotDir}/${before ? 'before' : 'after'}-${width}-${name}.png`, fullPage });
}

/** The phone's tab bar is fixed, so a whole-page picture puts it mid-page: show the page's end instead. */
async function snapEnd(page: Page, name: string): Promise<void> {
  if ((page.viewportSize()?.width ?? 390) >= 1024) return snap(page, name, true);
  await page.evaluate(() => {
    const main = document.getElementById('emp-main');
    window.scrollTo(0, document.documentElement.scrollHeight);
    main?.scrollTo(0, main.scrollHeight);
  });
  await snap(page, name);
}

async function check(fn: () => Promise<void>): Promise<void> {
  if (!before) await fn();
}

/** One row of GET /employee/delivery_consents (contracts.ts), before paperless delivery starts. */
function consent(kind: 'pay_statements' | 'w2gu', answer: 'not_answered' | 'keep_paper'): Record<string, unknown> {
  return {
    kind,
    status: 'not_consented',
    answer,
    active_consent: null,
    last_withdrawn_at: null,
    disclosure: {
      version: '2026-11-25-draft-1',
      title: kind === 'w2gu' ? 'Electronic Form W-2GU Delivery Consent' : 'Electronic Pay Statement Delivery Consent',
      text: 'Purpose and scope\nCovers electronic delivery.\n\nRight to withdraw consent\nWithdraw anytime in one tap.',
      digest: (kind === 'w2gu' ? 'b' : 'a').repeat(64),
      published_at: '2026-11-25T00:00:00Z',
      draft_marker: false,
    },
    requires_access_proof: kind === 'w2gu',
    email_notice_locked_on: false,
    paper_continues: true,
    electronic_only_ready: false,
  };
}

async function open(page: Page, path: string, answer: 'not_answered' | 'keep_paper', mock: EmployeeMock = {}): Promise<void> {
  await signIn(page);
  await page.clock.setFixedTime(new Date('2026-12-27T09:00:00+10:00'));
  await mockEmployeeApi(page, {
    taxForms: [],
    ...mock,
    context: { ...context, features: { ...context.features, delivery_consent: true, withholding: true } },
  });
  await page.route('**/api/v1/employee/delivery_consents**', (route: Route) => json(route, {
    paper_delivery_continues: true,
    consents: [consent('pay_statements', answer), consent('w2gu', answer)],
  }));
  await page.goto(`${path}${path.includes('?') ? '&' : '?'}${tenantQuery}`);
}

async function noSidewaysScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
}

for (const width of [390, 1280]) {
  test.describe(`employee retest fixes (4b) at ${width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
    });

    test('Pay leads to the paper-or-paperless choice, by keyboard too', async ({ page }) => {
      await open(page, '/pay', 'not_answered');
      await expect(page.getByRole('heading', { level: 1, name: 'Pay' })).toBeVisible();
      await page.waitForLoadState('networkidle');
      await snapEnd(page, 'pay-paperless');
      await check(async () => {
        const line = page.getByTestId('pay-stub-delivery');
        await expect(line).toContainText(TODAY_AND_LATER);
        await noSidewaysScroll(page);
        // No heading level is skipped, on the phone's one-card list too.
        const levels = await page.locator('main').evaluate((main) => Array.from(main.querySelectorAll('h1, h2, h3, h4'), (heading) => Number(heading.tagName[1])));
        levels.forEach((level, index) => { if (index > 0) expect(level - levels[index - 1]).toBeLessThanOrEqual(1); });
        await line.getByRole('link', { name: 'Choose paper or paperless' }).focus();
        await page.keyboard.press('Enter');
        await expect(page).toHaveURL(/\/go-paperless/);
        await expect(page.getByRole('heading', { level: 1 })).toBeFocused();
      });
    });

    test('Tax forms show the answer, a way to change it, and the W-4 as it is now', async ({ page }) => {
      await open(page, '/taxes', 'keep_paper');
      await expect(page.getByRole('heading', { level: 1, name: 'Tax forms' })).toBeVisible();
      await page.waitForLoadState('networkidle');
      await snap(page, 'tax-forms-w4');
      await snapEnd(page, 'tax-forms-paperless');
      await check(async () => {
        await expect(page.getByRole('link', { name: 'See what your W-4 says now' })).toBeVisible();
        const line = page.getByTestId('pay-stub-delivery');
        await expect(line).toContainText('You chose paper.');
        await noSidewaysScroll(page);
        await line.getByRole('link', { name: 'Change how you get pay stubs' }).click();
        await expect(page).toHaveURL(/\/my-info.*#delivery-pay_statements$/);
        const card = page.locator('#delivery-pay_statements');
        await expect(card).toBeFocused();
        // The answers were already loaded, so the card is there at once: the page's own scroll reset must not undo the jump.
        await page.waitForTimeout(300);
        await expect(card).toBeInViewport();
        expect((await card.boundingBox())!.y).toBeGreaterThanOrEqual(0);
      });
    });

    test('the pay stub card is at the top once the cards above it load, until the person scrolls', async ({ page }) => {
      await open(page, '/taxes', 'keep_paper');
      const line = page.getByTestId('pay-stub-delivery');
      await expect(line).toContainText('You chose paper.');
      const aboveLoads = Promise.withResolvers<void>();
      await page.route(/\/api\/v1\/employee\/(profile|job)(\?|$)/, async (route: Route) => {
        await aboveLoads.promise;
        await route.fallback();
      });
      await line.getByRole('link', { name: 'Change how you get pay stubs' }).click();
      const card = page.locator('#delivery-pay_statements');
      await expect(card).toBeFocused();
      const top = async (): Promise<number> => Math.round((await card.boundingBox())!.y);
      aboveLoads.resolve();
      await expect(page.getByRole('region', { name: 'Contact details' })).toBeAttached();
      await expect(page.getByText('Loading your job')).toHaveCount(0);
      await page.waitForTimeout(300);
      const settled = await top();
      expect(settled).toBeGreaterThanOrEqual(0);
      expect(settled).toBeLessThanOrEqual(120);
      // Scrolling away is the person's choice: nothing pulls them back.
      await page.mouse.move(200, 400);
      await page.mouse.wheel(0, -300);
      await expect.poll(top).toBeGreaterThan(settled + 50);
      await page.waitForTimeout(300);
      expect(await top()).toBeGreaterThan(settled + 50);
    });

    test('a link straight to My info\'s pay stub card still lands there when the answers load slowly', async ({ page }) => {
      await open(page, '/pay', 'keep_paper');
      await expect(page.getByRole('heading', { level: 1 })).toBeVisible();
      await page.unroute('**/api/v1/employee/delivery_consents**');
      await page.route('**/api/v1/employee/delivery_consents**', async (route: Route) => {
        await new Promise((resolve) => setTimeout(resolve, 800));
        await json(route, { paper_delivery_continues: true, consents: [consent('pay_statements', 'keep_paper'), consent('w2gu', 'keep_paper')] });
      });
      await page.goto(`/my-info?${tenantQuery}#delivery-pay_statements`);
      await check(async () => {
        const card = page.locator('#delivery-pay_statements');
        await expect(card).toBeFocused();
        await expect(card).toBeInViewport();
      });
    });

    test('Tax forms: "See what your W-4 says now" opens the W-4 page, "Change your W-4" opens the form', async ({ page }) => {
      const formText: unknown = JSON.parse(readFileSync(new URL('../../api/lib/assets/irs_form_w4_2026_text.json', import.meta.url), 'utf8'));
      await signIn(page);
      await page.clock.setFixedTime(new Date('2026-12-27T09:00:00+10:00'));
      await mockEmployeeApi(page, { taxForms: [], context: { ...context, features: { ...context.features, withholding: true, w4_drafts: true } } });
      await page.route('**/api/v1/employee/w4**', (route) => {
        const path = new URL(route.request().url()).pathname.split('/employee/').pop();
        if (path === 'w4/draft') return json(route, {
          draft: null, ssn_on_file: true, legal_name: 'Tala Mendiola Reyes',
          suggested_entries: { first_name: 'Tala', middle_initial: 'M', last_name: 'Reyes', address_line1: '100 Example Rd', city: 'Tamuning', state: 'GU', zip: '96913' },
          editions: [{ year: 2026, source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf', text: formText }],
        });
        return json(route, { can_sign: true, signing_open: true, has_draft: false, paper_copies: true, signatures: [], election: { filing_status: 'single', effective_on: '2026-10-11', default_withholding: true, nonresident_alien: false } });
      });
      await page.goto(`/taxes?${tenantQuery}`);
      await expect(page.getByRole('heading', { level: 1, name: 'Tax forms' })).toBeVisible();
      await snap(page, 'tax-forms-w4-signing-on');
      await check(async () => {
        await page.getByRole('link', { name: 'See what your W-4 says now' }).click();
        await expect(page).toHaveURL(/\/taxes\/withholding(\?|$)/);
        await page.goBack();
        await page.getByRole('link', { name: 'Change your W-4' }).click();
        await expect(page).toHaveURL(/\/taxes\/withholding\/form/);
        await expect(page.getByRole('heading', { level: 1, name: /Personal information/ })).toBeVisible();
      });
    });

    test('Help says what to do with a new phone or a forgotten password', async ({ page }) => {
      await open(page, '/help', 'keep_paper', { branding: { ...branding, phone_sign_in: true } });
      await expect(page.getByRole('heading', { level: 1, name: 'Help' })).toBeVisible();
      await check(async () => {
        const newPhone = page.getByText('I got a new phone', { exact: true });
        await newPhone.focus();
        await page.keyboard.press('Enter');
        const answer = page.locator('[data-question="new-phone"]');
        await expect(answer).toContainText('then set up two-step sign-in again under My info, Sign-in & security');
        await expect(answer).toContainText('If you sign in with your phone number and it changed: backup codes don’t work there.');
        await page.getByText('I forgot my password', { exact: true }).click();
        await expect(page.getByText('there’s no reset by text, to keep your pay safe.', { exact: false })).toBeVisible();
        await noSidewaysScroll(page);
      });
      // Main's Help has no such question: show its list of questions instead.
      await page.locator(before ? '.emp-faq' : '[data-question="new-phone"]').scrollIntoViewIfNeeded();
      await snap(page, 'help-new-phone');
    });

    test('"Can\'t sign in?" before sign-in covers phone sign-in and backup codes', async ({ page }) => {
      await mockEmployeeApi(page, { branding: { ...branding, phone_sign_in: true } });
      await page.goto(`/sign-in?${tenantQuery}`);
      await page.getByText("Can't sign in?").click();
      await check(async () => {
        await expect(page.getByText("If you sign in with your phone number: there's no password reset by text, and backup codes don't work there. Ask your manager at Coral Kitchen for a new sign-up code.")).toBeVisible();
        await expect(page.getByText('Sign in with your email and lost the phone your two-step codes go to? Use one of your backup codes.')).toBeVisible();
      });
      await snap(page, 'cant-sign-in', true);
    });
  });
}
