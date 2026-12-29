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

function consent(kind: 'pay_statements' | 'w2gu', answer: 'not_answered' | 'keep_paper') {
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

    test('Help says what to do with a new phone or a forgotten password', async ({ page }) => {
      await open(page, '/help', 'keep_paper', { branding: { ...branding, phone_sign_in: true } });
      await expect(page.getByRole('heading', { level: 1, name: 'Help' })).toBeVisible();
      await check(async () => {
        const newPhone = page.getByText('I got a new phone', { exact: true });
        await newPhone.focus();
        await page.keyboard.press('Enter');
        await expect(page.getByText('Codes from an app on your old phone, or a new number?')).toBeVisible();
        await page.getByText('I forgot my password', { exact: true }).click();
        await expect(page.getByText('There’s no reset by text, to keep your pay safe.', { exact: false })).toBeVisible();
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
        await expect(page.getByText("There's no password reset by text. Ask your manager at Coral Kitchen for a new sign-up code.", { exact: false })).toBeVisible();
        await expect(page.getByText('Lost the phone your two-step codes go to? Sign in with one of your backup codes.')).toBeVisible();
      });
      await snap(page, 'cant-sign-in', true);
    });
  });
}
