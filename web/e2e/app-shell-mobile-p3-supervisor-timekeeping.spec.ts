import { expect, test, type Page } from '@playwright/test';
import type { TimekeepingShiftReviewItem } from '../src/services/timekeeping-reviews';
import { cleanWaitingShift, mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// P3 supervisor polish (Dec 19 walkthrough): Review shifts, bulk approve and Undo,
// and the time clock admin page, at phone (390x844) and desktop (1280x720) widths.
// Every API call is mocked with made-up "Employee 01"-style workers.
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under
// docs/evidence/p3-supervisor-timekeeping/.

const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 720 },
];
const EVIDENCE_DIR = '../docs/evidence/p3-supervisor-timekeeping';
const IN = '2026-12-05T08:00:00+10:00';
const OUT = '2026-12-05T16:00:00+10:00';

async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.waitForTimeout(500);
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage: false });
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
}

const demoShift = (id: string, name: string, over: Partial<TimekeepingShiftReviewItem> = {}): TimekeepingShiftReviewItem => ({
  ...cleanWaitingShift,
  id,
  clock_subject_id: `7${id}`,
  employee: { id: Number(id), full_name: name, status: 'active' },
  original: { ...cleanWaitingShift.original, clocked_in_at: IN, clocked_out_at: OUT, worked_seconds: 28800 },
  effective: { ...cleanWaitingShift.effective, clocked_in_at: IN, clocked_out_at: OUT, worked_seconds: 28800 },
  source_revision: { ...cleanWaitingShift.source_revision, shift_id: id, clock_subject_id: `7${id}`, revision_token: `s${id}:c0:d0` },
  ...over,
});

const working = (id: string, name: string, clockedInAt: string): TimekeepingShiftReviewItem => demoShift(id, name, {
  status: 'working',
  original: { ...cleanWaitingShift.original, clocked_in_at: clockedInAt, clocked_out_at: null, clock_out_work_date: null, worked_seconds: 0 },
  effective: { ...cleanWaitingShift.effective, clocked_in_at: clockedInAt, clocked_out_at: null, clock_out_work_date: null, worked_seconds: 0 },
});

function reviewShifts(changedThird: boolean): TimekeepingShiftReviewItem[] {
  return [
    working('401', 'Employee 06', '2026-12-07T07:58:00+10:00'),
    working('402', 'Employee 07', '2026-12-07T08:03:00+10:00'),
    working('403', 'Employee 08', '2026-12-07T08:10:00+10:00'),
    demoShift('301', 'Employee 01'),
    demoShift('302', 'Employee 02'),
    changedThird
      ? demoShift('303', 'Employee 03', {
        effective: { ...cleanWaitingShift.effective, corrected: true, clocked_in_at: IN, clocked_out_at: '2026-12-05T15:30:00+10:00', worked_seconds: 27000 },
        source_revision: { ...cleanWaitingShift.source_revision, shift_id: '303', clock_subject_id: '7303', correction_revision: 1, revision_token: 's303:c1:d0' },
      })
      : demoShift('303', 'Employee 03'),
    demoShift('304', 'Employee 04', { current_review_status: 'approved' }),
    demoShift('305', 'Employee 05'),
  ];
}

const batch = {
  id: '88', action_key: 'demo-batch', review_status: 'approved', status: 'active', reversible: true,
  reason: 'Matches the posted schedule', actor_user_id: 3, actor_name: 'Demo Supervisor', actor_role: 'super_admin',
  requested_count: 2, saved_count: 2, refused_count: 0, review_group_ids: [3],
  created_at: '2026-12-07T09:00:00+10:00', finalized_at: '2026-12-07T09:00:00+10:00',
  undo_expires_at: new Date(Date.now() + 10 * 60_000).toISOString(),
  undone_at: null, undone_by_user_id: null, undone_by_name: null, undo_reason: null, reverted_count: 0, preserved_count: 0,
};

