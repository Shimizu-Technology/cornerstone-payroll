import { expect, test, type Page, type Route } from '@playwright/test';
import { context, employeeBaseUrl, json, mockEmployeeApi, signIn, tenantQuery } from './employee-fixtures';

// AP-6 at 390px and 1280px: Withdraw and Request change on a pending logged
// entry, a pending change request, and the read-only Withdrawn list. Every
// call is mocked with fictional data. Set E2E_SCREENSHOT_DIR to save screenshots.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
test.use({ baseURL: employeeBaseUrl, viewport: { width: 390, height: 844 }, deviceScaleFactor: 2, timezoneId: 'Pacific/Guam' });

async function snap(page: Page, name: string): Promise<void> {
  if (!screenshotDir) return;
  const width = page.viewportSize()?.width ?? 390;
  const grow = await page.addStyleTag({ content: '.emp-shell{height:auto!important}.emp-main{overflow:visible!important}.emp-shell{position:relative!important}.emp-nav{display:none!important}.emp-top{position:static!important}' });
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

async function expectTargets(page: Page, names: string[]): Promise<void> {
  for (const name of names) {
    const box = await page.getByRole('button', { name, exact: true }).first().boundingBox();
    expect(box?.height ?? 0, name).toBeGreaterThanOrEqual(44);
  }
}

const logged = {
  id: '801', status: 'completed', entry_source: 'manual_recovery', timezone: 'Pacific/Guam',
  clocked_in_at: '2026-12-06T08:00:00+10:00', clocked_out_at: '2026-12-06T12:00:00+10:00',
  clock_in_work_date: '2026-12-06', clock_out_work_date: '2026-12-06', workweek_started_on: '2026-12-06',
  crosses_midnight: false, worked_seconds: 14_400, paid_break_seconds: 0, unpaid_break_seconds: 0, active_break: null,
  punches: [], breaks: [], exceptions: [], recoveries: [],
};
const phoneShift = {
  ...logged, id: '790', entry_source: 'phone',
  clocked_in_at: '2026-12-05T09:00:00+10:00', clocked_out_at: '2026-12-05T17:00:00+10:00',
  clock_in_work_date: '2026-12-05', clock_out_work_date: '2026-12-05', workweek_started_on: '2026-11-29', worked_seconds: 27_000, unpaid_break_seconds: 1800,
};
const effective = (shift: typeof logged) => ({
  clocked_in_at: new Date(shift.clocked_in_at).toISOString(), clocked_out_at: new Date(shift.clocked_out_at).toISOString(),
  unpaid_break_seconds: shift.unpaid_break_seconds,
});
const pendingChange = {
  id: '55', shift_id: '790', kind: 'change', status: 'pending', reason: 'Clocked out late, left at 4:30',
  requested_clocked_in_at: '2026-12-04T23:00:00.000000Z', requested_clocked_out_at: '2026-12-05T06:30:00.000000Z',
  requested_unpaid_break_seconds: 1800, requested_at: '2026-12-06T23:00:00.000000Z', decided_at: null, decision_reason: null,
};

interface EntryMock { withdrawn: boolean; posts: Array<{ path: string; body: Record<string, unknown> }> }

async function mockClock(page: Page): Promise<EntryMock> {
  const state: EntryMock = { withdrawn: false, posts: [] };
  await page.clock.setFixedTime(new Date('2026-12-07T09:00:00+10:00'));
  await mockEmployeeApi(page, { context: { ...context, features: { ...context.features, phone_clock: true } } });
  await page.route('**/api/v1/employee/clock**', async (route: Route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname.replace(/^.*\/api\/v1/, '');
    if (path === '/employee/clock') {
      return json(route, {
        status: 'clocked_out', can_clock: true, timezone: 'Pacific/Guam', server_now: '2026-12-07T09:00:00+10:00', local_date: '2026-12-07',
        break_types: ['paid_rest', 'unpaid_meal'], rest_break_minutes: 10, minimum_unpaid_meal_minutes: 30, meal_relief_question: true,
        active_shift: null, recent_shifts: state.withdrawn ? [phoneShift] : [logged, phoneShift],
      });
    }
    if (path === '/employee/clock/entry_changes') {
      const phoneRow = {
        shift_id: '790', can_withdraw: false, withdraw_blocked_reason: 'Only an entry you logged yourself can be withdrawn.',
        can_request_change: false, change_blocked_reason: null, effective: effective(phoneShift), change_request: pendingChange,
      };
      return json(route, state.withdrawn
        ? {
          shifts: [phoneRow],
          withdrawn_entries: [{
            shift_id: '801', clocked_in_at: effective(logged).clocked_in_at, clocked_out_at: effective(logged).clocked_out_at,
            clock_in_work_date: '2026-12-06', worked_seconds: 14_400, timezone: 'Pacific/Guam',
            withdrawn_at: '2026-12-06T23:05:00.000000Z', reason: 'Logged the wrong day',
          }],
        }
        : {
          shifts: [
            { shift_id: '801', can_withdraw: true, withdraw_blocked_reason: null, can_request_change: true, change_blocked_reason: null, effective: effective(logged), change_request: null },
            phoneRow,
          ],
          withdrawn_entries: [],
        });
    }
    if (path === '/employee/clock/entry_changes/withdrawals' && request.method() === 'POST') {
      state.posts.push({ path, body: request.postDataJSON() as Record<string, unknown> });
      state.withdrawn = true;
      return json(route, { withdrawal: { ...pendingChange, id: '56', shift_id: '801', kind: 'withdrawal', status: 'withdrawn', reason: 'Logged the wrong day' } }, 201);
    }
    return route.fulfill({ status: 404 });
  });
  return state;
}

for (const width of [390, 1280]) {
  test.describe(`withdraw and request change at ${width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
      await signIn(page);
    });

    test('a logged entry offers Withdraw and Request change; a pending request shows its status', async ({ page }) => {
      await mockClock(page);
      await page.goto(`/clock?${tenantQuery}`);
      const row = page.getByTestId('entry-changes-801');
      await expect(row.getByRole('button', { name: 'Withdraw', exact: true })).toBeVisible();
      await expect(page.getByTestId('entry-changes-790').getByTestId('entry-change-status')).toContainText('Sent for approval');
      await expectTargets(page, ['Withdraw', 'Request change']);
      await expectNoSidewaysScroll(page);
      await row.scrollIntoViewIfNeeded();
      await snap(page, 'entry-01-controls-and-pending');

      await row.getByRole('button', { name: 'Request change' }).click();
      await expect(row.getByRole('form', { name: 'Request a change' })).toBeVisible();
      // Scoped to this form: Log completed work has its own Send for approval.
      const sendBox = await row.getByRole('form', { name: 'Request a change' }).getByRole('button', { name: 'Send for approval', exact: true }).boundingBox();
      expect(sendBox?.height ?? 0).toBeGreaterThanOrEqual(44);
      await expectNoSidewaysScroll(page);
      await snap(page, 'entry-02-request-change-form');
    });

    test('withdrawing asks for a reason and lists the entry as Withdrawn', async ({ page }) => {
      const state = await mockClock(page);
      await page.goto(`/clock?${tenantQuery}`);
      const row = page.getByTestId('entry-changes-801');
      await row.getByRole('button', { name: 'Withdraw', exact: true }).click();
      await row.getByLabel('Reason').fill('Logged the wrong day');
      await expectTargets(page, ['Withdraw entry', 'Keep it']);
      await snap(page, 'entry-03-withdraw-form');
      await row.getByRole('button', { name: 'Withdraw entry' }).click();

      const list = page.getByRole('list', { name: 'Withdrawn entries' });
      await expect(list).toContainText('Withdrawn');
      await expect(list).toContainText('Logged the wrong day');
      await expect(page.getByTestId('entry-changes-801')).toHaveCount(0);
      expect(state.posts).toHaveLength(1);
      expect(state.posts[0].body).toMatchObject({ shift_id: '801', reason: 'Logged the wrong day' });
      await expectNoSidewaysScroll(page);
      await list.scrollIntoViewIfNeeded();
      await snap(page, 'entry-04-withdrawn-list');
    });
  });
}
