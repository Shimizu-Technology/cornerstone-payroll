import { expect, test, type Page, type Route } from '@playwright/test';
import { context, employeeBaseUrl, json, mockEmployeeApi, signIn, tenantQuery } from './employee-fixtures';

// Dec 19 QA walkthrough P2 fixes (WT2-A) at 390px and 1280px: an approved
// change shows its new times (#1), the Clock out check sits above the bottom
// menu (#2), Log completed work keeps the job on an earlier date (#4) and
// confirms in view (#10), and Request change starts from the break the history
// shows (#5). Every call is mocked with fictional data. Set
// E2E_SCREENSHOT_DIR to save screenshots.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
test.use({ baseURL: employeeBaseUrl, viewport: { width: 390, height: 844 }, deviceScaleFactor: 2, timezoneId: 'Pacific/Guam' });

async function shot(page: Page, name: string): Promise<void> {
  if (!screenshotDir) return;
  const width = page.viewportSize()?.width ?? 390;
  await page.screenshot({ path: `${screenshotDir}/${width}-${name}.png` });
}

const site = { id: '102', name: 'Harbor Finch Kitchen', code: 'HFK', timezone: 'Pacific/Guam', is_primary: true };
const categories = [{ id: '201', name: 'Prep line', code: 'PREP' }, { id: '202', name: 'Dish station', code: 'DISH' }];
const workChoices = {
  assignment_version: 3,
  allowed_sites: [site],
  allowed_work_categories: categories,
  history: [{ assignment_version: 3, effective_from: '2026-12-01T00:00:00.000000+10:00', effective_to: null, allowed_sites: [site], allowed_work_categories: categories }],
};