async function mockReview(page: Page): Promise<{ refreshes: () => number }> {
  await mockPhoneLayoutApi(page, false, { reviewBatches: true });
  let loads = 0;
  let refused = false;
  await page.route('**/api/v1/admin/timekeeping_reviews/batches', (route) =>
    route.fulfill({ contentType: 'application/json', body: JSON.stringify({ batches: [batch] }) }));
  await page.route(/\/admin\/timekeeping_reviews(\?.*)?$/, (route) => {
    loads += 1;
    const shifts = reviewShifts(refused);
    return route.fulfill({
      contentType: 'application/json',
      body: JSON.stringify({
        company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 0,
        assigned_review_groups: [{ id: 3, name: 'Kitchen', code: 'KITCHEN', status: 'active' }],
        summary: {
          total_shifts: shifts.length, pending_count: 4, open_count: 3, approved_count: 1, denied_count: 0,
          needs_correction_count: 0, exceptions_count: 0, overtime_flagged_count: 0,
        },
        shifts, cutoff_controls_enabled: false, can_correct_locked_time: true, pagination: { next_cursor: null },
        review_batches_available: true,
      }),
    });
  });
  await page.route('**/api/v1/admin/timekeeping_reviews/bulk_decisions', (route) => {
    refused = true;
    const requested = (route.request().postDataJSON() as { items: unknown[] }).items.length;
    return route.fulfill({
      status: 409,
      contentType: 'application/json',
      body: JSON.stringify({
        code: 'bulk_review_refused',
        error: `Nothing was saved. 1 of ${requested} selected shifts can't be approved as loaded. Refresh the list and check it before trying again.`,
        requested, saved: 0,
        refused: [{ shift_id: '303', code: 'stale_review_revision',
          message: 'This shift changed after you opened it: Demo Reviewer edited its times at 2:41 PM. Refresh the list to see the latest before saving.' }],
      }),
    });
  });
  await page.route(/\/admin\/timekeeping_reviews\/shifts\/30\d\/decisions$/, (route) => {
    const id = route.request().url().split('/').at(-2) as string;
    const base = reviewShifts(refused).find((row) => row.id === id) as TimekeepingShiftReviewItem;
    return route.fulfill({
      status: 201,
      contentType: 'application/json',
      body: JSON.stringify({
        action: 'decide_shift',
        decision: { id: '991', shift_id: id, decision_number: 1, review_status: 'approved', reason: null, decided_at: new Date().toISOString() },
        shift: { ...base, current_review_status: 'approved' },
        review_batch: { ...batch, id: '89', requested_count: 1, saved_count: 1, undo_expires_at: new Date(Date.now() + 15 * 60_000).toISOString() },
      }),
    });
  });
  return { refreshes: () => loads };
}

