import { mkdirSync } from 'node:fs';
import { expect, test, type Page } from '@playwright/test';
import type { TimekeepingShiftReviewItem } from '../src/services/timekeeping-reviews';
import type { WhosWorkingBoardData, WhosWorkingShiftRow } from '../src/services/timekeeping-today';
import { cleanWaitingShift, mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// WG-Fix-2, supervisor and staff side of the W-G walkthrough, at phone (390px) and desktop (1280px):
// - an organization admin outside every review group still gets the Time lock card on Review shifts;
// - two "worked during lunch" reports show one badge that counts down and clears as lunches are paid;
// - Save & approve keeps the reviewer's place in the queue;
// - Today and Review shifts say Lunch and Short break (or the company's own name), like Phone and Kiosk.
// Every API call is mocked with fictional people and a demo company.
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under docs/evidence/wg-fix2-supervisor-review/.
const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 800 },
];
const EVIDENCE_DIR = '../docs/evidence/wg-fix2-supervisor-review';
const NOT_IN_GROUP = 'You are not assigned to any timekeeping review group for this company.';

const json = (body: unknown, status = 200) => ({ status, contentType: 'application/json', body: JSON.stringify(body) });

async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  mkdirSync(EVIDENCE_DIR, { recursive: true });
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage: false });
}

const workspace = (shifts: TimekeepingShiftReviewItem[]) => ({
  company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 0,
  assigned_review_groups: [{ id: 3, name: 'North Operations', code: 'NORTH', status: 'active' }],
  summary: {
    total_shifts: shifts.length,
    pending_count: shifts.filter((s) => s.current_review_status === 'pending').length,
    approved_count: shifts.filter((s) => s.current_review_status === 'approved').length,
    denied_count: 0, needs_correction_count: 0,
    exceptions_count: shifts.filter((s) => s.has_exceptions).length, overtime_flagged_count: 0,
  },
  shifts, cutoff_controls_enabled: false, can_correct_locked_time: true, pagination: { next_cursor: null },
});

// --- Two reported lunches on one shift --------------------------------------------------------
const lunchBreak = (id: string, start: string, end: string) => ({
  id, break_type: 'unpaid_meal', break_type_label: 'Lunch', status: 'completed', paid: false, qualifying_unpaid_meal: true,
  started_at: start, ended_at: end, duration_seconds: 1800, notes: null,
});
const restBreak = {
  id: '79', break_type: 'paid_rest', break_type_label: null, status: 'completed', paid: true, qualifying_unpaid_meal: false,
  started_at: '2026-12-05T10:00:00+10:00', ended_at: '2026-12-05T10:10:00+10:00', duration_seconds: 600, notes: null,
};
const lunches = [lunchBreak('77', '2026-12-05T11:30:00+10:00', '2026-12-05T12:00:00+10:00'), lunchBreak('78', '2026-12-05T15:00:00+10:00', '2026-12-05T15:30:00+10:00')];
const report = (id: string, at: string) => ({
  id, exception_type: 'meal_interruption_report' as const, authority_kind: 'worker_report' as const, capture_channel: 'phone' as const,
  work_date: '2026-12-05', related_shift_id: null, worker_consented: true, employer_consented: false, extraordinary_emergency: false,
  reason: 'Worked during lunch', evidence_summary: `Worker says they worked during their ${at} lunch.`,
  recorded_at: '2026-12-05T16:40:00+10:00', actor_user_id: 22, actor_name: 'Ben Santos',
});
const lunchShift = (paid: [boolean, boolean], revision: number): TimekeepingShiftReviewItem => ({
  ...cleanWaitingShift,
  has_exceptions: true,
  breaks: [restBreak, ...lunches],
  exceptions: [report('1039', '11:30 AM'), report('1040', '3:00 PM')],
  lunch_paid_sources: lunches.map((brk, index) => ({
    break_id: brk.id, label: 'Lunch', started_at: brk.started_at, ended_at: brk.ended_at, duration_seconds: 1800,
    meal_relief_source: 'company_policy', marked_paid: paid[index],
    worker_report: { id: index === 0 ? '1039' : '1040', recorded_at: '2026-12-05T16:40:00+10:00', capture_channel: 'phone', status: paid[index] ? 'resolved_paid' : 'waiting' },
  })),
  effective: { ...cleanWaitingShift.effective, corrected: revision > 0, worked_meal_break_ids: lunches.filter((_, i) => paid[i]).map((brk) => brk.id) },
  source_revision: { ...cleanWaitingShift.source_revision, correction_revision: revision, revision_token: `s103:c${revision}:d0` },
});

