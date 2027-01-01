import nodePath from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test, type Locator, type Page } from '@playwright/test';
import { context, employeeBaseUrl, json, mockEmployeeApi, signIn, tenantQuery } from './employee-fixtures';

// Polish on the employee phone clock at 390x844: review badges, plain words,
// the site and job a clock-in starts on, and a withdrawal that refreshes in place. Every call is
// mocked with fictional data.
//
// Set P3W_EVIDENCE=1 to write the screenshots to docs/evidence/p3-worker-phone-kiosk/.
const EVIDENCE_DIR = nodePath.resolve(nodePath.dirname(fileURLToPath(import.meta.url)), '../../docs/evidence/p3-worker-phone-kiosk');

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
test.use({ baseURL: employeeBaseUrl, viewport: { width: 390, height: 844 }, timezoneId: 'Pacific/Guam' });

async function shot(page: Page, name: string, at?: Locator): Promise<void> {
  if (process.env.P3W_EVIDENCE !== '1') return;
  if (at) await at.evaluate((el) => el.scrollIntoView({ block: 'start' }));
  await page.screenshot({ path: nodePath.join(EVIDENCE_DIR, `phone-390x844-${name}.png`) });
}

const base = {
  status: 'completed', entry_source: 'phone', timezone: 'Pacific/Guam', workweek_started_on: '2026-12-06', crosses_midnight: false,
  paid_break_seconds: 0, unpaid_break_seconds: 0, active_break: null, punches: [], breaks: [], exceptions: [], recoveries: [],
};
const day = (date: string, from: string, to: string) => ({
  clocked_in_at: `${date}T${from}:00+10:00`, clocked_out_at: `${date}T${to}:00+10:00`, clock_in_work_date: date, clock_out_work_date: date,
});
const recovery = (over: Record<string, unknown>) => ({
  id: '31', recovery_kind: 'outage_shift', recovery_source: 'missed_punch', entry_kind: 'completed_work', reason: 'Stayed to close the kitchen',
  occurred_at: '2026-12-08T18:00:00+10:00', work_date: '2026-12-08', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam', actor_name: 'Ana Cruz',
  changes_summary: { summary: 'Logged completed work', before: null, after: {} }, ...over,
});
const meal = (id: string, over: Record<string, unknown>) => ({
  id, break_type: 'unpaid_meal', status: 'completed', timezone: 'Pacific/Guam', start_work_date: '2026-12-07', end_work_date: '2026-12-07',
  workweek_started_on: '2026-12-06', started_at: '2026-12-07T11:00:00+10:00', ended_at: '2026-12-07T11:12:00+10:00', duration_seconds: 720,
  minimum_unpaid_meal_seconds: 1800, paid: true, qualifying_unpaid_meal: false, fully_relieved: false, notes: null, ...over,
});

const punched = {
  ...base, id: '803', ...day('2026-12-09', '08:00', '12:00'), worked_seconds: 14_400, review_status: 'pending',
  work_choice: {
    id: '1', shift_id: '803', punch_id: '1', worker_assignment_id: '1', assignment_version: 3, site_id: '101', site_name: 'Main Bakery', site_status: 'active',
    work_category_id: '201', work_category_name: 'Prep line', work_category_status: 'active', recorded_at: '2026-12-09T08:00:00+10:00', work_date: '2026-12-09', timezone: 'Pacific/Guam',
  },
  work_category_switches: [{
    id: '9', sequence_number: 1, from_work_category_name: 'Prep line', to_work_category_id: '202', to_work_category_name: 'Front counter',
    switched_at: '2026-12-09T10:00:00+10:00', capture_channel: 'phone',
  }],
};
const logged = { ...base, id: '801', entry_source: 'manual_recovery', ...day('2026-12-08', '13:00', '17:00'), worked_seconds: 14_400, review_status: 'pending', recoveries: [recovery({})] };
const approved = {
  ...base, id: '790', ...day('2026-12-07', '08:00', '16:00'), worked_seconds: 28_799, review_status: 'approved', breaks: [meal('71', {})],
  recoveries: [recovery({
    id: '32', recovery_kind: 'missed_clock_out', entry_kind: 'recovery', reason: 'Left without clocking out', actor_name: 'Rosa Admin',
    changes_summary: { summary: 'Staff clocked the worker out', before: null, after: {} },
  })],
};

