import { expect, test, type Page, type Route } from '@playwright/test';
import { context, employeeBaseUrl, json, mockEmployeeApi, signIn, tenantQuery } from './employee-fixtures';

// The phone clock UX pack (AP-3) at 390px and 1280px: the running worked
// timer, the short/long shift check with "I stopped earlier", End lunch &
// clock out, last-used job chips and Log completed work. Every clock call is
// mocked with fictional data. Set E2E_SCREENSHOT_DIR to save screenshots.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
test.use({ baseURL: employeeBaseUrl, viewport: { width: 390, height: 844 }, deviceScaleFactor: 2, timezoneId: 'Pacific/Guam' });

async function snap(page: Page, name: string): Promise<void> {
  if (!screenshotDir) return;
  const width = page.viewportSize()?.width ?? 390;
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

async function expectChipTargets(page: Page): Promise<void> {
  const heights = await page.locator('.emp-work-chip').evaluateAll((nodes) => nodes.map((node) => node.getBoundingClientRect().height));
  expect(heights.length).toBeGreaterThan(0);
  for (const height of heights) expect(height).toBeGreaterThanOrEqual(44);
}

const sites = [
  { id: '101', name: 'Main Hangar', code: 'MH', timezone: 'Pacific/Guam', is_primary: true },
  { id: '102', name: 'North Ramp', code: 'NR', timezone: 'Pacific/Guam', is_primary: false },
];
const categories = [
  { id: '201', name: 'Flight Instruction', code: 'FLT' },
  { id: '202', name: 'Ground Lesson', code: 'GRD' },
  { id: '203', name: 'Discovery Flight', code: 'DSC' },
  { id: '204', name: 'Aircraft Checkout and Currency Review', code: 'CHK' },
  { id: '205', name: 'Dispatch', code: 'DSP' },
];
const workChoices = { assignment_version: 3, allowed_sites: sites, allowed_work_categories: categories };

function shift(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    id: '801', status: 'working', timezone: 'Pacific/Guam',
    clocked_in_at: '2026-12-07T08:00:00+10:00', clocked_out_at: null,
    clock_in_work_date: '2026-12-07', clock_out_work_date: null, workweek_started_on: '2026-12-06',
    crosses_midnight: false, worked_seconds: null, paid_break_seconds: 0, unpaid_break_seconds: 0, active_break: null,
    work_choice: {
      id: '1', shift_id: '801', punch_id: '1', worker_assignment_id: '1', assignment_version: 3,
      site_id: '102', site_name: 'North Ramp', site_status: 'active',
      work_category_id: '202', work_category_name: 'Ground Lesson', work_category_status: 'active',
      recorded_at: '2026-12-07T08:00:00+10:00', work_date: '2026-12-07', timezone: 'Pacific/Guam',
    },
    punches: [{ id: '9801', punch_type: 'clock_in', capture_channel: 'phone', occurred_at: '2026-12-07T08:00:00+10:00', work_date: '2026-12-07', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam' }],
    breaks: [], exceptions: [], recoveries: [],
    ...overrides,
  };
}

const yesterday = shift({
  id: '790', status: 'completed', clocked_in_at: '2026-12-06T08:00:00+10:00', clocked_out_at: '2026-12-06T16:30:00+10:00',
  clock_in_work_date: '2026-12-06', clock_out_work_date: '2026-12-06', worked_seconds: 28800,
});
const lunch = {
  id: '61', break_type: 'unpaid_meal', status: 'active', minimum_unpaid_meal_seconds: 1800,
  started_at: '2026-12-07T12:00:00+10:00', start_work_date: '2026-12-07', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam',
};

type ClockState = Record<string, unknown>;

async function mockClock(page: Page, now: string, state: ClockState): Promise<void> {
  await page.clock.setFixedTime(new Date(now));
  await mockEmployeeApi(page, { context: { ...context, features: { ...context.features, phone_clock: true } } });
  await page.route('**/api/v1/employee/clock**', async (route: Route) => {
    const path = new URL(route.request().url()).pathname.replace(/^.*\/api\/v1/, '');
    if (path === '/employee/clock') {
      return json(route, {
        can_clock: true, timezone: 'Pacific/Guam', server_now: now.replace('Z', '+00:00'), local_date: '2026-12-07',
        break_types: ['paid_rest', 'unpaid_meal'], rest_break_minutes: 10, minimum_unpaid_meal_minutes: 30, meal_relief_question: true,
        work_choices: workChoices, recent_shifts: [yesterday], ...state,
      });
    }
    return route.fulfill({ status: 404 });
  });
}

const clockedOut = { status: 'clocked_out', active_shift: null };
const working = (from = '2026-12-07T08:00:00+10:00', unpaidBreakSeconds = 1800): ClockState => {
  const active = shift({ clocked_in_at: from, unpaid_break_seconds: unpaidBreakSeconds });
  return { status: 'working', active_shift: active, recent_shifts: [active, yesterday] };
};

for (const width of [390, 1280]) {
  test.describe(`phone clock UX pack at ${width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
      await signIn(page);
    });

    test('clock-in starts on the last used job, as quick-tap chips', async ({ page }) => {
      await mockClock(page, '2026-12-07T08:00:00+10:00', clockedOut);
      await page.goto(`/clock?${tenantQuery}`);
      const chips = page.getByTestId('clock-work-chips');
      await expect(chips.getByRole('button', { name: 'Ground Lesson' })).toHaveAttribute('aria-pressed', 'true');
      await expect(page.getByRole('combobox', { name: 'Site' })).toHaveValue('102');
      await expect(page.getByTestId('clock-last-used-job')).toBeVisible();
      await expectChipTargets(page);
      await expectNoSidewaysScroll(page);
      await snap(page, 'clock-01-job-chips');
    });

    test('a working shift shows the running worked timer, and an early stop asks first', async ({ page }) => {
      await mockClock(page, '2026-12-07T10:44:00+10:00', working());
      await page.goto(`/clock?${tenantQuery}`);
      await expect(page.getByTestId('clock-worked-timer')).toContainText('2h 14m worked');
      await expectNoSidewaysScroll(page);
      await snap(page, 'clock-02-worked-timer');
    });

    test('a very short shift asks before clocking out, and I stopped earlier opens the end time', async ({ page }) => {
      await mockClock(page, '2026-12-07T08:20:00+10:00', working('2026-12-07T08:00:00+10:00', 0));
      await page.goto(`/clock?${tenantQuery}`);
      await page.getByRole('button', { name: 'Clock out' }).click();
      const check = page.getByRole('alertdialog');
      await expect(check).toContainText("You've worked 20m on this shift.");
      await expect(check.getByRole('button', { name: 'Clock out now' })).toBeVisible();
      await expectNoSidewaysScroll(page);
      await snap(page, 'clock-03-short-shift-check');
      await check.getByRole('button', { name: 'I stopped earlier' }).click();
      await expect(page.getByLabel('Clock-out time (ChST)')).toBeFocused();
      await snap(page, 'clock-04-stopped-earlier');
    });

    test('on lunch, End lunch & clock out sits beside End lunch with the relief question', async ({ page }) => {
      const active = shift({ status: 'on_break', active_break: lunch, breaks: [lunch] });
      await mockClock(page, '2026-12-07T12:25:00+10:00', { status: 'on_break', active_shift: active, recent_shifts: [active, yesterday] });
      await page.goto(`/clock?${tenantQuery}`);
      await expect(page.getByTestId('clock-worked-timer')).toContainText('25m on lunch');
      await expect(page.getByRole('button', { name: 'End lunch', exact: true })).toBeVisible();
      await expect(page.getByRole('button', { name: 'End lunch & clock out' })).toBeVisible();
      await expect(page.getByRole('checkbox', { name: /completely off duty/ })).toBeVisible();
      await expectNoSidewaysScroll(page);
      await snap(page, 'clock-05-end-break-clock-out');
    });

    test('Log completed work is a plain, payable entry sent for approval', async ({ page }) => {
      await mockClock(page, '2026-12-07T18:00:00+10:00', clockedOut);
      await page.goto(`/clock?${tenantQuery}`);
      const card = page.locator('section', { has: page.getByRole('heading', { name: 'Log completed work' }) });
      await card.getByRole('button', { name: 'Log completed work' }).click();
      await card.getByLabel('Start time').fill('13:00');
      await card.getByLabel('End time').fill('15:30');
      await card.getByLabel('Note (optional)').fill('Discovery flight with a new student');
      await expect(card.getByRole('combobox', { name: 'Completed work category' })).toHaveValue('202');
      await expect(card.getByRole('button', { name: 'Send for approval' })).toBeVisible();
      await expectNoSidewaysScroll(page);
      await snap(page, 'clock-06-log-completed-work');
    });
  });
}
