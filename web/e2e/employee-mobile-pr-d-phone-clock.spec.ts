import { expect, test, type Page, type Route } from '@playwright/test';
import { context, employeeBaseUrl, json, mockEmployeeApi, signIn, tenantQuery } from './employee-fixtures';

// PR-D phone clock fixes at 390px and 1280px: a first-time worker starts on
// their primary site (#14), every clock-out asks once (#8), Recent shifts
// shows each work category a shift switched through (#7), and the meal and
// long-day note is in plain words (#15). Every call is mocked with fictional
// data. Set E2E_SCREENSHOT_DIR to save screenshots.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
test.use({ baseURL: employeeBaseUrl, viewport: { width: 390, height: 844 }, deviceScaleFactor: 2, timezoneId: 'Pacific/Guam' });

async function snap(page: Page, name: string): Promise<void> {
  if (!screenshotDir) return;
  const width = page.viewportSize()?.width ?? 390;
  // Back to the top, so the full-page capture never stitches the nav mid-page.
  await page.evaluate(() => {
    window.scrollTo(0, 0);
    document.getElementById('emp-main')?.scrollTo(0, 0);
  });
  const grow = await page.addStyleTag({ content: '.emp-shell{height:auto!important}.emp-main{overflow:visible!important}.emp-shell{position:relative!important}.emp-nav{position:absolute!important}' });
  await page.screenshot({ path: `${screenshotDir}/${width}-${name}.png`, fullPage: true });
  await grow.evaluate((node) => node.remove());
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  const fits = await page.evaluate(() => {
    const main = document.getElementById('emp-main');
    return document.documentElement.scrollWidth <= window.innerWidth && (!main || main.scrollWidth <= main.clientWidth);
  });
  expect(fits).toBe(true);
}

async function expectTapTargets(page: Page, selector: string): Promise<void> {
  const heights = await page.locator(selector).evaluateAll((nodes) => nodes.map((node) => node.getBoundingClientRect().height));
  expect(heights.length).toBeGreaterThan(0);
  for (const height of heights) expect(height).toBeGreaterThanOrEqual(44);
}

const sites = [
  { id: '101', name: 'Harbor Kitchen', code: 'HK', timezone: 'Pacific/Guam', is_primary: false },
  { id: '102', name: 'Main Line', code: 'ML', timezone: 'Pacific/Guam', is_primary: true },
];
const categories = ['Prep line', 'Dish station', 'Grill', 'Fryer', 'Expo', 'Front counter', 'Catering'].map((name, i) => ({
  id: String(201 + i), name, code: `C${i}`,
}));
const workChoices = { assignment_version: 3, allowed_sites: sites, allowed_work_categories: categories };

