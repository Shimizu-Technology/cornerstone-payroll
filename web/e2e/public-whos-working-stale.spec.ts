import { expect, test, type Page } from '@playwright/test';
import type { WhosWorking } from '../src/services/timekeeping-schedule';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

const asOf = '2026-12-28T14:20:00Z'; // Dec 29, 12:20 AM in Guam, still Dec 28 in Los Angeles.
const shift = {
  employee_id: 1, full_name: 'Demo Worker 01', shift_id: '501', status: 'working',
  clocked_in_at: '2026-12-28T14:05:00Z', elapsed_seconds: 900, worked_seconds_so_far: 900,
  work_category_name: null,
} as const;
const board: WhosWorking = {
  company_id: 1, timezone: 'Pacific/Guam', as_of: asOf, work_date: '2026-12-29',
  review_groups_assigned: true, whole_team: true,
  working: [
    shift,
    {
      ...shift, employee_id: 2, full_name: 'Demo Worker 02', shift_id: '502',
      clocked_in_at: '2026-12-28T03:00:00Z', elapsed_seconds: 40800, worked_seconds_so_far: 40800,
      stale: true, stale_reason: 'approaching_auto_close',
      attendance: {
        status: 'unscheduled', capture_channel: 'phone', flexible_hours: true, unscheduled_review_required: false,
        scheduled_shift_id: null, scheduled_starts_at: null, scheduled_ends_at: null,
        early_clock_in_minutes: null, minutes_from_scheduled_start: null,
      },
    },
    {
      ...shift, employee_id: 3, full_name: 'Demo Worker 03', shift_id: '503', status: 'on_break',
      clocked_in_at: '2026-12-26T03:00:00Z', elapsed_seconds: 213600, worked_seconds_so_far: 7200,
      worked_seconds_before_break: 7200, break_type: 'unpaid_meal',
      on_break_since: '2026-12-28T13:50:00Z', break_elapsed_seconds: 1800,
      stale: true, stale_reason: 'overdue_auto_close',
    },
    {
      employee_id: 4, full_name: 'Demo Worker 04', shift_id: '504', status: 'on_break',
      clocked_in_at: '2026-12-28T09:00:00Z', elapsed_seconds: 19200, work_category_name: null, view_only: true,
    },
    {
      employee_id: 5, full_name: 'Demo Worker 05', shift_id: '505', status: 'working',
      clocked_in_at: '2026-12-27T21:00:00Z', elapsed_seconds: 62400, work_category_name: null, view_only: true,
      stale: true, stale_reason: 'overdue_auto_close', ask_names: ['Demo Supervisor'],
    },
  ],
  scheduled_not_clocked_in: [],
  summary: { working_count: 3, on_break_count: 2, starting_count: 0, late_count: 0, missed_count: 0, upcoming_count: 0 },
};
const teamPath = '/companies/1/timekeeping-team';

async function mockTeam(page: Page, liveBoard = board) {
  await mockPhoneLayoutApi(page);
  await page.route('**/api/v1/admin/timekeeping_team/whos_working', (route) => route.fulfill({ json: liveBoard }));
  await page.route('**/api/v1/admin/timekeeping_team/activity**', (route) => route.fulfill({
    json: {
      company_id: 1, timezone: 'Pacific/Guam', week_start: '2027-01-03', week_end: '2027-01-09',
      previous_week_start: '2026-12-27', next_week_start: '2027-01-10',
      workers: [], recordable_workers: [], refused_clock_ins: [],
      summary: { worker_count: 0, scheduled_seconds: 0, worked_seconds: 0, late_count: 0, review_flag_count: 0 },
    },
  }));
  await page.route('**/api/v1/admin/timekeeping_today', (route) => route.fulfill({
    json: {
      company_id: 1, timezone: 'Pacific/Guam', as_of: asOf, work_date: '2026-12-29', scope: 'staff',
      review_groups_assigned: true, attention_count: 0, attention_items: [], categories: [], whos_working: board,
    },
  }));
  await page.route('**/api/v1/admin/timekeeping_today/whos_working', (route) => route.fulfill({ json: board }));
}

test.use({ timezoneId: 'America/Los_Angeles', colorScheme: 'light' });

