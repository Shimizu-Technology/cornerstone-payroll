import { mkdirSync } from 'node:fs';
import { expect, test, type Page } from '@playwright/test';
import type { TimekeepingShiftReviewItem } from '../src/services/timekeeping-reviews';
import type { WhosWorkingBoardData, WhosWorkingShiftRow } from '../src/services/timekeeping-today';
import type { WorkforceHoursPreview, WorkforceHoursTotals } from '../src/services/timekeeping-workforce-exports';
import { cleanWaitingShift, mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// Phase 2, piece 1: a time supervisor clocks out someone who forgot, from Today or from Review
// shifts, and the hours views offer this and last pay period with their dates. At phone (390px)
// and desktop (1280px). Every API call is mocked with made-up "Employee 01"-style workers.
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under evidence/supervisor-forgotten-clock-out/.

const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 800 },
];
const EVIDENCE_DIR = '../evidence/supervisor-forgotten-clock-out';
const json = (body: unknown, status = 200) => ({ status, contentType: 'application/json', body: JSON.stringify(body) });

async function captureTimePages(page: Page, name: string, width: number): Promise<void> {
  const dir = process.env.P273_EVIDENCE_DIR;
  if (dir) await page.screenshot({ path: `${dir}/${width}-${name}.png`, animations: 'disabled' });
}