for (const width of [390, 1280]) {
  test(`P273 a finished near-eight-hour shift reads as eight hours at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await openClock(page);
    const row = page.getByRole('list', { name: 'Recent shifts' }).locator(':scope > li').nth(2);
    await row.evaluate((node) => node.scrollIntoView({ block: 'center' }));
    if (process.env.P273_EVIDENCE_DIR) {
      await page.screenshot({ path: `${process.env.P273_EVIDENCE_DIR}/${width}-worker-clock.png`, animations: 'disabled' });
    }
    await expect(row.getByTestId('shift-times')).toHaveText(/ · 8h$/);
  });

  test(`P273 Home shows the W-4 due date as past at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await page.clock.setFixedTime(new Date('2027-01-01T00:00:00+10:00'));
    await mockEmployeeApi(page, { context: {
      ...context, features: { ...context.features, w4_drafts: true },
      w4_task: { state: 'open', due_on: '2026-12-04' },
    } });
    await signIn(page);
    await page.goto(`/?${tenantQuery}`);
    const task = card(page, 'Complete your W-4');
    await task.evaluate((node) => node.scrollIntoView({ block: 'center' }));
    if (process.env.P273_EVIDENCE_DIR) {
      await page.screenshot({ path: `${process.env.P273_EVIDENCE_DIR}/${width}-worker-w4.png`, animations: 'disabled' });
    }
    await expect(task).toContainText('This was due Dec 4, 2026.');
  });
}
const older = Array.from({ length: 4 }, (_, i) => ({ ...base, id: `70${i}`, ...day(`2026-12-0${5 - i}`, '08:00', '12:00'), worked_seconds: 14_400, review_status: 'approved' }));

const entry = (shift: { id: string; clocked_in_at: string; clocked_out_at: string }, over: Record<string, unknown> = {}) => ({
  shift_id: shift.id, can_withdraw: false, withdraw_blocked_reason: null, can_request_change: false, change_blocked_reason: null,
  effective: { clocked_in_at: new Date(shift.clocked_in_at).toISOString(), clocked_out_at: new Date(shift.clocked_out_at).toISOString(), unpaid_break_seconds: 0 },
  change_request: null, ...over,
});
const approvedChange = {
  id: '55', shift_id: '803', kind: 'change', status: 'approved', reason: 'Left at noon', requested_clocked_in_at: new Date(punched.clocked_in_at).toISOString(),
  requested_clocked_out_at: new Date(punched.clocked_out_at).toISOString(), requested_unpaid_break_seconds: null,
  requested_at: '2026-12-09T03:00:00.000000Z', decided_at: '2026-12-09T04:00:00.000000Z', decision_reason: null,
};

async function openClock(page: Page, over: Record<string, unknown> = {}): Promise<void> {
  let withdrawn = false;
  await mockEmployeeApi(page, { context: { ...context, features: { ...context.features, phone_clock: true } } });
  await page.route('**/api/v1/employee/clock**', async (route) => {
    const path = new URL(route.request().url()).pathname.replace(/^.*\/api\/v1\/employee/, '');
    if (path === '/clock') {
      if (withdrawn) await new Promise((resolve) => setTimeout(resolve, 600));
      return json(route, {
        status: 'clocked_out', can_clock: true, timezone: 'Pacific/Guam', server_now: '2026-12-10T10:00:00+10:00', local_date: '2026-12-10', active_shift: null,
        recent_shifts: withdrawn ? [punched, approved, ...older] : [punched, logged, approved, ...older],
        work_choices: {
          assignment_version: 3,
          allowed_sites: [
            { id: '102', name: 'Harbor Stall', code: 'HS', timezone: 'Pacific/Guam', is_primary: false },
            { id: '101', name: 'Main Bakery', code: 'MB', timezone: 'Pacific/Guam', is_primary: true },
          ],
          allowed_work_categories: [{ id: '201', name: 'Prep line', code: 'P' }, { id: '202', name: 'Front counter', code: 'F' }],
        },
        ...over,
      });
    }
    if (path === '/clock/entry_changes') {
      return json(route, {
        shifts: [entry(punched, { can_request_change: true, change_request: approvedChange }), ...(withdrawn ? [] : [entry(logged, { can_withdraw: true, can_request_change: true })])],
        withdrawn_entries: withdrawn ? [{
          shift_id: '801', clocked_in_at: new Date(logged.clocked_in_at).toISOString(), clocked_out_at: new Date(logged.clocked_out_at).toISOString(),
          clock_in_work_date: '2026-12-08', clock_out_work_date: '2026-12-08', worked_seconds: 14_400, timezone: 'Pacific/Guam',
          withdrawn_at: '2026-12-10T00:05:00.000000Z', reason: 'Logged the wrong day',
        }] : [],
      });
    }
    if (path === '/clock/entry_changes/withdrawals') {
      withdrawn = true;
      return json(route, { withdrawal: { ...approvedChange, id: '56', shift_id: '801', kind: 'withdrawal', status: 'withdrawn', reason: 'Logged the wrong day' } }, 201);
    }
    return route.fulfill({ status: 404 });
  });
  await signIn(page);
  await page.goto(`/clock?${tenantQuery}`);
}

