import { mkdirSync } from 'node:fs';
import { expect, test, type Locator, type Page } from '@playwright/test';
import { openPart } from './helpers/operating-profile';
import type { CutoffWorkspace } from '../src/services/timekeeping-cutoff';
import type { TimekeepingPeriodLocksWorkspace } from '../src/services/timekeeping-period-locks';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// One Time lock card on Shift review, and the settings behind it on How this client runs (W-D).
// Every API call is mocked with made-up people and companies.
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under evidence/time-lock/.

const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 900 },
];
const EVIDENCE_DIR = '../evidence/time-lock';
const json = (body: unknown, status = 200) => ({ status, contentType: 'application/json', body: JSON.stringify(body) });

const cutoffHistory = (client: boolean): NonNullable<NonNullable<CutoffWorkspace['cutoff']>['history']> => {
  const at = { action: 'change' as const, cutoff_at: '2026-12-17T17:00:00+10:00', previous_cutoff_at: '2026-12-17T12:00:00+10:00' };
  // What the server sends each audience: client managers get Cornerstone, with no name or reason, for the firm's change.
  return client
    ? [
      { ...at, created_at: '2026-12-15T09:00:00+10:00', actor_kind: 'your_team', actor_name: 'Tomas Teamlead', reason: 'Our crew works Saturday' },
      { ...at, created_at: '2026-12-14T09:00:00+10:00', actor_kind: 'cornerstone' },
    ]
    : [
      { ...at, id: 2, created_at: '2026-12-15T09:00:00+10:00', actor_kind: 'your_team', actor_name: 'Tomas Teamlead', reason: 'Our crew works Saturday' },
      { ...at, id: 1, created_at: '2026-12-14T09:00:00+10:00', actor_kind: 'cornerstone', actor_name: 'Rina Firmstaff', reason: 'Firm holiday schedule' },
    ];
};

const cutoff = (canManage: boolean, client = false): CutoffWorkspace => ({
  enabled: true,
  can_manage: canManage,
  notice: {
    notice_id: '77.0.1797490800', stage: '48h', cutoff_at: '2026-12-17T17:00:00+10:00', time_zone: 'Pacific/Guam',
    period: { start_date: '2026-12-01', end_date: '2026-12-15' }, acknowledged: false,
  },
  cutoff: {
    period: { id: 77, start_date: '2026-12-01', end_date: '2026-12-15', pay_date: '2026-12-20' },
    cutoff_at: '2026-12-17T17:00:00+10:00', policy_cutoff_at: '2026-12-17T17:00:00+10:00', source: 'policy', state: 'scheduled', stage: '48h',
    notice_version: 0, time_zone: 'Pacific/Guam', pending_approval_count: 2, pending_approval_scope: 'company',
    ...(canManage ? {
      window: { earliest_at: '2026-12-16T10:05:00+10:00', latest_at: '2026-12-18T23:59:00+10:00', lock_now_available_at: '2026-12-16T00:00:00+10:00' },
      history: cutoffHistory(client), can_lock_now: true, can_change: true, can_reset: false, unavailable_reason: null,
    } : {}),
  },
});

// Locked dates as the server sends them: staff get every name and reason; a client manager gets
// "Cornerstone" and no reason for the firm's entries, and names and reasons for their own team's.
const locks = (allowed: boolean, client = false): TimekeepingPeriodLocksWorkspace => ({
  timezone: 'Pacific/Guam', can_lock: allowed, can_unlock: allowed, can_correct_locked_time: allowed,
  locks: [
    { id: '15', starts_on: '2026-11-16', ends_on: '2026-11-30', status: 'locked', lock_reason: client ? null : 'Pay run checked',
      locked_at: '2026-12-03T10:00:00+10:00', locked_by: client ? 'Cornerstone' : 'Rina Firmstaff', locked_by_kind: 'cornerstone',
      unlock_reason: null, unlocked_at: null, unlocked_by: null, unlocked_by_kind: null },
    { id: '12', starts_on: '2026-11-01', ends_on: '2026-11-15', status: 'unlocked', lock_reason: 'Our timesheets are checked',
      locked_at: '2026-11-18T10:00:00+10:00', locked_by: 'Tomas Teamlead', locked_by_kind: 'your_team',
      unlock_reason: client ? null : 'Missed punch on Nov 12', unlocked_at: '2026-11-20T09:00:00+10:00',
      unlocked_by: client ? 'Cornerstone' : 'Rina Firmstaff', unlocked_by_kind: 'cornerstone' },
  ],
});

