import { readFileSync } from 'node:fs';
import { expect, test, type Page } from '@playwright/test';
import { context, employeeBaseUrl, json, mockEmployeeApi, profile, signIn, statements2026, tenantQuery } from './employee-fixtures';

// Answers where people look for them (round 2: H3, AE2, AD2, M3) at 390px and 1280px: the next
// payday on Pay, "What you asked for" on Home and My info, the W-4 while a new address waits,
// Step 2 for a spouse who doesn't work, and paperless in My info. Every call is mocked with
// fictional data. Set E2E_SCREENSHOT_DIR to save screenshots; set E2E_BEFORE=1 to only take them
// (for the same screens as they were on main).
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const before = process.env.E2E_BEFORE === '1';
const formText: unknown = JSON.parse(readFileSync(new URL('../../api/lib/assets/irs_form_w4_2027_text.json', import.meta.url), 'utf8'));

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
test.use({ baseURL: employeeBaseUrl, timezoneId: 'Pacific/Guam', reducedMotion: 'reduce' });

async function snap(page: Page, name: string): Promise<void> {
  if (!screenshotDir) return;
  await page.screenshot({ path: `${screenshotDir}/${before ? 'before' : 'after'}-${page.viewportSize()?.width}-${name}.png` });
}

/** Skipped when only taking "before" screenshots. */
async function check(fn: () => Promise<void>): Promise<void> {
  if (!before) await fn();
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
}

const change = (id: string, day: string, request: Record<string, unknown>) => ({
  shift_id: id, can_withdraw: false, can_request_change: false, withdraw_blocked_reason: null, change_blocked_reason: null,
  effective: { clocked_in_at: `${day}T08:00:00+10:00`, clocked_out_at: `${day}T12:00:00+10:00`, unpaid_break_seconds: 0 },
  change_request: {
    id: `9${id}`, shift_id: id, kind: 'change', reason: 'Started later', requested_unpaid_break_seconds: null,
    requested_clocked_in_at: `${day}T08:30:00+10:00`, requested_clocked_out_at: `${day}T12:00:00+10:00`,
    original: { clocked_in_at: `${day}T08:00:00+10:00`, clocked_out_at: `${day}T12:00:00+10:00`, clock_in_work_date: day, clock_out_work_date: day },
    requested_at: `${day}T13:00:00+10:00`, decided_at: null, decision_reason: null, status: 'pending', ...request,
  },
});

const waitingAddress = {
  ...profile,
  address_request: {
    id: 8, status: 'pending', submitted_at: '2026-12-29T09:00:00+10:00', decided_at: null, decision_note: null,
    requested: { address_line1: '12 Sample Road', address_line2: '', city: 'Dededo', state: 'GU', zip: '96929' },
  },
};

const identity = { first_name: 'Tala', middle_initial: 'M', last_name: 'Reyes', address_line1: '100 Example Rd', address_line2: 'Unit 4', city: 'Tamuning', state: 'GU', zip: '96913' };
const w4Entries = { ...identity, nonresident_alien: false, exempt_intent: false, withholding_exempt: false, filing_status: 'married', w4_step2_multiple_jobs: false };