function shift(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    id: '801', status: 'completed', entry_source: 'phone', timezone: 'Pacific/Guam',
    clocked_in_at: '2026-12-06T14:12:00+10:00', clocked_out_at: '2026-12-06T15:45:00+10:00',
    clock_in_work_date: '2026-12-06', clock_out_work_date: '2026-12-06', workweek_started_on: '2026-12-06',
    crosses_midnight: false, worked_seconds: 5580, paid_break_seconds: 0, unpaid_break_seconds: 0, active_break: null,
    work_choice: {
      id: '1', shift_id: '801', punch_id: '1', worker_assignment_id: '1', assignment_version: 3,
      site_id: '102', site_name: 'Harbor Finch Kitchen', site_status: 'active',
      work_category_id: '201', work_category_name: 'Prep line', work_category_status: 'active',
      recorded_at: '2026-12-06T14:12:00+10:00', work_date: '2026-12-06', timezone: 'Pacific/Guam',
    },
    work_category_switches: [],
    punches: [
      { id: '9801', punch_type: 'clock_in', capture_channel: 'phone', occurred_at: '2026-12-06T14:12:00+10:00', work_date: '2026-12-06', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam' },
      { id: '9802', punch_type: 'clock_out', capture_channel: 'phone', occurred_at: '2026-12-06T15:45:00+10:00', work_date: '2026-12-06', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam' },
    ],
    breaks: [], exceptions: [], recoveries: [],
    ...overrides,
  };
}

const approved = shift({
  correction: {
    revision_number: 1,
    clocked_in_at: '2026-12-06T14:05:00+10:00', clocked_out_at: '2026-12-06T15:45:00+10:00',
    clock_in_work_date: '2026-12-06', clock_out_work_date: '2026-12-06',
    worked_seconds: 6000, paid_break_seconds: 0, unpaid_break_seconds: 0, recorded_at: '2026-12-07T08:30:00+10:00',
  },
});

const approvedEntry = {
  shift_id: '801', can_withdraw: false, withdraw_blocked_reason: null, can_request_change: false, change_blocked_reason: null,
  effective: { clocked_in_at: '2026-12-06T04:05:00.000000Z', clocked_out_at: '2026-12-06T05:45:00.000000Z', unpaid_break_seconds: 0 },
  change_request: {
    id: '901', shift_id: '801', kind: 'change', status: 'approved', reason: 'I started at 2:05, not 2:12.',
    requested_clocked_in_at: '2026-12-06T04:05:00.000000Z', requested_clocked_out_at: '2026-12-06T05:45:00.000000Z',
    requested_unpaid_break_seconds: null, requested_at: '2026-12-06T08:00:00Z', decided_at: '2026-12-06T22:30:00Z', decision_reason: null,
  },
};

const withMeal = shift({
  id: '802', clocked_in_at: '2026-12-06T09:00:00+10:00', clocked_out_at: '2026-12-06T14:00:00+10:00', worked_seconds: 16_100,
  unpaid_break_seconds: 1900, break_totals: { unpaid_break_seconds: 1900, unpaid_meal_seconds: 1900 },
  punches: [], work_choice: null,
});
const mealEntry = {
  shift_id: '802', can_withdraw: false, withdraw_blocked_reason: null, can_request_change: true, change_blocked_reason: null,
  effective: { clocked_in_at: '2026-12-05T23:00:00.000000Z', clocked_out_at: '2026-12-06T04:00:00.000000Z', unpaid_break_seconds: 1900 },
  change_request: null,
};

interface ClockMock {
  state: Record<string, unknown>;
  entries?: Array<Record<string, unknown>>;
  onRecovery?: (body: Record<string, unknown>) => Record<string, unknown>;
}

async function mockClock(page: Page, now: string, mock: ClockMock): Promise<Array<Record<string, unknown>>> {
  const posts: Array<Record<string, unknown>> = [];
  let state = mock.state;
  await page.clock.setFixedTime(new Date(now));
  await mockEmployeeApi(page, { context: { ...context, features: { ...context.features, phone_clock: true } } });
  await page.route('**/api/v1/employee/clock**', async (route: Route) => {
    const path = new URL(route.request().url()).pathname.replace(/^.*\/api\/v1/, '');
    if (path === '/employee/clock') {
      return json(route, {
        can_clock: true, timezone: 'Pacific/Guam', server_now: now, local_date: '2026-12-07',
        break_types: ['paid_rest', 'unpaid_meal'], rest_break_minutes: 10, meal_relief_question: true,
        work_choices: workChoices, recent_shifts: [], status: 'clocked_out', active_shift: null, ...state,
      });
    }
    if (path === '/employee/clock/entry_changes') {
      return json(route, { shifts: mock.entries ?? [], withdrawn_entries: [] });
    }
    if (path === '/employee/clock/recoveries' && route.request().method() === 'POST' && mock.onRecovery) {
      const body = route.request().postDataJSON() as Record<string, unknown>;
      posts.push(body);
      const reply = mock.onRecovery(body);
      state = { ...state, recent_shifts: [reply.shift] };
      return json(route, reply, 201);
    }
    return route.fulfill({ status: 404 });
  });
  return posts;
}

for (const width of [390, 1280]) {
  test.describe(`WT2-A phone clock P2 fixes at ${width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
      await signIn(page);
    });

    test('#1 an approved change shows its new times and hours in Recent shifts', async ({ page }) => {
      await mockClock(page, '2026-12-07T09:00:00+10:00', { state: { recent_shifts: [approved] }, entries: [approvedEntry] });
      await page.goto(`/clock?${tenantQuery}`);
      const list = page.getByRole('list', { name: 'Recent shifts' });
      const times = list.getByTestId('shift-times');
      await expect(times).toContainText(/2:05\sPM.*3:45\sPM.*1h 40m/);
      await expect(times).not.toContainText('2:12');
      await expect(list.getByTestId('shift-recorded-times')).toContainText(/First recorded 2:12\sPM/);
      await expect(list.getByTestId('entry-change-status')).toContainText('Change approved');
      await list.scrollIntoViewIfNeeded();
      await shot(page, 'wt2a-01-approved-change-times');
    });

    test('#2 the Clock out check is fully on screen above the bottom menu', async ({ page }) => {
      const active = shift({ status: 'working', clocked_in_at: '2026-12-07T08:00:00+10:00', clocked_out_at: null, clock_in_work_date: '2026-12-07', clock_out_work_date: null, worked_seconds: null, punches: [] });
      await mockClock(page, '2026-12-07T09:00:00+10:00', { state: { status: 'working', active_shift: active, recent_shifts: [active] } });
      await page.goto(`/clock?${tenantQuery}`);
      await page.getByRole('button', { name: 'Clock out' }).click();
      const check = page.getByRole('alertdialog');
      await expect(check).toContainText("You've worked 1h 0m on this shift.");
      const viewport = page.viewportSize()!;
      for (const name of ['Clock out now', 'I stopped earlier', 'Keep working']) {
        const target = check.getByRole('button', { name });
        await expect(target).toBeInViewport({ ratio: 1 });
        const box = (await target.boundingBox())!;
        expect(box.y + box.height, name).toBeLessThanOrEqual(viewport.height);
        // Nothing (the bottom menu included) sits over the button's center.
        const onTop = await page.evaluate(([x, y]) => document.elementFromPoint(x, y)?.closest('[role="alertdialog"]') !== null, [box.x + box.width / 2, box.y + box.height / 2]);
        expect(onTop, name).toBe(true);
      }
      await shot(page, 'wt2a-02-clock-out-sheet');
      await page.keyboard.press('Escape');
      await expect(page.getByRole('alertdialog')).toHaveCount(0);
      await expect(page.getByRole('button', { name: 'Clock out' })).toBeFocused();
    });

    test('a clock-in refused as too early says why on screen, above the bottom menu', async ({ page }) => {
      // A phone with its browser bars showing: Clock in sits just above the bottom menu.
      await page.setViewportSize({ width, height: 720 });
      const nextShift = { id: '7', work_date: '2026-12-07', starts_at: '2026-12-07T09:00:00+10:00', ends_at: '2026-12-07T17:00:00+10:00', earliest_clock_in_at: '2026-12-07T08:55:00+10:00', early_clock_in_minutes: 5, state: 'upcoming' };
      await mockClock(page, '2026-12-07T08:10:00+10:00', { state: { schedule_window: { state: 'open', message: 'You can clock in for your 9:00 AM shift.', flexible_hours: false, today_shifts: [nextShift], next_shift: nextShift, matched_shift: null } } });
      await page.route('**/api/v1/employee/clock/in**', (route) => json(route, { error: 'clock_in_too_early', code: 'clock_in_too_early' }, 409));
      await page.goto(`/clock?${tenantQuery}`);
      await page.getByRole('button', { name: 'Prep line' }).click();
      await page.getByRole('button', { name: 'Clock in' }).click();
      const why = page.getByText('It is too early to clock in for your shift.');
      await expect(why).toBeInViewport({ ratio: 1 });
      const box = (await why.boundingBox())!;
      const onTop = await page.evaluate(([x, y]) => document.elementFromPoint(x, y)?.textContent ?? '', [box.x + box.width / 2, box.y + box.height - 2]);
      expect(onTop).toContain('It is too early to clock in');
      await shot(page, 'too-early-message');
    });

    test('#2 an under-an-hour check keeps its amber warning tint', async ({ page }) => {
      const active = shift({ status: 'working', clocked_in_at: '2026-12-07T08:40:00+10:00', clocked_out_at: null, clock_in_work_date: '2026-12-07', clock_out_work_date: null, worked_seconds: null, punches: [] });
      await mockClock(page, '2026-12-07T09:00:00+10:00', { state: { status: 'working', active_shift: active, recent_shifts: [active] } });
      await page.goto(`/clock?${tenantQuery}`);
      await page.getByRole('button', { name: 'Clock out' }).click();
      const check = page.getByRole('alertdialog');
      await expect(check).toHaveAttribute('data-check-kind', 'short');
      await expect(check).toHaveCSS('background-color', 'rgb(255, 251, 235)');
      await shot(page, 'wt2a-02b-short-shift-sheet-amber');
    });

    test('#4 and #10 Log completed work keeps the job on yesterday and confirms in view', async ({ page }) => {
      const posts = await mockClock(page, '2026-12-07T09:00:00+10:00', {
        state: { recent_shifts: [] },
        onRecovery: (body) => {
          const saved = shift({
            id: '990', entry_source: 'manual_recovery', clocked_in_at: '2026-12-06T09:00:00+10:00', clocked_out_at: '2026-12-06T12:00:00+10:00',
            worked_seconds: 10_800, punches: [],
            recoveries: [{
              id: '1990', recovery_kind: 'outage_shift', recovery_source: 'missed_punch', entry_kind: 'completed_work', reason: 'Prep for the lunch rush',
              occurred_at: '2026-12-07T09:00:00+10:00', work_date: '2026-12-06', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam',
              actor_name: 'Demo Worker', changes_summary: { summary: 'Logged completed work' },
            }],
          });
          return { action: 'manual_recovery', action_key: body.action_key, saved: true, status: 'completed', timezone: 'Pacific/Guam', recovery: (saved.recoveries as unknown[])[0], shift: saved };
        },
      });
      await page.goto(`/clock?${tenantQuery}`);
      await page.getByRole('button', { name: 'Log completed work' }).click();
      const form = page.getByTestId('completed-work-form');
      await form.getByLabel('Completed work site').selectOption('102');
      await form.getByLabel('Completed work category').selectOption('201');
      await form.getByLabel('Date (Guam time)').fill('2026-12-06');
      await form.getByLabel('Start time').fill('09:00');
      await form.getByLabel('End time').fill('12:00');
      await form.getByLabel('Note (optional)').fill('Prep for the lunch rush');
      await expect(form.getByLabel('Completed work site')).toHaveValue('102');
      await expect(form.getByLabel('Completed work category')).toHaveValue('201');
      await form.getByLabel('Completed work category').scrollIntoViewIfNeeded();
      await shot(page, 'wt2a-03-log-work-yesterday-keeps-job');
      await form.getByRole('button', { name: 'Send for approval' }).click();
      const saved = page.getByTestId('completed-work-saved');
      await expect(saved).toContainText('Completed work saved (3h) and sent to your manager for approval.');
      await expect(saved).toBeInViewport();
      expect(posts[0]).toMatchObject({ site_id: '102', work_category_id: '201', clocked_in_at: '2026-12-06T09:00:00+10:00' });
      await shot(page, 'wt2a-04-log-work-confirmation-in-view');
    });

    test('#5 Request change starts from the 31 minutes the history shows', async ({ page }) => {
      await mockClock(page, '2026-12-07T09:00:00+10:00', { state: { recent_shifts: [withMeal] }, entries: [mealEntry] });
      await page.goto(`/clock?${tenantQuery}`);
      const row = page.getByTestId('entry-changes-802');
      await expect(page.getByRole('list', { name: 'Recent shifts' }).getByTestId('shift-break-totals')).toHaveText('Unpaid lunch 31m');
      await row.getByRole('button', { name: 'Request change' }).click();
      const form = row.getByRole('form', { name: 'Request a change' });
      await expect(form.getByLabel('Unpaid break (minutes)')).toHaveValue('31');
      await form.getByLabel('Unpaid break (minutes)').scrollIntoViewIfNeeded();
      await shot(page, 'wt2a-05-request-change-break-31');
    });
  });
}