async function mockReview(page: Page, { client = false, allowed = true } = {}): Promise<void> {
  await page.clock.setFixedTime(new Date('2026-12-16T10:00:00+10:00'));
  await mockPhoneLayoutApi(page, client);
  const base = client ? 'client' : 'admin';
  await page.route(new RegExp(`/api/v1/${base}/timekeeping_reviews(\\?|$)`), async (route) => {
    const response = { company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 0, assigned_review_groups: [],
      summary: { total_shifts: 0, pending_count: 0, approved_count: 0, denied_count: 0, needs_correction_count: 0, exceptions_count: 0, overtime_flagged_count: 0 },
      shifts: [], cutoff_controls_enabled: true, can_correct_locked_time: allowed, pagination: { next_cursor: null } };
    await route.fulfill(json(response));
  });
  await page.route(`**/api/v1/${base}/timekeeping_cutoff`, (route) => route.fulfill(json(cutoff(allowed, client))));
  await page.route(`**/api/v1/${base}/timekeeping_period_locks`, (route) => route.fulfill(json(locks(allowed, client))));
}

async function capture(target: Locator, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  mkdirSync(EVIDENCE_DIR, { recursive: true });
  // Tall enough that the phone's sticky header never covers the card.
  await target.page().setViewportSize({ width, height: 1600 });
  await target.page().waitForTimeout(400);
  await target.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png` });
}

/** Every button in the card is a full tap target on a phone. */
async function expectTapTargets(target: Locator, width: number): Promise<void> {
  if (width >= 640) return;
  const buttons = await target.getByRole('button').all();
  expect(buttons.length).toBeGreaterThan(0);
  for (const button of buttons) {
    const box = await button.boundingBox();
    expect(Math.round(box?.height ?? 0), await button.innerText()).toBeGreaterThanOrEqual(44);
  }
}

async function expectNoSideScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
}

for (const viewport of VIEWPORTS) {
  test.describe(`at ${viewport.width}x${viewport.height}`, () => {
    test.use({ viewport });

    test('Shift review has one Time lock card with the cutoff, locked dates and the lock form', async ({ page }) => {
      await mockReview(page);
      await page.goto('/companies/1/timekeeping-review');
      const card = page.getByRole('region', { name: 'Time lock', exact: true });
      await expect(card.getByRole('heading', { name: 'Time cutoff' })).toBeVisible();
      await expect(card.getByText('Nov 16 – 30, 2026')).toBeVisible();
      await expectNoSideScroll(page);
      for (const name of ['Acknowledge', 'End cutoff now', 'Move cutoff', 'Reset to schedule', 'Lock dates']) await expect(card.getByRole('button', { name })).toBeVisible();
      await expectTapTargets(card, viewport.width);
      await capture(card, 'staff-card', viewport.width);

      await card.getByRole('button', { name: 'Move cutoff' }).click();
      const form = card.getByRole('form', { name: 'Move cutoff' });
      for (const name of ['Save', 'Cancel']) await expect(form.getByRole('button', { name })).toBeVisible();
      await expectTapTargets(form, viewport.width);
      await form.getByRole('button', { name: 'Cancel' }).click();

      await card.getByRole('button', { name: 'Lock dates' }).click();
      await expect(card.getByLabel('Lock from')).toHaveValue('2026-12-01');
      await expect(card.getByLabel('Lock through')).toHaveValue('2026-12-15');
      await card.getByText('History (1)').click();
      // Staff keep every name and reason.
      await expect(card.getByText('Unlocked by Rina Firmstaff on Nov 20, 2026: Missed punch on Nov 12')).toBeVisible();
      await expect(card.getByText(/by Rina Firmstaff\. Firm holiday schedule/)).toBeVisible();
      await expectTapTargets(card, viewport.width);
      await expectNoSideScroll(page);
      await capture(card, 'staff-lock-form', viewport.width);
    });

    for (const allowed of [true, false]) {
      test(`a client manager ${allowed ? 'who was added gets the same controls' : 'who was not added only sees what is locked'}`, async ({ page }) => {
        await mockReview(page, { client: true, allowed });
        await page.goto('/companies/1/timekeeping-review');
        const card = page.getByRole('region', { name: 'Time lock', exact: true });
        await expect(card.getByRole('heading', { name: 'Time cutoff' })).toBeVisible();
        await expect(card.getByText('Nov 16 – 30, 2026')).toBeVisible();
        for (const name of ['Move cutoff', 'Lock dates', 'Unlock Nov 16 – 30, 2026']) {
          await expect(card.getByRole('button', { name })).toHaveCount(allowed ? 1 : 0);
        }
        // The firm shows as Cornerstone; their own team keeps names and reasons.
        await expect(card.getByText('Locked by Cornerstone', { exact: true })).toBeVisible();
        await card.getByText(/^History/).click();
        await expect(card.getByText('Locked by Tomas Teamlead: Our timesheets are checked')).toBeVisible();
        await expect(card.getByText('Unlocked by Cornerstone on Nov 20, 2026', { exact: true })).toBeVisible();
        if (allowed) {
          await expect(card.getByText(/changed Mon, Dec 14, 9:00 AM by Cornerstone\./)).toBeVisible();
          await expect(card.getByText(/by Tomas Teamlead\. Our crew works Saturday/)).toBeVisible();
        }
        await expect(card.getByText(/Rina Firmstaff|Pay run checked|Missed punch|Firm holiday/)).toHaveCount(0);
        await expectNoSideScroll(page);
        await capture(card, allowed ? 'client-allowed' : 'client-view-only', viewport.width);
      });
    }

    for (const granted of [true, false]) {
      test(`an accountant ${granted ? 'given the right opens Time lock from the menu and locks dates' : 'without the right has no Time lock page'}`, async ({ page }) => {
        await mockReview(page);
        await page.route('**/api/v1/auth/me', (route) => route.fulfill(json({
          user: {
            id: 5, email: 'accountant@example.test', name: 'Demo Accountant', role: 'accountant', organization_id: 1, organization_name: 'Example Firm', company_id: 1,
            company_name: 'Demo Bakery Co', home_company_id: 1, assigned_company_ids: [1], capabilities: ['payroll_operations'], company_capabilities: { 1: [] },
          },
        })));
        await page.route(/\/api\/v1\/companies(\?|$)/, (route) => route.fulfill(json({
          companies: [{ id: 1, name: 'Demo Bakery Co', active: true, pay_frequency: 'biweekly', active_employees: 2, total_employees: 3, payroll_environment: 'live',
            client_capabilities: [], timekeeping_used: true, phone_clock_on: true, can_lock_time: granted }],
          current_company_id: 1, can_switch_company: false, can_manage_clients: false,
        })));
        const reviewCalls: string[] = [];
        page.on('request', (request) => { if (request.url().includes('/timekeeping_reviews')) reviewCalls.push(request.url()); });
        let locked: unknown = null;
        await page.route('**/api/v1/admin/timekeeping_period_locks', async (route) => {
          if (route.request().method() !== 'POST') return route.fulfill(json(locks(true)));
          locked = route.request().postDataJSON();
          return route.fulfill(json({ lock: { ...locks(true).locks[0], id: '16', starts_on: '2026-12-01', ends_on: '2026-12-15' } }, 201));
        });

        if (!granted) {
          await page.goto('/companies/1/timekeeping-lock');
          await expect(page).toHaveURL(/\/app$/);
          await expect(page.getByTestId('time-lock-panel')).toHaveCount(0);
          return;
        }
        await page.goto('/companies/1/pay-runs');
        if (viewport.width < 1024) await page.getByRole('button', { name: /open (navigation|menu|sidebar)/i }).first().click();
        await page.getByRole('link', { name: 'Time lock', exact: true }).click();
        await expect(page.getByRole('heading', { level: 1, name: 'Time lock' })).toBeVisible();
        const card = page.getByRole('region', { name: 'Time lock', exact: true });
        await expect(card.getByRole('heading', { name: 'Time cutoff' })).toBeVisible();
        await expectTapTargets(card, viewport.width);
        await expectNoSideScroll(page);
        await capture(page.locator('main'), 'accountant-page', viewport.width);
        await card.getByRole('button', { name: 'Lock dates' }).click();
        await card.getByLabel('Lock reason').fill('Pay run checked');
        await card.getByRole('button', { name: 'Lock these dates' }).click();
        await expect(card.getByText('Dec 1 – 15, 2026 is locked.')).toBeVisible();
        expect(locked).toMatchObject({ starts_on: '2026-12-01', ends_on: '2026-12-15', reason: 'Pay run checked' });
        expect(reviewCalls).toEqual([]);
      });
    }

    test('a company with the cutoff off and no lock access shows no Time lock card', async ({ page }) => {
      await mockReview(page);
      await page.route('**/api/v1/admin/timekeeping_cutoff', (route) => route.fulfill(json({ enabled: false, can_manage: false, cutoff: null, notice: null })));
      await page.route('**/api/v1/admin/timekeeping_period_locks', (route) => route.fulfill(json({ error: 'Not found' }, 404)));
      await page.goto('/companies/1/timekeeping-review');
      await expect(page.getByRole('region', { name: 'Shift summary' })).toBeVisible();
      await expect(page.getByTestId('time-lock-panel')).toBeHidden();
    });

    test('an organization admin sets the mode and who may lock time', async ({ page }) => {
      await page.clock.setFixedTime(new Date('2026-12-16T10:00:00+10:00'));
      await mockPhoneLayoutApi(page);
      const version = {
        id: 9, effective_on: '2026-01-01', ends_on: null, version: 1, persisted: true, reason: null, offering: 'payroll_service', hours_source: 'manual',
        intake_adapter: null, client_portal_enabled: true, employee_portal_enabled: false, options: {},
      };
      await page.route('**/api/v1/auth/me', (route) => route.fulfill(json({
        user: {
          id: 3, email: 'owner@example.test', name: 'Demo Owner', role: 'org_admin', organization_id: 1, organization_name: 'Example Firm', company_id: 1,
          company_name: 'Demo Bakery Co', home_company_id: 1, assigned_company_ids: [1],
          capabilities: ['manage_organization', 'manage_client_configuration', 'manage_client_administration', 'manage_time_tracking_lock'],
          company_capabilities: { 1: ['manage_client_configuration', 'manage_client_administration'] },
        },
      })));
      await page.route('**/api/v1/**/operating_profile', (route) => route.fulfill(json({
        client_name: 'Demo Bakery Co', as_of: '2026-12-16', lock_version: 0, effective: version, history: [version], catalog: [], editable_keys: [],
        locked_keys: [], available_effective_dates: [], offering_presets: {}, connected_source_active: false,
      })));
      await page.route('**/api/v1/admin/timekeeping_cutoff_mode', (route) => route.fulfill(json({
        mode: route.request().method() === 'POST' ? 'remind' : 'off', modes: ['off', 'remind', 'lock'], lock_enforced: false, version: 2, clock_on: true,
      })));
      await page.route('**/api/v1/admin/timekeeping_lock_grants', (route) => route.fulfill(json({
        candidates: [{ id: '8', name: 'Demo Lead', email: 'lead@example.test', kind: 'staff' }],
        grants: [{
          id: '4', status: 'active', in_effect: true, kind: 'client', user: { id: '9', name: 'Demo Manager', email: 'manager@example.test' },
          reason: 'Closes time for the bakery', granted_by: 'Demo Owner', granted_at: '2026-12-10T10:00:00+10:00', expires_on: '2027-01-31',
          revoked_by: null, revoked_at: null, revocation_reason: null,
        }],
      })));

      await page.goto('/companies/1/operating-profile');
      const section = page.locator('#profile-time-lock');
      await openPart(page, 'Time lock');
      await expect(section.getByText('Demo Manager')).toBeVisible();
      await section.getByRole('radio', { name: /^Remind/ }).check();
      await section.getByLabel(/Reason for the change/).fill('Starting with January payroll');
      await section.scrollIntoViewIfNeeded();
      await expectNoSideScroll(page);
      await capture(section, 'settings', viewport.width);
      await section.getByRole('button', { name: 'Save time cutoff' }).click();
      await expect(section.getByText('The time cutoff is set to Remind.')).toBeVisible();

      await section.getByRole('button', { name: 'Add person' }).click();
      const dialog = page.getByRole('dialog', { name: 'Let someone lock time' });
      await dialog.getByLabel('Person').selectOption('8');
      await expectNoSideScroll(page);
      await capture(dialog, 'settings-add-person', viewport.width);
    });
  });
}
