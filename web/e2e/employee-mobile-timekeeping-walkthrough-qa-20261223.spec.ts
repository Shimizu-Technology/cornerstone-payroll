import { expect, test, type Page, type Route } from '@playwright/test';
import { context, employeeBaseUrl, json, mockEmployeeApi, signIn, tenantQuery } from './employee-fixtures';

// Dec 23 walkthrough QA, employee app at 390px. Every call is mocked with fictional data.
// - On lunch, the phone says Lunch: "On lunch", "… on lunch", "End lunch & clock out".
// - A 1099 contractor's Home keeps the time clock but drops the 40-hour week, says "the company"
//   instead of "your employer" or "your manager", and has no schedule card or Time off without
//   scheduled shifts.
// Set E2E_SCREENSHOT_DIR to save screenshots.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
test.use({ baseURL: employeeBaseUrl, viewport: { width: 390, height: 844 }, deviceScaleFactor: 2, timezoneId: 'Pacific/Guam' });

async function snap(page: Page, name: string): Promise<void> {
  if (!screenshotDir) return;
  await page.evaluate(() => {
    window.scrollTo(0, 0);
    document.getElementById('emp-main')?.scrollTo(0, 0);
  });
  const grow = await page.addStyleTag({ content: '.emp-shell{height:auto!important}.emp-main{overflow:visible!important}.emp-shell{position:relative!important}.emp-nav{position:absolute!important}' });
  await page.screenshot({ path: `${screenshotDir}/390-${name}.png`, fullPage: true });
  await grow.evaluate((node) => node.remove());
}

const NOW = '2026-12-23T12:20:00+10:00';

function clockBody(state: Record<string, unknown>): Record<string, unknown> {
  return {
    can_clock: true, timezone: 'Pacific/Guam', server_now: NOW, local_date: '2026-12-23',
    break_types: ['paid_rest', 'unpaid_meal'], rest_break_minutes: 10, minimum_unpaid_meal_minutes: 30, meal_relief_question: false,
    work_choices: { assignment_version: 1, allowed_sites: [{ id: '1', name: 'Hangar 2', code: 'H2', timezone: 'Pacific/Guam', is_primary: true }], allowed_work_categories: [{ id: '5', name: 'Flight Hours', code: 'FH' }] },
    recent_shifts: [],
    ...state,
  };
}

async function mockClock(page: Page, ctx: Record<string, unknown>, body: Record<string, unknown>, schedule?: Record<string, unknown>): Promise<void> {
  await page.clock.setFixedTime(new Date(NOW));
  await mockEmployeeApi(page, { context: ctx });
  await page.route('**/api/v1/employee/clock**', async (route: Route) => {
    const path = new URL(route.request().url()).pathname.replace(/^.*\/api\/v1/, '');
    return path === '/employee/clock' ? json(route, body) : route.fulfill({ status: 404 });
  });
  if (schedule) await page.route('**/api/v1/employee/schedule**', (route) => json(route, schedule));
}

const lunch = {
  id: '61', break_type: 'unpaid_meal', status: 'active', minimum_unpaid_meal_seconds: 1800,
  started_at: '2026-12-23T11:39:00+10:00', start_work_date: '2026-12-23', workweek_started_on: '2026-12-20', timezone: 'Pacific/Guam',
};

const onLunchShift = {
  id: '801', status: 'on_break', timezone: 'Pacific/Guam',
  clocked_in_at: '2026-12-23T08:00:00+10:00', clocked_out_at: null,
  clock_in_work_date: '2026-12-23', clock_out_work_date: null, workweek_started_on: '2026-12-20',
  crosses_midnight: false, worked_seconds: null, paid_break_seconds: 0, unpaid_break_seconds: 0,
  active_break: lunch, breaks: [lunch], exceptions: [], recoveries: [], work_category_switches: [],
  punches: [{ id: '9801', punch_type: 'clock_in', capture_channel: 'phone', occurred_at: '2026-12-23T08:00:00+10:00', work_date: '2026-12-23', workweek_started_on: '2026-12-20', timezone: 'Pacific/Guam' }],
};

const emptySchedule = {
  my_schedule: {
    week_start: '2026-12-20', week_end: '2026-12-26', previous_week_start: '2026-12-13', next_week_start: '2026-12-27', today: '2026-12-23',
    days: ['20', '21', '22', '23', '24', '25', '26'].map((d) => ({ date: `2026-12-${d}`, shifts: [], approved_leave: [] })),
  },
  upcoming_shifts: [], can_select_work: false, assignment_version: null, assigned_at: null, schedule: null, review_group: null,
  allowed_sites: [], allowed_work_categories: [], recorded_choices: [],
  recorded_choices_pagination: { page: 1, per_page: 20, total_count: 0, total_pages: 0 },
};

test.describe('Timekeeping walkthrough QA (Dec 23), employee app at 390px', () => {
  test.beforeEach(async ({ page }) => {
    await signIn(page);
  });

  test('the phone on lunch says Lunch', async ({ page }) => {
    await mockClock(page, { ...context, features: { ...context.features, phone_clock: true } }, clockBody({ status: 'on_break', active_shift: onLunchShift }));
    await page.goto(`/clock?${tenantQuery}`);
    await expect(page.getByTestId('clock-status-chip')).toHaveText('On lunch');
    await expect(page.getByTestId('clock-worked-timer')).toContainText('41m on lunch');
    await expect(page.getByRole('button', { name: 'End lunch & clock out' })).toBeVisible();
    await expect(page.getByText(/on break/i)).toHaveCount(0);
    await snap(page, 'phone-on-lunch');
  });

  test("a contractor's Home: time clock without the 40-hour week, neutral wording, no schedule or Time off", async ({ page }) => {
    await mockClock(
      page,
      { ...context, first_name: 'Elliot', worker_type: '1099', features: { stubs: false, phone_clock: true } },
      clockBody({
        status: 'clocked_out', active_shift: null, server_now: '2026-12-23T15:01:00+10:00',
        clock_rules: { early_clock_in_minutes: null, schedule_required: false },
        schedule_window: {
          state: 'unscheduled', message: 'You have no shift scheduled now. If you clock in, your manager reviews the time.',
          flexible_hours: true, schedule_required: false, today_shifts: [], next_shift: null, matched_shift: null,
        },
        hours_alerts: {
          work_date: '2026-12-23', workweek_started_on: '2026-12-20', workweek_ends_on: '2026-12-26', triggered: false,
          daily: null, weekly: { threshold_minutes: 2400, worked_seconds: 0, exceeded: false },
        },
        location_rules: {
          enforcement: 'flag', unavailable_action: 'flag', pinned_site_ids: ['1'],
          notice: 'Your employer checks your location once, when you clock in on your phone, to confirm you are at your work site.',
        },
      }),
      emptySchedule,
    );
    await page.goto(`/?${tenantQuery}`);
    const card = page.locator('section').filter({ has: page.getByRole('heading', { name: 'Time clock' }) });
    await expect(card.getByText(/If you clock in, the company reviews the time\./)).toBeVisible();
    await expect(card.getByTestId('clock-location-notice')).toContainText('The company checks your location once');
    await expect(card.getByTestId('hours-alert')).toHaveCount(0);
    await expect(card.getByText(/40 h|your employer|your manager/i)).toHaveCount(0);
    await expect(page.getByRole('link', { name: 'Open schedule' })).toHaveCount(0);
    await expect(page.getByRole('link', { name: 'Time off' })).toHaveCount(0);
    await snap(page, 'contractor-home');
  });
});