async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  mkdirSync(EVIDENCE_DIR, { recursive: true });
  await page.waitForTimeout(400);
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png` });
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
}

// --- Today ------------------------------------------------------------------------------------
const worker = (id: number, over: Partial<WhosWorkingShiftRow> = {}): WhosWorkingShiftRow => ({
  employee_id: id, full_name: `Employee ${String(id).padStart(2, '0')}`, shift_id: `50${id}`, status: 'working',
  clocked_in_at: '2026-12-17T08:00:00+10:00', elapsed_seconds: 7200, worked_seconds_so_far: 7200, on_break_since: null,
  break_elapsed_seconds: null, break_type: null, work_category_id: '10', work_category_name: 'Line cook', site_name: 'Main kitchen',
  stale: false, stale_reason: null, attendance: null, ...over,
});

// Employee 01 clocked in yesterday afternoon and never clocked out.
const forgot = worker(1, {
  clocked_in_at: '2026-12-16T13:00:00+10:00', elapsed_seconds: 75600, worked_seconds_so_far: 75600, stale: true, stale_reason: 'overdue_auto_close',
});
// Employee 03 went to lunch at 9:00 and is still on it.
const onLunch = worker(3, {
  status: 'on_break', on_break_since: '2026-12-17T09:00:00+10:00', break_elapsed_seconds: 3600, break_type: 'unpaid_meal', break_type_label: 'Lunch',
});
const board = (rows: WhosWorkingShiftRow[]): WhosWorkingBoardData => ({
  company_id: 1, timezone: 'Pacific/Guam', as_of: '2026-12-17T10:00:00+10:00', work_date: '2026-12-17', review_groups_assigned: true,
  working: rows, scheduled_not_clocked_in: [],
  // The company's own limits, as the server reports them: a lunch over 90 minutes stays paid until reviewed.
  long_break_limits: { unpaid_meal: 5400, paid_rest: 1800, on_duty_meal: 5400 }, meal_relief_question: false,
  summary: {
    total_clocked_in: rows.length, working_count: rows.filter((row) => row.status === 'working').length,
    on_break_count: rows.filter((row) => row.status === 'on_break').length, stale_count: rows.filter((row) => row.stale).length,
    starting_count: 0, late_count: 0, missed_count: 0, upcoming_count: 0,
  },
});
const today = (rows: WhosWorkingShiftRow[]) => ({
  company_id: 1, scope: 'supervisor', timezone: 'Pacific/Guam', as_of: '2026-12-17T10:00:00+10:00', work_date: '2026-12-17',
  review_groups_assigned: true, attention_count: 0, attention_items: [], categories: [], whos_working: board(rows),
});

// --- Review shifts ----------------------------------------------------------------------------
const IN = '2026-12-15T08:00:00+10:00';
const OUT = '2026-12-15T16:00:00+10:00';
const DATES = { clock_in_work_date: '2026-12-15', clock_out_work_date: '2026-12-15', workweek_started_on: '2026-12-13' };
const reviewShift = (id: string, name: string, over: Partial<TimekeepingShiftReviewItem> = {}): TimekeepingShiftReviewItem => ({
  ...cleanWaitingShift,
  id,
  clock_subject_id: `7${id}`,
  employee: { id: Number(id), full_name: name, status: 'active' },
  original: { ...cleanWaitingShift.original, ...DATES, clocked_in_at: IN, clocked_out_at: OUT, worked_seconds: 28800 },
  effective: { ...cleanWaitingShift.effective, ...DATES, clocked_in_at: IN, clocked_out_at: OUT, worked_seconds: 28800 },
  punches: [{ ...cleanWaitingShift.punches[0], id: `${id}1`, occurred_at: IN, work_date: '2026-12-15' }],
  source_revision: { ...cleanWaitingShift.source_revision, shift_id: id, clock_subject_id: `7${id}`, revision_token: `s${id}:c0:d0` },
  ...over,
});
const stillIn = (id: string, name: string, clockedInAt: string): TimekeepingShiftReviewItem => reviewShift(id, name, {
  status: 'working',
  original: { ...cleanWaitingShift.original, ...DATES, clock_in_work_date: clockedInAt.slice(0, 10), clocked_in_at: clockedInAt, clocked_out_at: null, clock_out_work_date: null, worked_seconds: 0 },
  effective: { ...cleanWaitingShift.effective, ...DATES, clock_in_work_date: clockedInAt.slice(0, 10), clocked_in_at: clockedInAt, clocked_out_at: null, clock_out_work_date: null, worked_seconds: 0 },
  punches: [{ ...cleanWaitingShift.punches[0], id: `${id}1`, occurred_at: clockedInAt, work_date: clockedInAt.slice(0, 10) }],
});
const reviewShifts = [
  stillIn('501', 'Employee 01', '2026-12-16T13:00:00+10:00'),
  reviewShift('302', 'Employee 02'),
  reviewShift('303', 'Employee 03'),
];
const workspace = (shifts: TimekeepingShiftReviewItem[]) => ({
  company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 0,
  assigned_review_groups: [{ id: 3, name: 'North Operations', code: 'NORTH', status: 'active' }],
  summary: {
    total_shifts: shifts.length + 4,
    pending_count: shifts.filter((s) => s.status === 'completed' && s.current_review_status === 'pending').length,
    open_count: shifts.filter((s) => s.status !== 'completed').length,
    approved_count: 4, denied_count: 0, needs_correction_count: 0, exceptions_count: 0, overtime_flagged_count: 0,
  },
  shifts, cutoff_controls_enabled: false, can_correct_locked_time: false, pagination: { next_cursor: null },
});

// --- Team hours -------------------------------------------------------------------------------
const totals = (worked: string, shifts = 18): WorkforceHoursTotals => ({
  shift_count: shifts, denied_shift_count: 0, worked_seconds: 541044, regular_seconds: 541044, overtime_seconds: 0, paid_break_seconds: 1800,
  unpaid_break_seconds: 27000, approved_seconds: 541044, pending_seconds: 0, needs_correction_seconds: 0, denied_seconds: 0,
  worked_hours: worked, regular_hours: worked, overtime_hours: '0.00', paid_break_hours: '0.50', unpaid_break_hours: '7.50',
  approved_hours: worked, pending_hours: '0.00', needs_correction_hours: '0.00', denied_hours: '0.00',
});
const hoursWorker = (id: number, worked: string) => ({
  clock_subject_id: 700 + id, employee_id: id, name: `Employee ${String(id).padStart(2, '0')}`, review_groups: ['North Operations'],
  totals: totals(worked, 9), open_shift_count: 0, shift_ids: [],
});
const ROUNDING_NOTE = 'Hours are rounded to two decimals per shift and per total. The seconds columns are exact and add up to the totals.';
const hours = (from: string, to: string): WorkforceHoursPreview => ({
  company: { id: 1, name: 'Demo Bakery Co', demo: true },
  scope: { from_date: from, to_date: to, review_groups: [{ id: 3, name: 'North Operations' }], unassigned_included: false, employee_id: null, timezone: 'Pacific/Guam' },
  audience: 'supervisor', formats: [], review_group_options: [{ id: 3, name: 'North Operations' }], pay_periods: [],
  quick_pay_periods: { current: { start_date: '2026-12-16', end_date: '2026-12-31' }, last: { start_date: '2026-12-01', end_date: '2026-12-15' } },
  rows: [], open_shifts: [],
  // Each row rounds on its own (75.15 + 75.15), the total rounds once from exact seconds (150.29).
  workers: [hoursWorker(2, '75.15'), hoursWorker(3, '75.15')],
  totals: totals('150.29'),
  notes: ['Open shifts are listed but not counted until they close.', ROUNDING_NOTE],
  reference: 'demo0ref0001', generated_at: '2026-12-17T10:00:00+10:00',
});

async function mockSupervisor(page: Page, leaveAvailable = false): Promise<{ clockOuts: unknown[] }> {
  const clockOuts: unknown[] = [];
  let closed = false;
  await mockPhoneLayoutApi(page);
  await page.route('**/api/v1/auth/me', (route) => route.fulfill(json({
    user: { id: 4, email: 'supervisor@example.test', name: 'Demo Supervisor', role: 'time_supervisor', organization_id: 1, company_id: 1, company_name: 'Demo Bakery Co', capabilities: [] },
  })));
  await page.route('**/api/v1/supervisor/context', (route) => route.fulfill(json({
    user: { id: 4, name: 'Demo Supervisor', email: 'supervisor@example.test' },
    companies: [{ id: 1, name: 'Demo Bakery Co', demo: true, leave_requests_available: leaveAvailable, today_available: true, statements_available: false }],
    employee_app_url: null,
  })));
  await page.route('**/api/v1/supervisor/today', (route) => route.fulfill(json(today(closed ? [worker(2), onLunch] : [forgot, worker(2), onLunch]))));
  await page.route('**/api/v1/supervisor/whos_working', (route) => route.fulfill(json(board(closed ? [worker(2), onLunch] : [forgot, worker(2), onLunch]))));
  await page.route(/\/api\/v1\/supervisor\/timekeeping_reviews(\?.*)?$/, (route) => route.fulfill(json(workspace(reviewShifts))));
  await page.route(/\/api\/v1\/supervisor\/timekeeping_reviews\/shifts\/\d+$/, (route) => {
    const id = new URL(route.request().url()).pathname.split('/').pop();
    const shift = reviewShifts.find((item) => item.id === id) ?? reviewShifts[0];
    return route.fulfill(json({ shift: { ...shift, history: [] }, can_correct_locked_time: false }));
  });
  await page.route(/\/api\/v1\/supervisor\/timekeeping_reviews\/shifts\/\d+\/clock_out$/, (route) => {
    const body = route.request().postDataJSON() as { clocked_out_at: string; reason: string };
    clockOuts.push(body);
    closed = true;
    return route.fulfill(json({
      action: 'staff_assisted_clock_out', saved: true, employee_id: 1, reason: body.reason, corrected: true, actor_name: 'Demo Supervisor',
      shift: { id: '501', status: 'completed', clocked_in_at: forgot.clocked_in_at, clocked_out_at: body.clocked_out_at, worked_seconds: 14400 },
    }));
  });
  await page.route(/\/api\/v1\/supervisor\/timekeeping_workforce_exports(\?.*)?$/, (route) => {
    const url = new URL(route.request().url());
    return route.fulfill(json(hours(url.searchParams.get('from_date') ?? '2026-12-04', url.searchParams.get('to_date') ?? '2026-12-17')));
  });
  return { clockOuts };
}

for (const viewport of VIEWPORTS) {
  test.describe(`supervisor forgotten clock-out at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
      await page.emulateMedia({ colorScheme: 'light' });
      await page.clock.setFixedTime(new Date('2026-12-17T10:00:00+10:00'));
    });

    test('Today: tap the name, enter when they stopped and why, and the shift closes', async ({ page }) => {
      const { clockOuts } = await mockSupervisor(page);
      await page.goto('/supervisor/today');
      const boardRegion = page.getByTestId('whos-working-board');
      await expect(boardRegion.getByRole('button', { name: 'Employee 01: clock out' })).toBeVisible();
      await expectNoSidewaysScroll(page);
      await capture(page, 'today-whos-working', viewport.width);

      await boardRegion.getByRole('button', { name: 'Employee 01: clock out' }).click();
      const dialog = page.getByRole('dialog', { name: 'Clock out Employee 01' });
      await expect(dialog.getByText(/Clocked in at Dec 16, 1:00 PM/)).toBeVisible();
      await dialog.getByLabel('Day').fill('2026-12-16');
      await dialog.getByLabel('Time').fill('17:00');
      await dialog.getByLabel('Reason').fill('Forgot to clock out; left at 5 PM');
      await capture(page, 'clock-out-dialog', viewport.width);
      await dialog.getByRole('button', { name: 'Clock out' }).click();

      await expect(page.getByText(/Clocked Employee 01 out at Dec 16, 5:00 PM/)).toBeVisible();
      await expect(dialog).toBeHidden();
      expect(clockOuts).toEqual([expect.objectContaining({ clocked_out_at: '2026-12-16T17:00:00+10:00', reason: 'Forgot to clock out; left at 5 PM' })]);
      await expect(boardRegion.getByText('Employee 01')).toHaveCount(0);
      await capture(page, 'clock-out-saved', viewport.width);
    });

    test('Today: a lunch still open ends with the clock-out, unpaid, or paid until reviewed when over the limit', async ({ page }) => {
      await mockSupervisor(page);
      await page.goto('/supervisor/today');
      await page.getByTestId('whos-working-board').getByRole('button', { name: 'Employee 03: clock out' }).click();
      const dialog = page.getByRole('dialog', { name: 'Clock out Employee 03' });
      const note = dialog.getByTestId('clock-out-break-note');
      await dialog.getByLabel('Day').fill('2026-12-17');
      await dialog.getByLabel('Time').fill('10:00');
      await dialog.getByLabel('Reason').fill('Left from lunch; forgot to clock out');
      await expect(note).toHaveText('Their lunch wasn’t ended. It ends at the same time and isn’t paid.');
      await capture(page, 'clock-out-lunch-unpaid', viewport.width);
      await dialog.getByLabel('Day').fill('2026-12-17');
      await dialog.getByLabel('Time').fill('11:00');
      await expect(note).toHaveText(
        'Their lunch wasn’t ended. It ends at the same time. At 2\u00a0h it’s over the company’s 1\u00a0h 30\u00a0min limit, so it stays paid until a reviewer checks it in Review shifts.',
      );
      await expectNoSidewaysScroll(page);
      await capture(page, 'clock-out-lunch-over-limit', viewport.width);
    });

    test('Review shifts: To do counts the cards shown, This week narrows, and the drawer offers Clock out', async ({ page }) => {
      await mockSupervisor(page);
      await page.goto('/supervisor/shifts?status=needs_review');
      const chips = page.getByTestId('review-filter-chips');
      await expect(chips.getByRole('button', { name: /^To do/ })).toContainText('3');
      await expect(page.getByTestId('review-date-chips').getByRole('button', { name: /^This week/ })).toContainText('Dec 13');
      await expectNoSidewaysScroll(page);
      await chips.scrollIntoViewIfNeeded();
      await capture(page, 'review-to-do-and-this-week', viewport.width);

      await page.getByRole('button', { name: /Employee 01's shift$/ }).first().click();
      const drawer = page.getByRole('dialog');
      await expect(drawer.getByRole('button', { name: 'Clock out Employee 01' })).toBeVisible();
      await capture(page, 'review-drawer-clock-out', viewport.width);
    });

    test('P273 Review shifts shows estimates and weekly overtime with every approval control in reach', async ({ page }) => {
      await mockSupervisor(page);
      const estimatedEnd = '2026-12-15T20:00:00+10:00';
      const week = {
        ...cleanWaitingShift.pay_policy,
        workweek: { ...cleanWaitingShift.pay_policy.workweek, workweek_started_on: DATES.workweek_started_on },
      };
      const estimated = reviewShift('301', 'Employee 01', {
        original: { ...cleanWaitingShift.original, ...DATES, clocked_in_at: IN, clocked_out_at: estimatedEnd, worked_seconds: 43_200 },
        effective: { ...cleanWaitingShift.effective, ...DATES, clocked_in_at: IN, clocked_out_at: estimatedEnd, worked_seconds: 43_200 },
        pay_policy: week,
        compensable_time: {
          ...cleanWaitingShift.compensable_time, known_compensable_worked_seconds: 43_200,
          weekly_worked_seconds: 153_000, weekly_overtime_seconds: 9_000,
        },
        auto_closure: {
          id: '51', author: 'system', threshold_hours: 12, original_clocked_in_at: IN,
          closed_at: estimatedEnd, detected_at: '2026-12-15T20:05:00+10:00',
          prior_status: 'working', required_details_missing: false, missing_details: [], period_locked: false,
          reason: 'No clock-out after 12 hours',
        },
      });
      const shift = reviewShift('302', 'Employee 01', {
        clock_subject_id: estimated.clock_subject_id,
        pay_policy: week,
        compensable_time: { ...estimated.compensable_time, known_compensable_worked_seconds: 28_799 },
      });
      await page.route(/\/api\/v1\/supervisor\/timekeeping_reviews(\?.*)?$/, (route) => route.fulfill(json({
        ...workspace([estimated, shift]), review_batches_available: true,
      })));
      await page.goto('/supervisor/shifts');
      const bulk = page.getByTestId('bulk-review-bar');
      await expect(bulk).toBeVisible();
      await page.getByTestId('review-filter-chips').evaluate((node) => node.scrollIntoView({ block: 'start', behavior: 'instant' }));
      await captureTimePages(page, 'review-controls', viewport.width);
      const row = page.getByTestId('shift-row-301');
      await row.evaluate((node) => node.scrollIntoView({ block: 'center', behavior: 'instant' }));
      await captureTimePages(page, 'review-shifts', viewport.width);
      const overflow = await bulk.evaluate((node) => node.scrollWidth - node.clientWidth);
      expect.soft(overflow).toBe(0);
      await expect.soft(row.getByText('Clock-out missing')).toBeVisible({ timeout: 2_000 });
      await expect(page.getByText('42.5 hours this week, 2.5 overtime')).toHaveCount(1);
      await expectNoSidewaysScroll(page);
    });

    test('P273 Team hours calls out estimated totals and exposes all figures', async ({ page }) => {
      await mockSupervisor(page);
      const report = hours('2026-12-10', '2026-12-17');
      const [workerWithEstimate, otherWorker] = report.workers;
      await page.route('**/api/v1/supervisor/timekeeping_workforce_exports?**', (route) => route.fulfill(json({
        ...report,
        workers: [
          { ...workerWithEstimate, totals: { ...workerWithEstimate.totals, approved_hours: '63.15', pending_hours: '12.00' } },
          otherWorker,
        ],
        totals: { ...report.totals, approved_hours: '138.29', pending_hours: '12.00' },
        rows: [{
          shift_id: 301, clock_subject_id: 702, employee_id: 2, worker_name: 'Employee 02',
          review_group: { id: 3, name: 'North Operations' }, work_date: '2026-12-15',
          clocked_in_at: IN, clocked_out_at: '2026-12-15T20:00:00+10:00', corrected: false,
          clock_out_missing: true, review_status: 'pending', counted: true, worked_seconds: 43_200,
        }],
      })));
      await page.goto('/supervisor/hours');
      const figures = page.getByRole('region', { name: 'Totals' });
      await expect(figures).toBeVisible();
      await figures.evaluate((node) => node.scrollIntoView({ block: 'center', behavior: 'instant' }));
      await captureTimePages(page, 'team-hours-totals', viewport.width);
      const byWorker = page.getByRole('table');
      await byWorker.evaluate((node) => node.scrollIntoView({ block: 'start', behavior: 'instant' }));
      await captureTimePages(page, 'team-hours-workers', viewport.width);
      await expect(byWorker.getByText(/Clock-out missing · 12.00 h estimated/)).toBeVisible();
      expect(await byWorker.getByRole('cell').first().evaluate((cell) => getComputedStyle(cell).whiteSpace)).toBe('normal');
      await expect(figures.getByText('Includes 12.00 h of unconfirmed time')).toBeVisible();
      expect(await byWorker.evaluate((node) => node.parentElement!.scrollWidth - node.parentElement!.clientWidth)).toBe(0);
      await expectNoSidewaysScroll(page);
    });

    test('P273 a passed time-off date stays visible with a clear label', async ({ page }) => {
      await mockSupervisor(page, true);
      await page.route('**/api/v1/supervisor/timekeeping_leave_requests?**', (route) => route.fulfill(json({
        company_id: 1, status_filter: 'open', supervisor_view: true, can_resolve_schedule_conflicts: false,
        undo_minutes: 15, leave_types: [], server_time: '2026-12-17T10:00:00+10:00', requests: [{
          id: 1, version: 0, leave_type: 'vacation', leave_type_label: 'Vacation', other_description: null, note: null,
          start_date: '2026-12-16', end_date: '2026-12-16', partial_day: false, day_count: 1,
          starts_at: '2026-12-16T00:00:00+10:00', ends_at: '2026-12-17T00:00:00+10:00',
          status: 'pending', status_label: 'Waiting for review', employee: { id: 1, full_name: 'Employee 01' },
          can_decide: true, self_review_blocked: false, schedule_conflicts: [], history: [],
        }],
      })));
      await page.goto('/supervisor/leave');
      await expect(page.getByText('Employee 01', { exact: true })).toBeVisible();
      await captureTimePages(page, 'passed-time-off', viewport.width);
      await expect(page.getByText('This day has passed')).toBeVisible();
      await expect(page.getByRole('button', { name: 'Approve', exact: true })).toBeEnabled();
    });

    test('Team hours: this and last pay period with their dates, and the rounding note beside the total', async ({ page }) => {
      await mockSupervisor(page);
      await page.goto('/supervisor/hours');
      const thisPeriod = page.getByRole('button', { name: /This pay period/ });
      await expect(thisPeriod).toContainText('Dec 16 – 31, 2026');
      await expect(page.getByRole('button', { name: /Last pay period/ })).toContainText('Dec 1 – 15, 2026');
      await page.getByRole('button', { name: /Last pay period/ }).click();
      await expect(page.getByRole('button', { name: /Last pay period/ })).toHaveAttribute('aria-pressed', 'true');
      await expectNoSidewaysScroll(page);
      await capture(page, 'team-hours-pay-periods', viewport.width);

      const note = page.getByTestId('team-hours-rounding-note');
      await expect(note).toHaveText('Hours are rounded to two decimals per shift and per total.');
      await note.scrollIntoViewIfNeeded();
      await capture(page, 'team-hours-total-rounding', viewport.width);
    });
  });
}