for (const viewport of VIEWPORTS) {
  test.describe(`P3 supervisor timekeeping at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
    });

    test('Review shifts: every clocked-in name, distinct avatars, clear filters and a one-line Recent approvals', async ({ page }) => {
      await mockReview(page);
      await page.goto('/companies/1/timekeeping-review');
      await expect(page.getByRole('heading', { level: 1, name: 'Review shifts' })).toBeVisible();

      await expect(page.getByTestId('still-clocked-in-names')).toContainText('Employee 06, Employee 07 and Employee 08 are still clocked in');
      const chips = page.getByTestId('review-filter-chips');
      await expect(chips.getByRole('button', { name: /^To do/ })).toBeVisible();
      await expect(chips.getByRole('button', { name: /^Waiting/ })).toBeVisible();
      await expect(page.getByTestId('review-filter-help')).toHaveText('Every shift on this page.');
      await chips.getByRole('button', { name: /^Waiting/ }).click();
      await expect(page.getByTestId('review-filter-help')).toHaveText('Shifts waiting for review, including shifts that need re-approval and shifts still clocked in.');
      await chips.getByRole('button', { name: /^All/ }).click();

      const recent = page.getByTestId('recent-approvals');
      await expect(recent).toContainText('Recent approvals (1) · 1 can still be undone');
      await expect(recent.getByRole('button', { name: 'Undo batch' })).toHaveCount(0);

      if (viewport.width >= 640) {
        // Avatars show from the sm breakpoint: "Employee 01" and "Employee 02" read E1 and E2, never both "E0".
        await expect(page.getByTestId('shift-row-301')).toContainText('E1');
        await expect(page.getByTestId('shift-row-302')).toContainText('E2');
      }
      await expectNoSidewaysScroll(page);
      await page.getByTestId('still-clocked-in-names').evaluate((el) => {
        el.scrollIntoView({ block: 'start' });
        window.scrollBy(0, -16);
      });
      await capture(page, '01-review-clocked-in-and-filters', viewport.width);
      await page.getByTestId('shift-row-301').evaluate((el) => {
        el.scrollIntoView({ block: 'start' });
        window.scrollBy(0, -120);
      });
      await capture(page, '02-review-avatars-and-recent-approvals', viewport.width);
    });

    test('Bulk approve: the refusal says what changed, Refresh list is in the dialog, and the changed shift is unchecked', async ({ page }) => {
      const { refreshes } = await mockReview(page);
      await page.goto('/companies/1/timekeeping-review');
      const bar = page.getByTestId('bulk-review-bar');
      await page.getByLabel(/^Select Employee 01 on/).check();
      await page.getByLabel(/^Select Employee 03 on/).check();
      await page.getByLabel(/^Select Employee 04 on/).check();
      await expect(page.getByTestId('bulk-approve-skip-note')).toHaveText("1 already-approved shift won't be included in Approve.");
      await bar.evaluate((el) => {
        el.scrollIntoView({ block: 'start' });
        window.scrollBy(0, -16);
      });
      await expectNoSidewaysScroll(page);
      await capture(page, '03-bulk-already-approved-note', viewport.width);

      await bar.getByRole('button', { name: 'Approve selected' }).click();
      const dialog = page.getByRole('dialog');
      await expect(dialog.getByText("1 already-approved shift won't be included in Approve.")).toBeVisible();
      await dialog.getByLabel('Bulk review reason').fill('Matches the posted schedule');
      await dialog.getByRole('button', { name: 'Approve 2' }).click();
      await expect(dialog.getByText(/Demo Reviewer edited its times at 2:41 PM/)).toBeVisible();
      await expect(dialog.getByRole('button', { name: 'Refresh list' })).toBeVisible();
      await expect(dialog.getByRole('button', { name: /^Approve \d+$/ })).toHaveCount(0);
      await capture(page, '04-bulk-refusal-refresh-list', viewport.width);

      const before = refreshes();
      await dialog.getByRole('button', { name: 'Refresh list' }).click();
      await expect(page.getByRole('dialog')).toHaveCount(0);
      await expect.poll(refreshes).toBeGreaterThan(before);
      const note = page.getByTestId('bulk-unchecked-note');
      await expect(note).toContainText('Unchecked Employee 03');
      await expect(page.getByLabel(/^Select Employee 03 on/)).not.toBeChecked();
      await expect(page.getByLabel(/^Select Employee 01 on/)).toBeChecked();
      await expect(page.getByTestId('shift-row-303').getByText('Changed, check first')).toBeVisible();
      await bar.evaluate((el) => {
        el.scrollIntoView({ block: 'start' });
        window.scrollBy(0, -16);
      });
      await expectNoSidewaysScroll(page);
      await capture(page, '05-bulk-unchecked-after-refresh', viewport.width);
    });

    test('Approving a card low on the page shows Undo in view', async ({ page }) => {
      await mockReview(page);
      await page.goto('/companies/1/timekeeping-review');
      const lastCard = page.getByTestId('shift-row-305');
      await lastCard.scrollIntoViewIfNeeded();
      await page.getByRole('button', { name: "Approve Employee 05's shift" }).click();
      const notice = page.getByTestId('single-undo-notice');
      await expect(notice.getByText(/Approved Employee 05's shift/)).toBeVisible();
      await expect(notice.getByRole('button', { name: 'Undo' })).toBeInViewport();
      await expectNoSidewaysScroll(page);
      await capture(page, '06-undo-in-view', viewport.width);
    });

    test('Time clocks: a manager lock reads "1 locked", and Unlock all asks first', async ({ page }) => {
      await mockPhoneLayoutApi(page);
      const managerLock = {
        state: 'paused', scope: 'company', paused_until: null, retry_after_seconds: 3600, requires_manager: true,
        trigger: 'manager_lock', pause_count_24h: 0,
        manager_lock: { locked_at: '2026-12-07T09:00:00+10:00', locked_by: 'Demo Admin', reason: 'Front tablet is missing' },
      };
      let unlocked = 0;
      await page.route('**/api/v1/admin/timekeeping_kiosk_pins', (route) =>
        route.fulfill({ contentType: 'application/json', body: JSON.stringify({
          scope: 'company', module_open: true, can_reset: true, identification_mode: 'pin_only', locked_count: 0,
          kiosk_pauses: { company_paused: true, paused_device_count: 1, requires_manager: true }, workers: [],
        }) }));
      await page.route('**/api/v1/admin/timekeeping_kiosks/unsaved_actions**', (route) =>
        route.fulfill({ contentType: 'application/json', body: JSON.stringify({ actions: [], open_count: 0, next_cursor: null }) }));
      // The time clock page needs client administration on the company.
      await page.route('**/api/v1/companies', (route) =>
        route.fulfill({
          contentType: 'application/json',
          body: JSON.stringify({
            companies: [{ id: 1, name: 'Demo Bakery Co', active: true, pay_frequency: 'biweekly', active_employees: 2, total_employees: 3,
              payroll_environment: 'live', manage_client_timekeeping: false,
              client_capabilities: ['manage_client_configuration', 'manage_client_administration', 'manage_employee_status'] }],
            current_company_id: 1, can_switch_company: false, can_manage_clients: true,
          }),
        }));
      await page.route('**/api/v1/admin/timekeeping_kiosks', (route) =>
        route.fulfill({
          contentType: 'application/json',
          body: JSON.stringify({
            company_id: 1, module_open: true,
            sites: [{ id: '5', name: 'Main Kitchen', code: 'MAIN', timezone: 'Pacific/Guam', status: 'active' }],
            devices: [{
              id: '10', name: 'Front Tablet', site_id: '5', site_name: 'Main Kitchen', status: 'paired', expired: false,
              pairing_expired: false, pairing_expires_at: null, paired_at: '2026-11-27T09:00:00+10:00', expires_at: '2027-02-25T09:00:00+10:00',
              last_seen_at: new Date().toISOString(), revoked_at: null, revocation_reason: null, pin_locked_until: null, re_pair_required: false,
              active_session_present: false, lock: { state: 'open' }, pause_count_24h: 0,
            }],
            workers: [],
            settings: { identification_mode: 'pin_only', pin_length: 6, break_types: ['paid_rest', 'unpaid_meal'], pairing_duration_days: 90, configured: true },
            pin_only_limit: 100, pin_only_warning_at: 90, active_credential_count: 3,
            company_lock: managerLock, unsaved_open_count: 0,
          }),
        }));
      await page.route('**/api/v1/admin/timekeeping_kiosks/unlock_all', (route) => {
        unlocked += 1;
        return route.fulfill({ contentType: 'application/json', body: JSON.stringify({ unlocked: true, devices_count: 1 }) });
      });
      await page.goto('/companies/1/timekeeping-kiosks');
      const badge = page.getByTestId('kiosk-tab-count-devices');
      await expect(badge).toHaveText('1 locked');
      await expect(badge).toHaveAttribute('aria-label', '1 locked');
      await expect(page.getByTestId('kiosk-manager-lock')).toContainText('All time clocks are locked');
      await expectNoSidewaysScroll(page);
      await capture(page, '07-kiosk-locked-badge', viewport.width);

      await page.getByTestId('kiosk-lock-actions').getByRole('button', { name: /Unlock all time clocks/ }).click();
      const confirm = page.getByRole('dialog', { name: 'Unlock all time clocks?' });
      await expect(confirm).toContainText('Locked because: Front tablet is missing');
      expect(unlocked).toBe(0);
      await capture(page, '08-kiosk-unlock-confirm', viewport.width);
      await confirm.getByRole('button', { name: 'Cancel' }).click();
      await expect(page.getByRole('dialog')).toHaveCount(0);
      expect(unlocked).toBe(0);
    });
  });
}
