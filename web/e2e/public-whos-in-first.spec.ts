import { mkdirSync } from 'node:fs';
import { expect, test, type Locator, type Page } from '@playwright/test';
import type { TodayAttentionItem, WhosWorkingBoardData, WhosWorkingScheduledRow, WhosWorkingShiftRow } from '../src/services/timekeeping-today';
import { cleanWaitingShift, mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// Who's clocked in comes first, then what needs a decision, with same-size buttons in every row.
// Every API call is mocked with made-up "Employee 01"-style workers.
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under evidence/whos-in-first/.

const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 720 },
];
const EVIDENCE_DIR = '../evidence/whos-in-first';

const json = (body: unknown) => ({ contentType: 'application/json', body: JSON.stringify(body) });

const worker = (id: number, over: Partial<WhosWorkingShiftRow> = {}): WhosWorkingShiftRow => ({
  employee_id: id, full_name: `Employee ${String(id).padStart(2, '0')}`, shift_id: `50${id}`, status: 'working',
  clocked_in_at: '2026-12-17T08:00:00+10:00', elapsed_seconds: 7200, worked_seconds_so_far: 7200, on_break_since: null,
  break_elapsed_seconds: null, break_type: null, work_category_id: '10', work_category_name: 'Line cook', site_name: 'Main kitchen',
  stale: false, stale_reason: null, attendance: null, ...over,
});

const scheduled = (id: number, state: WhosWorkingScheduledRow['state'], startHour: string): WhosWorkingScheduledRow => ({
  employee_id: id, full_name: `Employee ${String(id).padStart(2, '0')}`, state,
  scheduled_shift: {
    id: String(id), work_date: '2026-12-17', starts_at: `2026-12-17T${startHour}:00:00+10:00`, ends_at: '2026-12-17T20:00:00+10:00', duration_seconds: 28800,
  },
});

const board: WhosWorkingBoardData = {
  company_id: 1, timezone: 'Pacific/Guam', as_of: '2026-12-17T10:00:00+10:00', work_date: '2026-12-17', review_groups_assigned: true,
  working: [
    worker(1), worker(2, { work_category_name: 'Front of house' }), worker(3), worker(4),
    worker(5, { status: 'on_break', on_break_since: '2026-12-17T09:45:00+10:00', break_elapsed_seconds: 900, break_type: 'unpaid_meal' }),
  ],
  scheduled_not_clocked_in: [scheduled(6, 'late', '09'), scheduled(7, 'upcoming', '12')],
  summary: { total_clocked_in: 5, working_count: 4, on_break_count: 1, stale_count: 0, starting_count: 0, late_count: 1, missed_count: 0, upcoming_count: 1 },
};

const item = (category: TodayAttentionItem['category'], title: string, count: number, summary: string, label: string, path: string,
  severity: TodayAttentionItem['severity'] = 'warning'): TodayAttentionItem => ({
  category, title, count, severity, summary, review_path: path, review_label: label, details: {},
});

const attention = (review: string): TodayAttentionItem[] => [
  item('pending_time_and_overtime', 'Pending time and overtime', 3, '3 shifts awaiting approval · 1 overtime item pending', 'Review shifts', `${review}?status=pending`, 'critical'),
  item('locked_pins', 'Locked PINs', 1, '1 worker with a locked kiosk PIN', 'Unlock PINs', review),
  item('missing_work_categories', 'Missing work categories', 2, '2 shifts missing a work category', 'Review work details', review),
  item('open_clocks', 'Open clocks', 5, '5 workers clocked in (1 on break)', "Open Who's Working", review, 'info'),
];

const today = (scope: 'staff' | 'supervisor', review: string) => ({
  company_id: 1, scope, timezone: 'Pacific/Guam', as_of: board.as_of, work_date: board.work_date, review_groups_assigned: true,
  attention_count: 11, attention_items: attention(review), categories: attention(review), whos_working: board,
});