// --- Today board --------------------------------------------------------------------------------
const worker = (id: number, over: Partial<WhosWorkingShiftRow> = {}): WhosWorkingShiftRow => ({
  employee_id: id, full_name: `Employee ${String(id).padStart(2, '0')}`, shift_id: `50${id}`, status: 'on_break',
  clocked_in_at: '2026-12-17T08:00:00+10:00', elapsed_seconds: 7200, worked_seconds_so_far: 6900, on_break_since: '2026-12-17T09:50:00+10:00',
  break_elapsed_seconds: 600, break_type: 'unpaid_meal', work_category_id: '10', work_category_name: 'Line cook', site_name: 'Main kitchen',
  stale: false, stale_reason: null, attendance: null, ...over,
});
const board: WhosWorkingBoardData = {
  company_id: 1, timezone: 'Pacific/Guam', as_of: '2026-12-17T10:00:00+10:00', work_date: '2026-12-17', review_groups_assigned: true,
  working: [
    worker(1),
    worker(2, { break_type: 'paid_rest', on_break_since: '2026-12-17T09:55:00+10:00', break_elapsed_seconds: 300 }),
    worker(3, { break_type: 'unpaid_meal', break_type_label: 'Dinner', work_category_name: 'Front of house' }),
  ],
  scheduled_not_clocked_in: [],
  summary: { total_clocked_in: 3, working_count: 0, on_break_count: 3, stale_count: 0, starting_count: 0, late_count: 0, missed_count: 0, upcoming_count: 0 },
};

