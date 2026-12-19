import { expect, test, type Page } from '@playwright/test';
import { cleanWaitingShift, mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// WT2-C shift-review fixes from the Dec 19 walkthrough, at phone (390px) and
// desktop (1280px) widths, all API calls mocked with fictional demo people:
//   #6 a refused time edit says why beside the Save buttons, without scrolling
//   #7 a note alone never turns on Save time edits only
//   #8 a stop time the worker entered ("I stopped earlier") says so, and when
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under
// docs/evidence/wt2c-shift-review-p2/.

const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 900 },
];
const EVIDENCE_DIR = '../docs/evidence/wt2c-shift-review-p2';
const OVERLAP = 'The corrected interval overlaps another shift for this worker.';

const stoppedEarlierShift = {
  ...cleanWaitingShift,
  has_exceptions: true,
  original: {
    ...cleanWaitingShift.original, clocked_in_at: '2026-12-05T08:00:00+10:00', clocked_out_at: '2026-12-05T14:23:00+10:00',
    worked_seconds: 22980, paid_break_seconds: 0, unpaid_break_seconds: 0,
  },
  effective: {
    ...cleanWaitingShift.effective, clocked_in_at: '2026-12-05T08:00:00+10:00', clocked_out_at: '2026-12-05T14:23:00+10:00',
    worked_seconds: 22980, paid_break_seconds: 0, unpaid_break_seconds: 0,
  },
  compensable_time: { ...cleanWaitingShift.compensable_time, known_compensable_worked_seconds: 22980, original_worked_seconds: 22980 },
  punches: [
    { id: '1031', punch_type: 'clock_in', capture_channel: 'kiosk', occurred_at: '2026-12-05T08:00:00+10:00', work_date: '2026-12-05', timezone: 'Pacific/Guam', notes: null, worker_entered_at: null },
    { id: '1032', punch_type: 'clock_out', capture_channel: 'kiosk', occurred_at: '2026-12-05T14:23:00+10:00', work_date: '2026-12-05', timezone: 'Pacific/Guam', notes: null, worker_entered_at: '2026-12-05T14:43:00+10:00' },
  ],
  exceptions: [{
    id: '91', shift_id: '103', exception_type: 'stale_shift_review', authority_kind: 'worker_report', capture_channel: 'kiosk',
    work_date: '2026-12-05', related_shift_id: null, worker_consented: false, employer_consented: false, extraordinary_emergency: false,
    reason: 'The worker said they stopped earlier and entered the time they stopped on the time clock, so a manager should confirm the clock-out time.',
    evidence_summary: 'Clock-out at a stated 2:23 PM, entered at 2:43 PM (6 h 23 min worked). Worker answer: stopped earlier.',
    recorded_at: '2026-12-05T14:43:00+10:00', actor_user_id: null, actor_name: null, actor_label: 'Demo tablet',
  }],
  history: [
    { kind: 'clock_in', occurred_at: '2026-12-05T08:00:00+10:00', actor: 'Kiosk', channel: 'kiosk', reason: null, summary: 'Clock-in' },
    { kind: 'clock_out', occurred_at: '2026-12-05T14:23:00+10:00', actor: 'Kiosk', channel: 'worker', reason: null, summary: 'Worker-entered clock-out (recorded at 2:43 PM)' },
  ],
};

async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  // Let the drawer finish sliding in and the history arrow finish turning.
  await page.waitForTimeout(800);
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage: false });
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
  expect(overflow).toBeLessThanOrEqual(0);
}