async function mockSupervisor(page: Page): Promise<void> {
  await mockPhoneLayoutApi(page);
  await page.route('**/api/v1/auth/me', (route) => route.fulfill(json({
    user: { id: 4, email: 'supervisor@example.test', name: 'Demo Supervisor', role: 'time_supervisor', organization_id: 1, company_id: 1, company_name: 'Demo Bakery Co', capabilities: [] },
  })));
  await page.route('**/api/v1/supervisor/context', (route) => route.fulfill(json({
    user: { id: 4, name: 'Demo Supervisor', email: 'supervisor@example.test' },
    // The shape of a real client with only the phone clock on: Today is open, the Phase 3 pages are not.
    companies: [{ id: 1, name: 'Demo Bakery Co', demo: false, leave_requests_available: false, today_available: true, statements_available: false }],
    employee_app_url: null,
  })));
  await page.route('**/api/v1/supervisor/today', (route) => route.fulfill(json(today('supervisor', '/supervisor'))));
  await page.route('**/api/v1/supervisor/whos_working', (route) => route.fulfill(json(board)));
}

async function mockBoards(page: Page): Promise<void> {
  await page.route('**/api/v1/admin/timekeeping_today', (route) => route.fulfill(json(today('staff', '/companies/1/timekeeping-review'))));
  await page.route('**/api/v1/admin/timekeeping_today/whos_working', (route) => route.fulfill(json(board)));
  await page.route('**/api/v1/client/timekeeping_team/whos_working', (route) => route.fulfill(json(board)));
}

