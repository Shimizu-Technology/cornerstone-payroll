import { expect, test, type Page } from '@playwright/test';
import { cleanWaitingShift, mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// The manager's short-lunch note (Dec 26, 2026) at 390 and 1280 px, every API
// call mocked with made-up people: an unpaid lunch under 20 minutes reads in
// plain words on the review row, beside Mark lunch paid in the shift drawer,
// next to the missed-lunch note when both apply, and on the team view.
//
// Set CAPTURE_EVIDENCE=1 to write screenshots to docs/evidence/short-lunch-note/
// (CAPTURE_PREFIX=before- names a capture of the old screens).
const EVIDENCE_DIR = '../docs/evidence/short-lunch-note';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];
const NOTE = "Short lunch: 12 minutes. It's unpaid. If they kept working or it was just a quick break, mark it paid.";

async function shot(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${width}-${name}.png` });
}

type Shift = typeof cleanWaitingShift;
const person = (id: number, name: string, inAt: string, outAt: string, over: Partial<Shift>): Shift => {
  const times = { ...cleanWaitingShift.effective, clocked_in_at: inAt, clocked_out_at: outAt, paid_break_seconds: 0, unpaid_break_seconds: 720 };
  return {
    ...cleanWaitingShift, id: String(id), employee: { id, full_name: name, status: 'active' },
    original: { ...cleanWaitingShift.original, ...times }, effective: times,
    source_revision: { ...cleanWaitingShift.source_revision, shift_id: String(id), revision_token: `s${id}:c0:d0` }, ...over,
  };
};

const lunch = (shiftId: number, breakId: string, start: string, end: string) => ({
  id: breakId, break_type: 'unpaid_meal' as const, minimum_unpaid_meal_seconds: 0, status: 'completed' as const, paid: false,
  qualifying_unpaid_meal: true, started_at: start, ended_at: end, duration_seconds: 720, notes: null, break_type_label: 'Lunch',
  shift_id: String(shiftId),
});

const shortLunch = (shiftId: number, breakId: string, start: string, end: string) => ({
  break_id: breakId, shift_id: String(shiftId), work_date: '2026-12-05', label: 'Lunch', started_at: start, ended_at: end, duration_seconds: 720,
});

const paidSource = (breakId: string, start: string, end: string) => ({
  break_id: breakId, label: 'Lunch', started_at: start, ended_at: end, duration_seconds: 720, meal_relief_source: 'company_policy',
  marked_paid: false, worker_report: null,
});

const withNote = process.env.CAPTURE_PREFIX !== 'before-';
const shifts: Shift[] = [
  person(301, 'Juniper Testwell', '2026-12-05T08:00:00+10:00', '2026-12-05T12:30:00+10:00', {
    breaks: [lunch(301, '91', '2026-12-05T10:00:00+10:00', '2026-12-05T10:12:00+10:00')],
    lunch_paid_sources: [paidSource('91', '2026-12-05T10:00:00+10:00', '2026-12-05T10:12:00+10:00')],
    ...(withNote ? { short_lunches: [shortLunch(301, '91', '2026-12-05T00:00:00Z', '2026-12-05T00:12:00Z')] } : {}),
    compensable_time: { ...cleanWaitingShift.compensable_time, known_compensable_worked_seconds: 15480, original_worked_seconds: 15480 },
  }),
  person(302, 'Orrin Samplefield', '2026-12-05T07:00:00+10:00', '2026-12-05T14:00:00+10:00', {
    has_exceptions: true,
    breaks: [lunch(302, '92', '2026-12-05T09:00:00+10:00', '2026-12-05T09:12:00+10:00')],
    lunch_paid_sources: [paidSource('92', '2026-12-05T09:00:00+10:00', '2026-12-05T09:12:00+10:00')],
    ...(withNote ? { short_lunches: [shortLunch(302, '92', '2026-12-04T23:00:00Z', '2026-12-04T23:12:00Z')] } : {}),
    policy_summary: { meal_required: true, qualifying_unpaid_meal_taken: false, meal_rule_exempt: false, minor_break_missing: false },
    compensable_time: { ...cleanWaitingShift.compensable_time, known_compensable_worked_seconds: 24480, original_worked_seconds: 24480 },
  }),
];

async function mockScreens(page: Page): Promise<void> {
  await mockPhoneLayoutApi(page);
  await page.route(/\/api\/v1\/admin\/timekeeping_reviews(\?|$)/, async (route) => {
    await route.fulfill({ json: {
      company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 0, assigned_review_groups: [{ id: 3, name: 'North Operations', code: 'NORTH', status: 'active' }],
      summary: { total_shifts: 2, pending_count: 2, approved_count: 0, denied_count: 0, needs_correction_count: 0, exceptions_count: 1, overtime_flagged_count: 0 },
      cutoff_controls_enabled: false, review_batches_available: false, can_correct_locked_time: true, pagination: { next_cursor: null }, shifts,
    } });
  });
  await page.route(/\/api\/v1\/admin\/timekeeping_reviews\/shifts\/\d+$/, async (route) => {
    const id = new URL(route.request().url()).pathname.split('/').pop();
    await route.fulfill({ json: { shift: { ...(shifts.find((row) => row.id === id) ?? shifts[0]), history: [] }, can_correct_locked_time: true } });
  });
  await page.route('**/api/v1/admin/timekeeping_team/whos_working', async (route) => {
    await route.fulfill({ json: {
      company_id: 1, timezone: 'Pacific/Guam', as_of: '2026-12-07T10:05:00+10:00', work_date: '2026-12-07', working: [], scheduled_not_clocked_in: [],
      summary: { working_count: 0, on_break_count: 0, starting_count: 0, late_count: 0, missed_count: 0, upcoming_count: 0 },
    } });
  });
  await page.route(/\/api\/v1\/admin\/timekeeping_team\/activity/, async (route) => {
    const worker = (id: number, name: string, worked: number, notes: unknown[]) => ({
      employee_id: id, full_name: name, scheduled_seconds: 0, scheduled_count: 0, worked_seconds: worked, shift_count: 1, early_count: 0,
      on_time_count: 0, late_count: 0, unscheduled_count: 1, review_flag_count: 0, currently: 'off', ...(withNote ? { short_lunches: notes } : {}),
    });
    await route.fulfill({ json: {
      company_id: 1, timezone: 'Pacific/Guam', week_start: '2026-11-29', week_end: '2026-12-05', previous_week_start: '2026-11-22',
      next_week_start: '2026-12-06',
      workers: [
        worker(301, 'Juniper Testwell', 15480, [shortLunch(301, '91', '2026-12-05T00:00:00Z', '2026-12-05T00:12:00Z')]),
        worker(302, 'Orrin Samplefield', 24480, [shortLunch(302, '92', '2026-12-04T23:00:00Z', '2026-12-04T23:12:00Z')]),
      ],
      recordable_workers: [], refused_clock_ins: [],
      summary: { worker_count: 2, scheduled_seconds: 0, worked_seconds: 39960, late_count: 0, review_flag_count: 0, refused_clock_in_count: 0, refused_clock_ins_truncated: false },
    } });
  });
}

for (const viewport of VIEWPORTS) {
  test.describe(`Short lunch note at ${viewport.width}px`, () => {
    test.use({ viewport, timezoneId: 'Pacific/Guam', colorScheme: 'light' });

    test('shows the note on the review row, beside Mark lunch paid, and on the team view', async ({ page }) => {
      await mockScreens(page);
      await page.goto('/companies/1/timekeeping-review');

      const row = page.getByTestId('shift-row-301');
      await expect(row).toBeVisible();
      const both = page.getByTestId('shift-row-302');
      await expect(both.getByTestId('shift-row-policy-reasons')).toHaveText('Missed lunch (over 5 hours without a 30-min lunch)');
      if (withNote) {
        await expect(row.getByTestId('short-lunch-note')).toContainText(NOTE);
        await expect(both.getByTestId('short-lunch-note')).toContainText(NOTE);
      } else {
        await expect(row.getByTestId('short-lunch-note')).toHaveCount(0);
      }
      await both.scrollIntoViewIfNeeded();
      await shot(page, 'review-list', viewport.width);

      await (withNote
        ? row.getByRole('button', { name: "Open Juniper Testwell's shift to mark the lunch paid" })
        : row.getByRole('button', { name: /^(Fix|Review) Juniper Testwell's shift$/ })).click();
      const dialog = page.getByRole('dialog');
      const panel = dialog.getByTestId('lunch-paid-panel');
      await expect(panel).toBeVisible();
      await expect(panel.getByRole('button', { name: 'Mark lunch paid (worked)' })).toBeVisible();
      if (withNote) await expect(panel.getByTestId('short-lunch-note')).toHaveText(NOTE);
      await panel.scrollIntoViewIfNeeded();
      await shot(page, 'drawer', viewport.width);

      await page.goto('/companies/1/timekeeping-team');
      const team = page.getByRole('table');
      await expect(team.getByText('Juniper Testwell')).toBeVisible();
      if (withNote) await expect(team.getByTestId('short-lunch-note')).toHaveCount(2);
      await team.scrollIntoViewIfNeeded();
      await shot(page, 'team', viewport.width);
    });
  });
}
