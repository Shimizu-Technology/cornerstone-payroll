import nodePath from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test } from '@playwright/test';
import { context, employeeBaseUrl, json, mockEmployeeApi, signIn, tenantQuery } from './employee-fixtures';

// The employee's shift card after an approved change, and the long-day badge. Every call is mocked
// with fictional data. Set CAPTURE_EVIDENCE=1 to write docs/evidence/p3-dec20-timekeeping/.
const EVIDENCE_DIR = nodePath.resolve(nodePath.dirname(fileURLToPath(import.meta.url)), '../../docs/evidence/p3-dec20-timekeeping');

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
test.use({ baseURL: employeeBaseUrl, timezoneId: 'Pacific/Guam' });

const day = { clock_in_work_date: '2026-12-07', clock_out_work_date: '2026-12-07' };
const punch = (id: string, type: string, at: string) => ({
  id, punch_type: type, capture_channel: 'manual_recovery', occurred_at: at, work_date: '2026-12-07', workweek_started_on: '2026-12-06',
  timezone: 'Pacific/Guam',
});
const longDay = (noted: boolean) => ({
  split_shift_exceeds_14_hours: true, overnight_split_shift: true, split_shift_emergency_recorded: noted, workday_meal_waivers: {},
});
const base = {
  status: 'completed', entry_source: 'phone', timezone: 'Pacific/Guam', workweek_started_on: '2026-12-06', crosses_midnight: false,
  paid_break_seconds: 0, unpaid_break_seconds: 0, active_break: null, punches: [], breaks: [], exceptions: [], recoveries: [], review_status: 'approved',
};
const corrected = {
  ...base, ...day, id: '801', clocked_in_at: '2026-12-07T19:22:00+10:00', clocked_out_at: '2026-12-07T23:30:00+10:00', worked_seconds: 14_880,
  punches: [punch('1', 'clock_in', '2026-12-07T19:22:00+10:00'), punch('2', 'clock_out', '2026-12-07T23:30:00+10:00')],
  correction: {
    ...day, revision_number: 1, clocked_in_at: '2026-12-07T19:17:00+10:00', clocked_out_at: '2026-12-07T23:30:00+10:00',
    worked_seconds: 15_180, paid_break_seconds: 0, unpaid_break_seconds: 0,
  },
  policy_summary: longDay(false),
};
const noted = {
  ...base, ...day, id: '800', clocked_in_at: '2026-12-07T08:00:00+10:00', clocked_out_at: '2026-12-07T12:00:00+10:00', worked_seconds: 14_400,
  policy_summary: longDay(true),
};

for (const viewport of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  test(`approved times stand alone and the long-day badge is plain at ${viewport.width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await mockEmployeeApi(page, { context: { ...context, features: { ...context.features, phone_clock: true } } });
    await page.route('**/api/v1/employee/clock**', (route) => {
      const path = new URL(route.request().url()).pathname;
      if (path.endsWith('/employee/clock')) {
        return json(route, {
          status: 'clocked_out', can_clock: true, timezone: 'Pacific/Guam', server_now: '2026-12-08T10:00:00+10:00', local_date: '2026-12-08',
          active_shift: null, recent_shifts: [corrected, noted],
        });
      }
      return path.endsWith('/entry_changes') ? json(route, { shifts: [], withdrawn_entries: [] }) : route.fulfill({ status: 404 });
    });
    await signIn(page);
    await page.goto(`/clock?${tenantQuery}`);

    const rows = page.getByRole('list', { name: 'Recent shifts' }).locator(':scope > li');
    await expect(rows.nth(0).getByTestId('shift-times')).toHaveText(/7:17\sPM.*11:30\sPM/);
    await expect(rows.nth(0).getByText('Long day (over 14h)', { exact: true })).toBeVisible();
    await expect(rows.nth(1).getByText('Long-day note saved', { exact: true })).toBeVisible();
    await expect(page.locator('#emp-main')).not.toContainText(/split >14h/i);

    const punches = rows.nth(0).getByRole('list', { name: 'Saved punches', includeHidden: true });
    await expect(punches).toBeHidden();
    const shot = async (name: string) => {
      if (process.env.CAPTURE_EVIDENCE !== '1') return;
      await rows.nth(0).evaluate((el) => el.scrollIntoView({ block: 'center' }));
      await page.screenshot({ path: nodePath.join(EVIDENCE_DIR, `${viewport.width}-${name}.png`) });
    };
    await shot('01-phone-approved-change');
    await rows.nth(0).getByText('See details', { exact: true }).click();
    const summary = rows.nth(0).getByText('Original punches (before change)');
    expect((await summary.boundingBox())!.height).toBeGreaterThanOrEqual(44);
    await summary.click();
    await expect(punches).toBeVisible();
    await expect(punches).toContainText(/7:22\sPM/);
    await shot('02-phone-original-punches-open');
  });
}