async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  mkdirSync(EVIDENCE_DIR, { recursive: true });
  await page.waitForTimeout(400);
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png` });
}

async function boxes(locator: Locator): Promise<{ x: number; y: number; width: number; height: number }[]> {
  return locator.evaluateAll((nodes) => nodes.map((node) => {
    const { x, y, width, height } = node.getBoundingClientRect();
    return { x: Math.round(x), y: Math.round(y), width: Math.round(width), height: Math.round(height) };
  }));
}

async function expectSameSize(locator: Locator, minCount: number): Promise<void> {
  const found = await boxes(locator);
  expect(found.length).toBeGreaterThanOrEqual(minCount);
  expect(new Set(found.map((box) => box.height)).size, JSON.stringify(found)).toBe(1);
  expect(new Set(found.map((box) => box.width)).size, JSON.stringify(found)).toBe(1);
}

async function expectAbove(page: Page, first: Locator, second: Locator): Promise<void> {
  await expect(first).toBeVisible();
  await expect(second).toBeVisible();
  const [top] = await boxes(first);
  const [below] = await boxes(second);
  expect(top.y + top.height).toBeLessThanOrEqual(below.y);
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
}

for (const viewport of VIEWPORTS) {
  test.describe(`at ${viewport.width}x${viewport.height}`, () => {
    test.use({ viewport });

    test('staff Today shows who is in above what needs attention, with equal buttons', async ({ page }) => {
      await mockPhoneLayoutApi(page);
      await mockBoards(page);
      await page.goto('/companies/1/timekeeping-today');
      const whosWorking = page.getByTestId('whos-working-board');
      await expectAbove(page, whosWorking, page.getByTestId('today-attention'));
      await expectAbove(page, page.getByTestId('today-attention'), page.getByRole('region', { name: 'Also checked' }));
      await expect(page.locator('main').getByRole('heading', { level: 2 })).toHaveText(["Who's working", 'Needs your attention', 'Also checked']);
      await capture(page, 'staff-today', viewport.width);

      // The counts are readable without scrolling.
      const [counts] = await boxes(whosWorking.locator('dl'));
      expect(counts.y + counts.height).toBeLessThanOrEqual(viewport.height);

      const actions = page.getByTestId('today-attention-action');
      await expect(actions).toHaveCount(3);
      await expectSameSize(actions, 3);
      const tiles = page.getByTestId('today-area-tile');
      // Only what isn't already listed under Needs your attention.
      await expectSameSize(tiles, 1);
      for (const tile of await boxes(tiles)) expect(tile.height).toBeGreaterThanOrEqual(44);
      await actions.last().scrollIntoViewIfNeeded();
      await capture(page, 'staff-today-attention', viewport.width);
    });

    test('a supervisor lands on Today and opens waiting shifts from it', async ({ page }) => {
      await mockSupervisor(page);
      await page.route('**/api/v1/supervisor/timekeeping_reviews**', (route) => route.fulfill(json({
        company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 0, assigned_review_groups: [],
        summary: { total_shifts: 1, pending_count: 1, approved_count: 0, denied_count: 0, needs_correction_count: 0, exceptions_count: 0, overtime_flagged_count: 0 },
        shifts: [cleanWaitingShift], cutoff_controls_enabled: false, can_correct_locked_time: false, pagination: { next_cursor: null },
      })));
      await page.goto('/supervisor');
      await expect(page).toHaveURL(/\/supervisor\/today$/);
      await expectAbove(page, page.getByTestId('whos-working-board'), page.getByTestId('today-attention'));
      await capture(page, 'supervisor-today', viewport.width);

      await page.getByTestId('today-attention-action').first().click();
      await expect(page).toHaveURL(/\/supervisor\/shifts\?status=pending$/);
      await expect(page.getByTestId('whos-in-now-strip')).toContainText('4 working · 1 on break · 1 late or not in');
      await page.getByRole('link', { name: 'See everyone' }).click();
      await expect(page).toHaveURL(/\/supervisor\/today$/);
    });

    test('Review shifts shows who is in first and one button shape in every row and the fix drawer', async ({ page }) => {
      await mockPhoneLayoutApi(page);
      await mockBoards(page);
      await page.goto('/companies/1/timekeeping-review');
      const strip = page.getByTestId('whos-in-now-strip');
      await expect(strip).toContainText('4 working · 1 on break · 1 late or not in');
      await expectAbove(page, strip, page.getByTestId('review-filter-chips'));
      await capture(page, 'review-shifts', viewport.width);

      const rowActions = page.getByTestId('shift-row-actions');
      await expectSameSize(rowActions, 3);
      await expectSameSize(rowActions.getByRole('button'), 4);
      // The drawer button sits in the same place whether or not the row can be approved in one tap.
      const drawerButtons = await boxes(rowActions.locator('button:last-child'));
      expect(new Set(drawerButtons.map((box) => box.x)).size).toBe(1);
      await rowActions.last().scrollIntoViewIfNeeded();
      await capture(page, 'review-shifts-rows', viewport.width);

      await page.getByRole('button', { name: "Review Ana Cruz's shift" }).click();
      const drawer = page.getByTestId('shift-fix-drawer');
      await expect(drawer.getByLabel('Clock in', { exact: true })).toBeVisible();
      // It opens growing from 98% (.dialog-panel), when a 44px control measures 43; measure once it's still.
      await drawer.evaluate(async (element) => {
        await Promise.all((element.closest('.dialog-panel')?.getAnimations() ?? []).map((animation) => animation.finished));
      });
      const controls = await boxes(drawer.locator('button:visible, select:visible, input:visible:not([type=checkbox]):not([type=radio])'));
      expect(controls.length).toBeGreaterThan(5);
      expect(new Set(controls.map((box) => box.height)), JSON.stringify(controls)).toEqual(new Set([44]));
      await capture(page, 'fix-drawer', viewport.width);
    });

    test('a client manager sees who is in now at the top of their time review', async ({ page }) => {
      await mockPhoneLayoutApi(page, true);
      await mockBoards(page);
      await page.goto('/companies/1/timekeeping-review');
      const section = page.getByTestId('whos-working-board');
      await expect(section.getByRole('heading', { level: 2, name: "Who's in now" })).toBeVisible();
      await expectAbove(page, section, page.getByTestId('review-filter-chips'));
      await capture(page, 'client-review', viewport.width);
    });
  });
}
