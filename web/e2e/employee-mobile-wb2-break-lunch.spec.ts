import { expect, test, type Page, type Route } from '@playwright/test';
import { context, employeeBaseUrl, json, mockEmployeeApi, signIn, tenantQuery } from './employee-fixtures';

// W-B2 phone clock breaks at 390px and 1280px: one Lunch button by default, a company's own
// break types as a grid, lunch without the after-lunch question ("Clock back in"), Undo after a
// break started by mistake, and "I worked during lunch" on a finished shift. Every call is
// mocked with fictional data. Set E2E_SCREENSHOT_DIR to save screenshots.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
test.use({ baseURL: employeeBaseUrl, viewport: { width: 390, height: 844 }, deviceScaleFactor: 2, timezoneId: 'Pacific/Guam' });

async function snap(page: Page, name: string): Promise<void> {
  if (!screenshotDir) return;
  const width = page.viewportSize()?.width ?? 390;
  await page.evaluate(() => {
    window.scrollTo(0, 0);
    document.getElementById('emp-main')?.scrollTo(0, 0);
  });
  const grow = await page.addStyleTag({ content: '.emp-shell{height:auto!important}.emp-main{overflow:visible!important}.emp-shell{position:relative!important}.emp-nav{position:absolute!important}' });
  await page.screenshot({ path: `${screenshotDir}/phone-${width}-${name}.png`, fullPage: true });
  await grow.evaluate((node) => node.remove());
}

async function expectFits(page: Page): Promise<void> {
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

const punch = (id: string, type: string, at: string) => ({
  id, punch_type: type, capture_channel: 'phone', occurred_at: at, work_date: at.slice(0, 10), workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam',
});

function shift(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    id: '801', status: 'working', timezone: 'Pacific/Guam',
    clocked_in_at: '2026-12-07T08:00:00+10:00', clocked_out_at: null,
    clock_in_work_date: '2026-12-07', clock_out_work_date: null, workweek_started_on: '2026-12-06',
    crosses_midnight: false, worked_seconds: null, paid_break_seconds: 0, unpaid_break_seconds: 0, active_break: null,
    punches: [punch('9801', 'clock_in', '2026-12-07T08:00:00+10:00')],
    breaks: [], exceptions: [], recoveries: [],
    ...overrides,
  };
}

const lunch = (over: Record<string, unknown> = {}) => ({
  id: '61', break_type: 'unpaid_meal', break_type_label: 'Lunch', status: 'active', minimum_unpaid_meal_seconds: 1800,
  started_at: '2026-12-07T12:00:00+10:00', start_work_date: '2026-12-07', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam',
  ...over,
});

const option = (id: string, name: string, kind: string, minutes: number | null) => ({
  id, company_break_type_id: id, built_in_key: null, name, kind, paid: kind !== 'unpaid_meal',
  expected_minutes: kind === 'unpaid_meal' ? null : minutes, minimum_unpaid_minutes: kind === 'unpaid_meal' ? minutes : null,
});

async function mockClock(page: Page, now: string, state: Record<string, unknown>, posts: Array<{ path: string; body: Record<string, unknown> }> = []): Promise<void> {
  await page.clock.setFixedTime(new Date(now));
  let current = state;
  await mockEmployeeApi(page, { context: { ...context, features: { ...context.features, phone_clock: true } } });
  await page.route('**/api/v1/employee/clock**', async (route: Route) => {
    const path = new URL(route.request().url()).pathname.replace(/^.*\/api\/v1/, '');
    if (path === '/employee/clock') {
      return json(route, {
        can_clock: true, timezone: 'Pacific/Guam', server_now: now, local_date: '2026-12-07',
        break_types: ['unpaid_meal'], rest_break_minutes: 10, minimum_unpaid_meal_minutes: 30, meal_relief_question: false,
        recent_shifts: [], ...current,
      });
    }
    const body = (route.request().postDataJSON() ?? {}) as Record<string, unknown>;
    posts.push({ path, body });
    if (path === '/employee/clock/breaks/start') {
      const brk = lunch({ started_at: now });
      const onBreak = shift({ status: 'on_break', active_break: brk, breaks: [brk] });
      current = { ...state, status: 'on_break', active_shift: onBreak, recent_shifts: [onBreak] };
      return json(route, { action: 'break_start', action_key: body.action_key, saved: true, status: 'on_break', timezone: 'Pacific/Guam', break: brk, shift: shift({ status: 'on_break', active_break: brk, breaks: [brk] }) });
    }
    if (path === '/employee/clock/breaks/worked_lunch_reports') {
      return json(route, { lunch_report: { id: '5', shift_id: '790', break_id: body.break_id, recorded_at: now, capture_channel: 'phone', status: 'waiting_for_manager' } }, 201);
    }
    return route.fulfill({ status: 404 });
  });
}