for (const viewport of VIEWPORTS) {
  test.describe(`WG-Fix-2 supervisor review at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
      await page.emulateMedia({ colorScheme: 'light' });
    });

    test('an organization admin outside every review group reaches Time lock and locks dates; shifts stay hidden', async ({ page }) => {
      let locks: unknown[] = [];
      await mockPhoneLayoutApi(page);
      await page.route('**/api/v1/auth/me', (route) => route.fulfill(json({
        user: {
          id: 3, email: 'admin@example.test', name: 'Demo Admin', role: 'org_admin', organization_id: 1, organization_name: 'Example Firm',
          company_id: 1, company_name: 'Demo Bakery Co', home_company_id: 1, assigned_company_ids: [1],
          capabilities: ['payroll_operations', 'manage_organization', 'manage_client_configuration', 'manage_client_administration'],
        },
        roles: { staff: true, client: false, employee_links_count: 0 },
        entitlements: { organization_modules: [] },
      })));
      await page.route('**/api/v1/companies', (route) => route.fulfill(json({
        companies: [{
          id: 1, name: 'Demo Bakery Co', active: true, pay_frequency: 'biweekly', active_employees: 2, total_employees: 3, payroll_environment: 'live',
          phone_clock_on: true, timekeeping_used: true, can_lock_time: false,
          client_capabilities: ['manage_client_configuration', 'manage_employee_status', 'manage_time_tracking_lock'],
        }],
        current_company_id: 1, can_switch_company: false, can_manage_clients: true,
      })));
      await page.route((url) => url.pathname.endsWith('/api/v1/admin/timekeeping_reviews'), (route) =>
        route.fulfill(json({ error: NOT_IN_GROUP, code: 'reviewer_scope_required' }, 403)));
      await page.route('**/api/v1/admin/timekeeping_cutoff', (route) => route.fulfill(json({ error: 'Not found' }, 404)));
      await page.route('**/api/v1/admin/timekeeping_period_locks**', (route) => {
        if (route.request().method() === 'POST') {
          const body = route.request().postDataJSON() as { starts_on: string; ends_on: string; reason: string };
          const lock = {
            id: '31', starts_on: body.starts_on, ends_on: body.ends_on, status: 'locked', lock_reason: body.reason, locked_at: '2026-12-16T10:00:00+10:00',
            locked_by: 'Demo Admin', locked_by_kind: 'cornerstone', unlock_reason: null, unlocked_at: null, unlocked_by: null, unlocked_by_kind: null,
          };
          locks = [lock];
          return route.fulfill(json({ lock }, 201));
        }
        return route.fulfill(json({ company_id: 1, timezone: 'Pacific/Guam', can_lock: true, can_unlock: true, can_correct_locked_time: true, locks }));
      });

      await page.goto('/companies/1/timekeeping-lock');
      await expect(page).toHaveURL(/\/companies\/1\/timekeeping-review$/);
      await expect(page.getByRole('heading', { level: 1, name: 'Review shifts' })).toBeVisible();
      await expect(page.getByText(/You can still lock its time below/)).toBeVisible();
      const card = page.getByTestId('time-lock-panel');
      await expect(card).toBeVisible();
      await expect(page.getByRole('region', { name: 'Shift summary' })).toHaveCount(0);
      await capture(page, '01-org-admin-time-lock', viewport.width);

      await card.getByRole('button', { name: 'Lock dates' }).click();
      await card.getByLabel('Lock from').fill('2026-12-01');
      await card.getByLabel('Lock through').fill('2026-12-15');
      await card.getByLabel('Lock reason').fill('Shifts checked');
      await card.getByRole('button', { name: 'Lock these dates' }).click();
      await expect(card.getByText('Dec 1 – 15, 2026 is locked.')).toBeVisible();
      await expect(card.getByRole('button', { name: 'Unlock Dec 1 – 15, 2026' })).toBeVisible();
      const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
      expect(overflow).toBeLessThanOrEqual(0);
      await card.scrollIntoViewIfNeeded();
      await capture(page, '02-org-admin-dates-locked', viewport.width);
    });

    test('two reported lunches show one badge that counts down and clears as each is marked paid', async ({ page }) => {
      let paid: [boolean, boolean] = [false, false];
      let revision = 0;
      await mockPhoneLayoutApi(page);
      await page.route('**/api/v1/admin/timekeeping_reviews/batches', (route) => route.fulfill(json({ batches: [] })));
      await page.route((url) => url.pathname.endsWith('/api/v1/admin/timekeeping_reviews'), (route) =>
        route.fulfill(json(workspace([lunchShift(paid, revision)]))));
      await page.route('**/api/v1/admin/timekeeping_reviews/shifts/103', (route) =>
        route.fulfill(json({ shift: { ...lunchShift(paid, revision), history: [] }, can_correct_locked_time: true })));
      await page.route('**/api/v1/admin/timekeeping_reviews/shifts/103/lunch_paid', (route) => {
        const { break_id: breakId } = route.request().postDataJSON() as { break_id: string };
        paid = breakId === '77' ? [true, paid[1]] : [paid[0], true];
        revision += 1;
        return route.fulfill(json({ action: 'correct_shift', correction: { id: String(revision) }, shift: lunchShift(paid, revision) }, 201));
      });

      await page.goto('/companies/1/timekeeping-review');
      const row = page.getByTestId('shift-row-103');
      await expect(row.getByText(/^Worked during lunch/)).toHaveText(['Worked during lunch (2)']);
      // The card names breaks the way the worker's phone does.
      await expect(row.getByText(/Short break · Paid \(10m\)/)).toBeVisible();
      await expect(row.getByText(/Meal break|Rest break/)).toHaveCount(0);
      await row.scrollIntoViewIfNeeded();
      await capture(page, '03-one-badge-two-reports', viewport.width);

      await page.getByRole('button', { name: /^(Review|Fix) Ben Santos's shift$/ }).click();
      const dialog = page.getByRole('dialog');
      const flags = dialog.getByTestId('shift-flag-badges');
      await expect(flags.getByText(/^Worked during lunch/)).toHaveText(['Worked during lunch (2)']);
      await dialog.locator('[data-lunch-break="77"]').getByRole('button', { name: 'Mark lunch paid (worked)' }).click();
      await expect(flags.getByText(/^Worked during lunch/)).toHaveText(['Worked during lunch']);
      await flags.scrollIntoViewIfNeeded();
      await capture(page, '04-drawer-one-left-after-paid', viewport.width);

      await dialog.locator('[data-lunch-break="78"]').getByRole('button', { name: 'Mark lunch paid (worked)' }).click();
      await expect(flags.getByText(/^Worked during lunch/)).toHaveCount(0);
      await expect(row.getByText(/^Worked during lunch/)).toHaveCount(0);
      await flags.scrollIntoViewIfNeeded();
      await capture(page, '05-drawer-badge-cleared', viewport.width);
    });

    for (const filter of ['all', 'waiting'] as const) {
      test(`Save & approve keeps the reviewer's place in a long queue (${filter}, slow reload)`, async ({ page }) => {
        const queue = Array.from({ length: 14 }, (_, index) => {
          const id = String(201 + index);
          return {
            ...cleanWaitingShift,
            id,
            clock_subject_id: `6${id}`,
            employee: { id: 300 + index, full_name: `Employee ${String(index + 1).padStart(2, '0')}`, status: 'active' as const },
            source_revision: { ...cleanWaitingShift.source_revision, shift_id: id, revision_token: `s${id}:c0:d0` },
          };
        });
        let current: TimekeepingShiftReviewItem[] = queue;
        let decided = false;
        await mockPhoneLayoutApi(page);
        await page.route('**/api/v1/admin/timekeeping_reviews/batches', (route) => route.fulfill(json({ batches: [] })));
        await page.route((url) => url.pathname.endsWith('/api/v1/admin/timekeeping_reviews'), async (route) => {
          const status = new URL(route.request().url()).searchParams.get('status');
          const listed = status === 'pending' ? current.filter((s) => s.current_review_status === 'pending') : current;
          // The reload after the save takes 200 ms, longer than the drawer's 120 ms exit.
          if (decided) await new Promise((resolve) => setTimeout(resolve, 200));
          await route.fulfill(json(workspace(listed)));
        });
        await page.route(/\/api\/v1\/admin\/timekeeping_reviews\/shifts\/2\d\d$/, (route) => {
          const id = new URL(route.request().url()).pathname.split('/').pop();
          return route.fulfill(json({ shift: { ...current.find((s) => s.id === id), history: [] }, can_correct_locked_time: true }));
        });
        await page.route(/\/api\/v1\/admin\/timekeeping_reviews\/shifts\/2\d\d\/decisions$/, (route) => {
          const id = new URL(route.request().url()).pathname.split('/')[6];
          const base = current.find((s) => s.id === id)!;
          const updated = {
            ...base, current_review_status: 'approved' as const,
            source_revision: { ...base.source_revision, decision_number: 1, revision_token: `s${id}:c0:d1` },
          };
          current = current.map((s) => (s.id === id ? updated : s));
          decided = true;
          return route.fulfill(json({
            action: 'decide_shift',
            decision: {
              id: `9${id}`, shift_id: id, decision_number: 1, supersedes_decision_id: null, shift_correction_id: null, target_source_revision: 0,
              review_group_id: 3, actor_user_id: 3, actor_name: 'Demo Owner', review_status: 'approved', overtime_authorization_status: 'not_applicable',
              compensable_worked_seconds: 28800, reason: null, decided_at: '2026-12-05T19:00:00+10:00', metadata: {},
            },
            shift: updated,
          }, 201));
        });

        await page.goto(filter === 'waiting' ? '/companies/1/timekeeping-review?status=pending' : '/companies/1/timekeeping-review');
        const target = page.getByRole('button', { name: "Fix Employee 11's shift" });
        await target.scrollIntoViewIfNeeded();
        const scrollTop = () => page.evaluate(() => Math.max(window.scrollY, document.querySelector('main')?.scrollTop ?? 0));
        const before = await scrollTop();
        expect(before).toBeGreaterThan(200);
        await target.focus();
        await target.click();
        const dialog = page.getByRole('dialog');
        await dialog.getByRole('button', { name: 'Save & approve' }).click();
        await expect(dialog).toHaveCount(0);
        // Mid-reload: the rows stay mounted, so the page keeps its height.
        await expect(page.getByText('Loading shifts…')).toHaveCount(0);
        expect(Math.abs((await scrollTop()) - before)).toBeLessThan(120);
        await expect(page.getByText(/Approved Employee 11's shift/)).toBeVisible();
        if (filter === 'waiting') {
          await expect(page.getByRole('button', { name: "Fix Employee 11's shift" })).toHaveCount(0);
          await expect(page.getByRole('heading', { level: 1, name: 'Review shifts' })).toBeFocused();
        } else {
          await page.waitForTimeout(400);
          await expect(page.getByRole('button', { name: "Details for Employee 11's shift" })).toBeFocused();
        }
        expect(Math.abs((await scrollTop()) - before)).toBeLessThan(120);
      });
    }

    test("Today names breaks Lunch, Short break or the company's own name", async ({ page }) => {
      await mockPhoneLayoutApi(page);
      await page.route('**/api/v1/admin/timekeeping_today', (route) => route.fulfill(json({
        company_id: 1, scope: 'staff', timezone: 'Pacific/Guam', as_of: board.as_of, work_date: board.work_date, review_groups_assigned: true,
        attention_count: 0, attention_items: [], categories: [], whos_working: board,
      })));
      await page.route('**/api/v1/admin/timekeeping_today/whos_working', (route) => route.fulfill(json(board)));

      await page.goto('/companies/1/timekeeping-today');
      const breaks = page.getByRole('list', { name: 'On break' });
      await expect(breaks.getByText(/^Lunch since /)).toBeVisible();
      await expect(breaks.getByText(/^Short break since /)).toBeVisible();
      await expect(breaks.getByText(/^Dinner since /)).toBeVisible();
      await expect(page.getByText(/Meal break|Rest break/)).toHaveCount(0);
      await breaks.scrollIntoViewIfNeeded();
      await capture(page, '06-today-break-names', viewport.width);
    });
  });
}