for (const viewport of VIEWPORTS) {
  test.describe(`WT2-C shift-review fixes at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
      await mockPhoneLayoutApi(page, false, { reviewBatches: true });
      await page.route('**/api/v1/admin/timekeeping_reviews/batches', (route) =>
        route.fulfill({ contentType: 'application/json', body: JSON.stringify({ batches: [] }) }));
    });

    test('a refused time edit says why beside the Save buttons, in view without scrolling (#6)', async ({ page }) => {
      await page.route('**/api/v1/admin/timekeeping_reviews/shifts/101/corrections', (route) =>
        route.fulfill({ status: 409, contentType: 'application/json', body: JSON.stringify({ code: 'overlapping_shift', error: OVERLAP }) }));
      await page.goto('/companies/1/timekeeping-review');
      await page.getByRole('button', { name: "Review Ana Cruz's shift" }).click();
      const dialog = page.getByRole('dialog');
      await dialog.getByLabel('Clock out').fill('2026-12-05T19:15');
      await dialog.getByLabel('Note for employee (required)').fill('Stayed to hand over the kitchen');
      await dialog.getByRole('button', { name: 'Save time edits only' }).click();

      const alert = dialog.getByRole('alert');
      await expect(alert).toHaveText(OVERLAP);
      await expect(alert).toBeInViewport({ ratio: 0.95 });
      await expect(dialog.getByRole('button', { name: 'Save & approve' })).toBeInViewport({ ratio: 0.95 });
      await expectNoSidewaysScroll(page);
      await capture(page, '01-refused-edit-beside-save', viewport.width);

      await dialog.getByLabel('Clock out').fill('2026-12-05T18:45');
      await expect(dialog.getByRole('alert')).toHaveCount(0);
    });

    test('a note alone keeps Save time edits only off (#7)', async ({ page }) => {
      await page.goto('/companies/1/timekeeping-review');
      await page.getByRole('button', { name: "Review Ana Cruz's shift" }).click();
      const dialog = page.getByRole('dialog');
      await dialog.getByLabel(/Note for employee/).fill('Checked with the shift lead');
      const save = dialog.getByRole('button', { name: 'Save time edits only' });
      await expect(save).toBeDisabled();
      await expect(dialog.getByText(/No time or break changed yet/)).toBeVisible();
      await dialog.getByLabel('Clock out').evaluate((el) => el.scrollIntoView({ block: 'start' }));
      await expectNoSidewaysScroll(page);
      await capture(page, '02-note-only-save-off', viewport.width);

      const clockOut = dialog.getByLabel('Clock out');
      const original = await clockOut.inputValue();
      await clockOut.fill('2026-12-05T18:45');
      await expect(save).toBeEnabled();
      await clockOut.fill(original);
      await expect(save).toBeDisabled();
    });

    test('a worker-entered stop time says so on the card, in the drawer and in the history (#8)', async ({ page }) => {
      await page.route(/\/admin\/timekeeping_reviews(\?.*)?$/, async (route) => {
        const workspace = {
          company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 0,
          assigned_review_groups: [{ id: 3, name: 'North Operations', code: 'NORTH', status: 'active' }],
          summary: { total_shifts: 1, pending_count: 1, approved_count: 0, denied_count: 0, needs_correction_count: 0, exceptions_count: 1, overtime_flagged_count: 0 },
          shifts: [stoppedEarlierShift], cutoff_controls_enabled: false, can_correct_locked_time: true, pagination: { next_cursor: null },
        };
        await route.fulfill({ contentType: 'application/json', body: JSON.stringify(workspace) });
      });
      await page.route('**/api/v1/admin/timekeeping_reviews/shifts/103', (route) =>
        route.fulfill({ contentType: 'application/json', body: JSON.stringify({ shift: stoppedEarlierShift, can_correct_locked_time: true }) }));
      await page.goto('/companies/1/timekeeping-review');

      const card = page.getByTestId('shift-row-103');
      await expect(card.getByText('Worker-entered stop time (recorded at 2:43 PM)')).toBeVisible();
      await card.evaluate((el) => el.scrollIntoView({ block: 'center' }));
      await expectNoSidewaysScroll(page);
      await capture(page, '03-worker-entered-card', viewport.width);

      await card.getByRole('button', { name: "Review Ben Santos's shift" }).click();
      const dialog = page.getByRole('dialog');
      const hint = dialog.getByText('Worker entered 2:23 PM as their stop time (recorded at 2:43 PM)');
      await hint.evaluate((el) => el.scrollIntoView({ block: 'center' }));
      await expect(hint).toBeVisible();
      await capture(page, '04-worker-entered-clock-out', viewport.width);

      await dialog.getByText(/History & audit log/).click();
      const timeline = dialog.getByRole('region', { name: 'Shift timeline' });
      await expect(timeline.getByText('Worker-entered clock-out (recorded at 2:43 PM)')).toBeVisible();
      await expect(dialog.getByText(/clock out \(Time clock\)/i)).toHaveCount(0);
      await timeline.evaluate((el) => el.scrollIntoView({ block: 'start' }));
      await expectNoSidewaysScroll(page);
      await capture(page, '05-worker-entered-timeline', viewport.width);
    });
  });
}