const card = (page: Page, name: string) => page.getByRole('region', { name });

test('starts on the last job worked, and says the punch time once clocked in', async ({ page }) => {
  await openClock(page);
  await expect(page.getByRole('combobox', { name: 'Site', exact: true })).toHaveValue('101');
  await expect(page.getByRole('button', { name: 'Front counter', exact: true })).toHaveAttribute('aria-pressed', 'true');
  await shot(page, '01-next-clock-in-starts-on-last-job');

  const active = { ...base, id: '900', status: 'working', ...day('2026-12-10', '08:05', '08:05'), clocked_out_at: null, clock_out_work_date: null, worked_seconds: null };
  await page.unrouteAll({ behavior: 'wait' });
  await page.goto('about:blank');
  await openClock(page, { status: 'working', active_shift: active });
  await expect(page.getByTestId('clock-status-chip')).toHaveText('Clocked in at 8:05 AM');
  await expect(page.getByTestId('clock-live-time')).toHaveText(/^Now Thu, Dec 10(,| at) 10:0\d AM Guam time$/);
  await expect(page.getByRole('button', { name: /^Lunch/ })).toBeVisible();
  await shot(page, '02-clocked-in-punch-time-and-meal-break');
});

test('starts a worker with only logged time on their primary site', async ({ page }) => {
  await openClock(page, { recent_shifts: [logged] });
  await expect(page.getByRole('combobox', { name: 'Site', exact: true })).toHaveValue('101');
  await shot(page, '03-first-clock-in-primary-site');
});

test('badges, breaks and staff changes read in plain words', async ({ page }) => {
  await openClock(page);
  const rows = page.getByRole('list', { name: 'Recent shifts' }).locator(':scope > li');
  await expect(rows.nth(0)).toContainText('Waiting for approval');
  await expect(rows.nth(1)).toContainText('Waiting for approval');
  await expect(rows.nth(1)).not.toContainText('Saved');
  await expect(rows.nth(2)).toContainText('Approved');
  await expect(rows.nth(2)).toContainText('Lunch · 12m (Paid · under 30 min)');
  await expect(rows.nth(2)).toContainText('Your manager or office clocked you out.');
  await expect(page.locator('#emp-main')).not.toContainText(/Pacific\/Guam|audit|flight|lesson|recovered/i);

  const again = rows.nth(0).getByRole('button', { name: 'Need another change?' });
  expect((await again.boundingBox())!.height).toBeGreaterThanOrEqual(44);
  await shot(page, '04-approved-change-quiet-link', rows.nth(0));
  await shot(page, '05-waiting-for-approval', rows.nth(1));
  await shot(page, '06-approved-short-meal-and-staff-note', rows.nth(2));
});

test('missed punches and completed work ask in neutral, plain words', async ({ page }) => {
  await openClock(page);
  await expect(card(page, 'Log completed work')).toContainText('Finished a shift or job without clocking in?');
  await expect(card(page, 'Fix a missed punch')).toContainText('Use Guam time.');
  await shot(page, '07-log-work-and-missed-punch', card(page, 'Log completed work'));
  await page.getByRole('button', { name: 'Add missed time' }).click();
  await expect(page.getByRole('button', { name: 'Save missed time' })).toBeVisible();
  await shot(page, '08-missed-punch-form', card(page, 'Fix a missed punch'));
});

test('withdrawing refreshes in place: nothing blanks, and the page stays where it was', async ({ page }) => {
  await openClock(page);
  const row = page.getByTestId('entry-changes-801');
  await row.getByRole('button', { name: 'Withdraw', exact: true }).click();
  await row.getByLabel('Reason').fill('Logged the wrong day');
  await row.getByRole('button', { name: 'Withdraw entry' }).click();
  await expect(page.getByRole('form', { name: 'Withdraw this entry' })).toHaveCount(0);

  // The fresh lists are still loading.
  const list = page.getByRole('list', { name: 'Recent shifts' });
  await expect(list.locator(':scope > li')).toHaveCount(7);
  await expect(page.getByLabel(/^Loading/)).toHaveCount(0);

  const note = page.getByTestId('entry-just-withdrawn');
  await expect(note).toBeFocused();
  await expect(note).toBeInViewport();
  await expect(list.locator(':scope > li').nth(1)).toHaveAttribute('data-testid', 'entry-just-withdrawn');
  expect(await page.locator('#emp-main').evaluate((el) => el.scrollTop + window.scrollY)).toBeGreaterThan(300);
  await expect(page.getByRole('list', { name: 'Withdrawn entries' })).toContainText('Logged the wrong day');
  await shot(page, '09-withdrawn-in-place');
});