for (const viewport of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  test(`Who's working puts clock-out warnings first at ${viewport.width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    // Also differ from the server reading, so using the browser's current date gives the wrong label.
    await page.clock.setFixedTime(new Date('2027-01-04T01:00:00Z'));
    await mockTeam(page);
    await page.goto(teamPath);
    const row = (name: string) => page.getByRole('listitem').filter({ has: page.getByText(name, { exact: true }) });
    const normal = row('Demo Worker 01');
    const warned = row('Demo Worker 02');
    const onBreak = row('Demo Worker 03');
    const viewOnly = row('Demo Worker 04');
    const liveList = warned.locator('..');
    await expect(viewOnly).toBeVisible();
    const clockOut = warned.getByRole('button', { name: 'Clock out' });
    const overflow = await page.evaluate(() => document.documentElement.scrollWidth - innerWidth);

    const capture = process.env.P270_EVIDENCE;
    if (capture) {
      await page.getByRole('heading', { name: "Who's working" }).first().evaluate((heading) => {
        const label = document.createElement('span');
        label.textContent = 'Demo data';
        label.className = 'ml-3 rounded bg-neutral-100 px-2 py-1 align-middle text-xs text-neutral-700';
        heading.append(label);
      });
      await page.evaluate(() => document.fonts.ready);
      await page.screenshot({ path: `${capture}-${viewport.width}.png`, animations: 'disabled' });
      const navToggles = await page.getByRole('button', { name: /Open navigation/ }).filter({ visible: true }).count();
      const actionTop = Math.round((await clockOut.boundingBox())!.y);
      console.log(`${viewport.width}px: overflow ${overflow}px, nav toggles ${navToggles}, Clock out top ${actionTop}px / viewport ${viewport.height}px`);
    }

    expect(overflow).toBe(0);
    await expect(page.getByText(/people whose time you approve/i).first()).toBeVisible();
    await expect(liveList.getByRole('listitem')).toHaveCount(5);
    await expect(liveList.getByRole('listitem')).toContainText(['Demo Worker 02', 'Demo Worker 03', 'Demo Worker 05', 'Demo Worker 01', 'Demo Worker 04']);
    await expect(page.getByText(/3 working · 2 on break/)).toBeVisible();
    await expect(normal).toContainText('since 12:05 AM');
    await expect(warned).toContainText('since yesterday 1:00 PM · 11h 20m worked');
    await expect(warned.getByText('Automatic clock-out due soon')).toBeVisible();
    await expect(warned.getByText('No set schedule')).toHaveCount(0);
    await expect(onBreak).toContainText('since Sat, Dec 26, 1:00 PM · 2h worked');
    await expect(onBreak).toContainText('(since yesterday 11:50 PM)');
    await expect(onBreak.getByTestId('forgotten-clock-out')).toContainText('Started Sat, Dec 26 at 1:00 PM. May have forgotten to clock out.');
    await expect(onBreak.getByRole('button', { name: 'Fix clock-out for Demo Worker 03' })).toBeVisible();
    const askFor = row('Demo Worker 05');
    await expect(askFor.getByTestId('forgotten-clock-out')).toContainText(/Started yesterday at 7:00 AM\. May have forgotten to clock out\.\s*Ask Demo Supervisor to fix it\./);
    await expect(askFor.getByRole('button')).toHaveCount(0);
    await expect(viewOnly).toContainText('since yesterday 7:00 PM');
    await expect(viewOnly.getByRole('button')).toHaveCount(0);
    await expect(viewOnly).not.toContainText(/worked|forgotten|\(since/i);

    await clockOut.focus();
    await page.keyboard.press('Enter');
    const dialog = page.getByRole('dialog', { name: 'Clock out Demo Worker 02' });
    await expect(dialog).toContainText('In since yesterday 1:00 PM.');
    await expect(dialog.getByLabel('Stopped (Guam time)')).toBeVisible();
    await expect(dialog.getByLabel('Reason')).toBeVisible();
    await page.keyboard.press('Escape');
    await expect(clockOut).toBeFocused();
  });
}

test('the review-group board explains whose time the reviewer can approve', async ({ page }) => {
  await mockTeam(page, { ...board, whole_team: false, working: [] });
  await page.goto(teamPath);
  await expect(page.getByText(/^People whose time you approve\./)).toBeVisible();
});

test('Today uses the same Guam days and clock-out warning wording', async ({ page }) => {
  await page.clock.setFixedTime(new Date('2027-01-04T01:00:00Z'));
  await mockTeam(page);
  await page.goto('/companies/1/timekeeping-today');
  const today = page.getByTestId('whos-working-board');
  await expect(today.getByText('Late or not in only counts people whose time you review.')).toBeVisible();
  await expect(today.getByText('In since yesterday 1:00 PM')).toBeVisible();
  await expect(today.getByText('Automatic clock-out due soon')).toBeVisible();
  await expect(today.getByText('No set schedule')).toHaveCount(0);
  await expect(today.getByText('Lunch since yesterday 11:50 PM')).toBeVisible();
  await expect(today.getByText('In since Sat, Dec 26, 1:00 PM')).toBeVisible();
  await expect(today.getByText('May have forgotten to clock out.')).toHaveCount(2);
  await expect(today.getByRole('button', { name: 'Fix clock-out for Demo Worker 03' })).toBeVisible();
  await expect(today.getByText('Ask Demo Supervisor to fix it.')).toBeVisible();
});