function shift(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    id: '801', status: 'working', timezone: 'Pacific/Guam',
    clocked_in_at: '2026-12-07T08:00:00+10:00', clocked_out_at: null,
    clock_in_work_date: '2026-12-07', clock_out_work_date: null, workweek_started_on: '2026-12-06',
    crosses_midnight: false, worked_seconds: null, paid_break_seconds: 0, unpaid_break_seconds: 0, active_break: null,
    work_choice: {
      id: '1', shift_id: '801', punch_id: '1', worker_assignment_id: '1', assignment_version: 3,
      site_id: '102', site_name: 'Main Line', site_status: 'active',
      work_category_id: '201', work_category_name: 'Prep line', work_category_status: 'active',
      recorded_at: '2026-12-07T08:00:00+10:00', work_date: '2026-12-07', timezone: 'Pacific/Guam',
    },
    work_category_switches: [],
    punches: [{ id: '9801', punch_type: 'clock_in', capture_channel: 'phone', occurred_at: '2026-12-07T08:00:00+10:00', work_date: '2026-12-07', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam' }],
    breaks: [], exceptions: [], recoveries: [],
    ...overrides,
  };
}

const switchedYesterday = shift({
  id: '790', status: 'completed', clocked_in_at: '2026-12-06T08:00:00+10:00', clocked_out_at: '2026-12-06T16:00:00+10:00',
  clock_in_work_date: '2026-12-06', clock_out_work_date: '2026-12-06', worked_seconds: 28800,
  punches: [
    { id: '9701', punch_type: 'clock_in', capture_channel: 'phone', occurred_at: '2026-12-06T08:00:00+10:00', work_date: '2026-12-06', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam' },
    { id: '9702', punch_type: 'clock_out', capture_channel: 'phone', occurred_at: '2026-12-06T16:00:00+10:00', work_date: '2026-12-06', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam' },
  ],
  work_category_switches: [
    { id: '9', sequence_number: 1, from_work_category_name: 'Prep line', to_work_category_id: '202', to_work_category_name: 'Dish station', switched_at: '2026-12-06T11:30:00+10:00', capture_channel: 'phone' },
  ],
});

async function mockClock(page: Page, now: string, state: Record<string, unknown>): Promise<void> {
  await page.clock.setFixedTime(new Date(now));
  await mockEmployeeApi(page, { context: { ...context, features: { ...context.features, phone_clock: true } } });
  await page.route('**/api/v1/employee/clock**', async (route: Route) => {
    const path = new URL(route.request().url()).pathname.replace(/^.*\/api\/v1/, '');
    if (path === '/employee/clock') {
      return json(route, {
        can_clock: true, timezone: 'Pacific/Guam', server_now: now, local_date: '2026-12-07',
        break_types: ['paid_rest', 'unpaid_meal'], rest_break_minutes: 10, minimum_unpaid_meal_minutes: 30, meal_relief_question: true,
        work_choices: workChoices, recent_shifts: [], ...state,
      });
    }
    return route.fulfill({ status: 404 });
  });
}

for (const width of [390, 1280]) {
  test.describe(`PR-D phone clock fixes at ${width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
      await signIn(page);
    });

    test('a first-time worker with a list of categories starts on their primary site (#14)', async ({ page }) => {
      await mockClock(page, '2026-12-07T07:55:00+10:00', { status: 'clocked_out', active_shift: null });
      await page.goto(`/clock?${tenantQuery}`);
      await expect(page.getByRole('combobox', { name: 'Site' })).toHaveValue('102');
      await expect(page.getByRole('combobox', { name: 'Work category' })).toHaveValue('');
      await expect(page.getByTestId('clock-work-chips')).toHaveCount(0);
      await expect(page.getByTestId('clock-partial-choice')).toContainText('Pick a work category too');
      await expectTapTargets(page, 'select.emp-input');
      await expectNoSidewaysScroll(page);
      await snap(page, 'pr-d-01-primary-site-default');
      await page.getByRole('combobox', { name: 'Work category' }).selectOption('202');
      await expect(page.getByRole('button', { name: 'Clock in' })).toBeEnabled();
    });

    test('a normal-length shift asks once before clocking out (#8)', async ({ page }) => {
      const active = shift();
      await mockClock(page, '2026-12-07T12:30:00+10:00', { status: 'working', active_shift: active, recent_shifts: [active] });
      await page.goto(`/clock?${tenantQuery}`);
      await page.getByRole('button', { name: 'Clock out' }).click();
      const check = page.getByRole('alertdialog');
      await expect(check).toHaveAttribute('data-check-kind', 'normal');
      await expect(check).toContainText('Clock out now?');
      await expect(check).toContainText("You've worked 4h 30m on this shift.");
      await expectTapTargets(page, '[data-testid="clock-stop-check"] .emp-btn');
      await expectNoSidewaysScroll(page);
      await snap(page, 'pr-d-02-clock-out-confirm');
      await check.getByRole('button', { name: 'Keep working' }).click();
      await expect(page.getByRole('alertdialog')).toHaveCount(0);
    });

    test('Recent shifts shows switched work and a plain meal or long-day note (#7, #15)', async ({ page }) => {
      await mockClock(page, '2026-12-07T07:55:00+10:00', { status: 'clocked_out', active_shift: null, recent_shifts: [switchedYesterday] });
      await page.goto(`/clock?${tenantQuery}`);
      const list = page.getByRole('list', { name: 'Recent shifts' });
      const line = list.getByTestId('shift-work-line');
      await expect(line).toContainText('Main Line · Prep line → Dish station');
      await expect(line).toContainText('Changed work at 11:30 AM');
      const note = list.getByRole('button', { name: 'Add a skipped-lunch or long-day note' });
      await expect(note).toBeVisible();
      await expect(page.getByText(/Document waiver|split-shift exception/)).toHaveCount(0);
      await expectTapTargets(page, 'ul[aria-label="Recent shifts"] button');
      await expectNoSidewaysScroll(page);
      await snap(page, 'pr-d-03-recent-shifts-switches');
      await note.click();
      const form = page.getByRole('form', { name: 'Skipped lunch or long-day note' });
      await expect(form.getByRole('button', { name: 'Save note' })).toBeVisible();
      await expectNoSidewaysScroll(page);
      await snap(page, 'pr-d-04-meal-note-form');
    });
  });
}