async function mock(page: Page, { asked = true, w4Steps = [] as string[], features = {} }: { asked?: boolean; w4Steps?: string[]; features?: Record<string, boolean> } = {}): Promise<void> {
  await page.clock.setFixedTime(new Date('2026-12-30T10:00:00+10:00'));
  await mockEmployeeApi(page, {
    context: {
      ...context, next_payday: '2027-01-08', next_payday_expected: true,
      features: { ...context.features, phone_clock: true, delivery_consent: true, withholding: true, w4_drafts: true, ...features },
    },
    profile: asked ? waitingAddress : profile,
  });
  await page.route('**/api/v1/employee/delivery_consents', (route) => json(route, {
    paper_delivery_continues: true,
    consents: [{
      kind: 'pay_statements', status: 'not_consented', answer: 'not_answered', requires_access_proof: false, paper_continues: true,
      electronic_only_ready: false, active_consent: null, last_withdrawn_at: null, email_notice_locked_on: false,
      disclosure: { version: '1', title: 'Electronic pay statements', text: 'Example disclosure.', digest: 'a'.repeat(64), draft_marker: false },
    }],
  }));
  await page.route('**/api/v1/employee/clock', (route) => json(route, {
    status: 'clocked_out', can_clock: true, timezone: 'Pacific/Guam', server_now: '2026-12-30T10:00:00+10:00', local_date: '2026-12-30',
    active_shift: null, recent_shifts: [],
  }));
  await page.route('**/api/v1/employee/clock/entry_changes', (route) => json(route, {
    shifts: asked ? [
      change('1', '2026-12-26', { status: 'rejected', decided_at: '2026-12-29T15:00:00+10:00', decision_reason: 'The door log shows you came in at 8:00.' }),
    ] : [],
    withdrawn_entries: [],
  }));
  await page.route('**/api/v1/employee/w4**', (route) => {
    const path = new URL(route.request().url()).pathname.split('/employee/').pop();
    const review = { entries: w4Entries, ssn_last4: '1010', payload_sha256: 'a'.repeat(64) };
    if (path === 'w4/confirm') return json(route, { review, legal_name: 'Tala Mendiola Reyes', ceremony: { id: '10', digest: 'c'.repeat(64), text: 'When you select Sign W-4, you are signing this form.' } });
    if (path === 'w4/draft') {
      return json(route, {
        legal_name: 'Tala Mendiola Reyes', ssn_on_file: true, suggested_entries: w4Entries,
        editions: [{ year: 2027, source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf', text: formText }],
        draft: w4Steps.length === 0 ? null : { id: '190', year: 2027, ssn_verified: true, entries: w4Entries, steps: w4Steps, ...(w4Steps.includes('review') ? { review } : {}) },
      });
    }
    return json(route, { can_sign: true, has_draft: false, paper_copies: false, election: null, signatures: [] });
  });
  await signIn(page);
}

for (const width of [390, 1280]) {
  test.describe(`answers where people look at ${width}px`, () => {
    test.use({ viewport: { width, height: width === 390 ? 844 : 900 }, isMobile: width === 390, hasTouch: width === 390 });

    test('Pay says the next payday, with pay stubs still on the first screen', async ({ page }) => {
      await mock(page);
      await page.goto(`/pay?${tenantQuery}`);
      const firstStub = page.getByRole('list', { name: 'Paychecks' }).getByRole('link').first();
      await expect(firstStub).toBeVisible();
      await snap(page, '1-pay');
      await check(async () => {
        const payday = page.getByRole('region', { name: 'Next payday' });
        await expect(payday).toHaveCount(1);
        await expect(payday).toContainText('Friday, Jan 8');
        await expect(payday).toContainText('Expected. The date is set when payroll starts.');
        // Two stubs, clear of the phone's tab bar.
        const second = await page.getByRole('list', { name: 'Paychecks' }).getByRole('link').nth(1).boundingBox();
        expect(second!.y + second!.height).toBeLessThan(width === 390 ? 844 - 80 : 900);
        // Amounts stay hidden until asked for.
        await expect(page.locator('main')).not.toContainText(statements2026[0].net_pay);
        await expectNoSidewaysScroll(page);
      });
    });

    test('Home says what was answered, and My info has the list', async ({ page }) => {
      await mock(page);
      await page.goto(`/?${tenantQuery}`);
      await expect(page.getByRole('region', { name: 'Next payday' })).toBeVisible();
      if (before) {
        await snap(page, '2-home');
        await page.goto(`/my-info?${tenantQuery}`);
        await expect(page.getByRole('region', { name: 'Home address' })).toBeVisible();
        await snap(page, '3-my-info');
        return;
      }
      const line = page.getByRole('region', { name: 'What you asked for' });
      await expect(line).toContainText('You asked for 2 changes: 1 answered, 1 waiting.');
      await expect(page.getByRole('region', { name: 'Latest pay' })).toBeVisible();
      await snap(page, '2-home');
      const link = line.getByRole('link', { name: 'See what you asked for' });
      expect((await link.boundingBox())!.height).toBeGreaterThanOrEqual(44);
      await link.focus();
      await page.keyboard.press('Enter');

      await expect(page.getByRole('heading', { level: 1, name: 'My info' })).toBeVisible();
      const card = page.locator('#asked-for');
      await expect(card).toBeFocused();
      // Not tucked under the header: the page's heading is still in view above it.
      await expect(page.getByRole('heading', { level: 1, name: 'My info' })).toBeInViewport();
      await expect(card.getByRole('heading', { level: 3 })).toHaveText(['New home address', 'Time change for Dec 26']);
      await expect(card).toContainText("Asked Dec 29, 2026. Coral Kitchen hasn't answered yet.");
      await expect(card).toContainText('They left a note. Tap Show amounts to read it.');
      await expect(card.getByRole('link', { name: 'See your W-4 history' })).toBeVisible();
      await expect(page.getByRole('region', { name: 'How you get pay stubs' })).toBeVisible();
      await expectNoSidewaysScroll(page);
      await snap(page, '3-my-info');
      await card.getByRole('button', { name: 'Show amounts' }).click();
      await expect(card).toContainText('They said: The door log shows you came in at 8:00.');

      await card.getByRole('link', { name: 'Go to Home address: New home address' }).click();
      await expect(page.locator('#home-address')).toBeFocused();
      await expect(page.getByRole('button', { name: 'Edit request' })).toBeInViewport();
    });

    test('nothing new for someone who asked for nothing', async ({ page }) => {
      test.skip(before, 'Nothing to compare');
      await mock(page, { asked: false, features: { phone_clock: false } });
      await page.goto(`/?${tenantQuery}`);
      await expect(page.getByRole('region', { name: 'Latest pay' })).toBeVisible();
      await expect(page.getByText('What you asked for')).toHaveCount(0);
      await page.goto(`/my-info?${tenantQuery}`);
      await expect(page.getByRole('region', { name: 'Home address' })).toBeVisible();
      await expect(page.getByText('What you asked for')).toHaveCount(0);
    });

    test('paperless is in My info, right after My job, and opens the same choice', async ({ page }) => {
      await mock(page, { asked: false });
      await page.goto(`/my-info?${tenantQuery}`);
      await expect(page.getByRole('region', { name: 'Home address' })).toBeVisible();
      // Below the first screen on a phone: bring My info's second card up for the picture.
      await page.evaluate(() => document.querySelectorAll('.emp-cards-grid > .emp-card')[1]?.scrollIntoView({ block: 'center' }));
      await snap(page, '4-my-info-paperless');
      await check(async () => {
        const card = page.getByRole('region', { name: 'How you get pay stubs' });
        await expect(page.locator('.emp-cards-grid > .emp-card').nth(1)).toHaveAttribute('aria-label', 'How you get pay stubs');
        await expect(card).toContainText('paper copies still come');
        await card.getByRole('link', { name: 'Choose paper or paperless' }).click();
        await expect(page.getByRole('heading', { level: 1, name: 'Go paperless?' })).toBeVisible();
      });
    });

    test('W-4 Step 2 says who it is for', async ({ page }) => {
      await mock(page, { w4Steps: ['identity', 'filing'] });
      await page.goto(`/taxes/withholding/form?${tenantQuery}`);
      const form = page.getByRole('form', { name: /Step 2/ });
      await expect(form).toBeVisible();
      await snap(page, '5-w4-step-2');
      await check(async () => {
        await expect(form.locator('p').first()).toHaveText('Step 2 is only for people who have more than one job at the same time, or who are married filing jointly and their spouse also works. If that isn’t you, leave it blank and go on.');
        await expect(form.getByText('Complete this step if you (1) hold more than one job at a time')).toBeVisible();
        await expectNoSidewaysScroll(page);
      });
    });

    test('the W-4 says why it has the old address, and lets them change it', async ({ page }) => {
      await mock(page, { w4Steps: ['identity', 'filing', 'jobs', 'credits', 'adjustments', 'exempt', 'review'] });
      await page.goto(`/taxes/withholding/form?${tenantQuery}`);
      await page.getByRole('button', { name: 'Confirm it’s you' }).click();
      await expect(page.getByRole('heading', { level: 1, name: 'Sign your W-4' })).toBeVisible();
      await expect(page.getByText('100 Example Rd, Unit 4, Tamuning, GU, 96913')).toBeVisible();
      await snap(page, '6-w4-sign');
      await check(async () => {
        await expect(page.getByTestId('w4-address-waiting')).toContainText('still waiting for approval');
        await expectNoSidewaysScroll(page);
        await page.getByRole('button', { name: 'Change the address on this form' }).click();
        await expect(page.getByLabel('Mailing address')).toHaveValue('100 Example Rd');
        await expect(page.getByTestId('w4-address-waiting')).toContainText('check the address below');
        await page.getByTestId('w4-address-waiting').scrollIntoViewIfNeeded();
        await snap(page, '7-w4-page-1');
      });
    });
  });
}