for (const width of [390, 1280]) {
  test.describe(`W-B2 phone breaks at ${width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize({ width, height: width === 390 ? 844 : 800 });
      await signIn(page);
    });

    test('one Lunch button by default, then Undo after starting it by mistake', async ({ page }) => {
      const posts: Array<{ path: string; body: Record<string, unknown> }> = [];
      const active = shift();
      await mockClock(page, '2026-12-07T12:00:00+10:00', { status: 'working', active_shift: active, recent_shifts: [active] }, posts);
      await page.goto(`/clock?${tenantQuery}`);
      const grid = page.getByTestId('clock-break-buttons');
      await expect(grid.getByRole('button')).toHaveCount(1);
      await expect(grid.getByRole('button')).toHaveText('Lunch · unpaid');
      await expect(page.getByTestId('clock-break-hint')).toContainText('Lunch: 30+ min; shorter counts as paid.');
      await expectTapTargets(page, '[data-testid="clock-break-buttons"] .emp-btn');
      await expectFits(page);
      await snap(page, '01-default-lunch');

      await grid.getByRole('button', { name: 'Lunch · unpaid' }).click();
      const starts = () => posts.filter((post) => post.path === '/employee/clock/breaks/start');
      await expect.poll(() => starts().length).toBe(1);
      expect(starts()[0].body).toMatchObject({ break_type: 'unpaid_meal' });
      expect(starts()[0].body).not.toHaveProperty('company_break_type_id');
      const undo = page.getByTestId('clock-undo');
      await expect(undo).toContainText('Started lunch by mistake?');
      await expectTapTargets(page, '[data-testid="clock-undo"] .emp-btn');
      await expectFits(page);
      await snap(page, '04-undo');
    });

    test('a company with its own break types shows them as a grid', async ({ page }) => {
      const active = shift();
      await mockClock(page, '2026-12-07T10:00:00+10:00', {
        status: 'working', active_shift: active, recent_shifts: [active], break_types: ['paid_rest', 'unpaid_meal'],
        break_options: [option('7', 'Coffee break', 'paid_rest', 10), option('8', 'Lunch', 'unpaid_meal', 30), option('9', 'Prayer break', 'paid_rest', 15), option('10', 'Rest stop', 'paid_rest', 5)],
      });
      await page.goto(`/clock?${tenantQuery}`);
      const grid = page.getByTestId('clock-break-buttons');
      await expect(grid.getByRole('button')).toHaveText(['Coffee break · paid', 'Lunch · unpaid', 'Prayer break · paid', 'Rest stop · paid']);
      await expectTapTargets(page, '[data-testid="clock-break-buttons"] .emp-btn');
      await expectFits(page);
      await snap(page, '02-custom-breaks');
    });

    test('on lunch with the question off: "Clock back in" and no relief checkbox', async ({ page }) => {
      const brk = lunch();
      await mockClock(page, '2026-12-07T12:20:00+10:00', { status: 'on_break', active_shift: shift({ status: 'on_break', active_break: brk, breaks: [brk] }) });
      await page.goto(`/clock?${tenantQuery}`);
      await expect(page.getByRole('button', { name: 'Clock back in' })).toBeVisible();
      await expect(page.getByRole('checkbox', { name: /completely off duty/ })).toHaveCount(0);
      await expect(page.getByTestId('clock-active-break')).toContainText('Lunch');
      await expectFits(page);
      await snap(page, '03-active-lunch');
    });

    test('"I worked during lunch" on a finished shift', async ({ page }) => {
      const brk = lunch({
        status: 'completed', ended_at: '2026-12-06T12:30:00+10:00', started_at: '2026-12-06T12:00:00+10:00', duration_seconds: 1800,
        paid: false, qualifying_unpaid_meal: true, meal_relief_source: 'company_policy',
      });
      const done = shift({
        id: '790', status: 'completed', clocked_in_at: '2026-12-06T08:00:00+10:00', clocked_out_at: '2026-12-06T16:30:00+10:00',
        clock_in_work_date: '2026-12-06', clock_out_work_date: '2026-12-06', worked_seconds: 28800, unpaid_break_seconds: 1800,
        punches: [punch('9701', 'clock_in', '2026-12-06T08:00:00+10:00'), punch('9702', 'clock_out', '2026-12-06T16:30:00+10:00')],
        breaks: [brk],
      });
      await mockClock(page, '2026-12-07T07:55:00+10:00', {
        status: 'clocked_out', active_shift: null, recent_shifts: [done],
        reportable_lunches: [{ break_id: '61', shift_id: '790', label: 'Lunch', started_at: brk.started_at, ended_at: brk.ended_at, duration_seconds: 1800 }],
      });
      await page.goto(`/clock?${tenantQuery}`);
      const report = page.getByRole('button', { name: 'I worked during lunch' });
      await report.scrollIntoViewIfNeeded();
      await expect(report).toBeVisible();
      await expectTapTargets(page, '[data-testid="worked-lunch"] .emp-btn');
      await expectFits(page);
      await snap(page, '05-worked-lunch');
      await report.click();
      await expect(page.getByTestId('worked-lunch-sent')).toBeVisible();
      await snap(page, '06-worked-lunch-sent');
    });
  });
}
