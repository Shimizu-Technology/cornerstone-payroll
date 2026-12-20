import { expect, test, type Page } from '@playwright/test';
import type { TimekeepingShiftReviewItem } from '../src/services/timekeeping-reviews';
import { cleanWaitingShift, mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// WT2-D, row 55 of the Dec 19 walkthrough: time a worker logged themselves is
// labeled "Worker entry" on Review shifts, and time a manager entered for them
// stays "Manager entry". Phone (390px) and desktop (1280px) widths, all API
// calls mocked with fictional demo people.
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under
// docs/evidence/wt2d-worker-entry-label/.

const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 900 },
];
const EVIDENCE_DIR = '../docs/evidence/wt2d-worker-entry-label';
const IN = '2026-12-05T08:00:00+10:00';
const OUT = '2026-12-05T16:30:00+10:00';

type Punch = TimekeepingShiftReviewItem['punches'][number];
const punch = (id: string, type: string, channel: string, enteredBy: Punch['entered_by'], extra: Partial<Punch> = {}): Punch => ({
  id, punch_type: type, capture_channel: channel, entered_by: enteredBy, occurred_at: type === 'clock_in' ? IN : OUT,
  work_date: '2026-12-05', timezone: 'Pacific/Guam', notes: null, worker_entered_at: null, ...extra,
});

const demoShift = (id: string, name: string, over: Partial<TimekeepingShiftReviewItem>): TimekeepingShiftReviewItem => ({
  ...cleanWaitingShift, id, employee: { id: Number(id), full_name: name, status: 'active' },
  original: { ...cleanWaitingShift.original, clocked_in_at: IN, clocked_out_at: OUT, worked_seconds: 28800 },
  effective: { ...cleanWaitingShift.effective, clocked_in_at: IN, clocked_out_at: OUT, worked_seconds: 28800 },
  ...over,
});

const workerShift = demoShift('201', 'Ana Cruz', {
  entry_source: 'manual_recovery',
  punches: [punch('2011', 'clock_in', 'manual_recovery', 'worker'), punch('2012', 'clock_out', 'manual_recovery', 'worker')],
  history: [
    { kind: 'clock_in', occurred_at: IN, actor: 'Ana Cruz', channel: 'worker', reason: null, summary: 'Worker-entered clock-in' },
    { kind: 'clock_out', occurred_at: OUT, actor: 'Ana Cruz', channel: 'worker', reason: null, summary: 'Worker-entered clock-out' },
    { kind: 'recovery', occurred_at: '2026-12-05T17:00:00+10:00', actor: 'Ana Cruz', channel: 'worker', reason: 'Logged completed work', summary: 'Logged completed work' },
  ],
});
const managerShift = demoShift('202', 'Ben Santos', {
  entry_source: 'manual_recovery',
  punches: [punch('2021', 'clock_in', 'manual_recovery', 'staff'), punch('2022', 'clock_out', 'manual_recovery', 'staff')],
  history: [
    { kind: 'clock_in', occurred_at: IN, actor: 'Demo Supervisor', channel: 'staff_assisted', reason: 'Paper timesheet', summary: 'Staff clock-in' },
    { kind: 'clock_out', occurred_at: OUT, actor: 'Demo Supervisor', channel: 'staff_assisted', reason: 'Paper timesheet', summary: 'Staff clock-out' },
  ],
});
const phoneShift = demoShift('203', 'Cara Demo', {
  punches: [punch('2031', 'clock_in', 'phone', null), punch('2032', 'clock_out', 'manual_recovery', 'worker', { worker_entered_at: '2026-12-05T17:00:00+10:00' })],
});
const kioskShift = demoShift('204', 'Dan Demo', {
  punches: [punch('2041', 'clock_in', 'kiosk', null), punch('2042', 'clock_out', 'kiosk', null)],
});
const shifts = [workerShift, managerShift, phoneShift, kioskShift];

async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.waitForTimeout(800);
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage: false });
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
}

for (const viewport of VIEWPORTS) {
  test(`labels worker, manager and live shifts by who entered them at ${viewport.width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await mockPhoneLayoutApi(page, false, { reviewBatches: true });
    await page.route('**/api/v1/admin/timekeeping_reviews/batches', (route) =>
      route.fulfill({ contentType: 'application/json', body: JSON.stringify({ batches: [] }) }));
    await page.route(/\/admin\/timekeeping_reviews(\?.*)?$/, (route) =>
      route.fulfill({
        contentType: 'application/json',
        body: JSON.stringify({
          company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 0,
          assigned_review_groups: [{ id: 3, name: 'North Operations', code: 'NORTH', status: 'active' }],
          summary: { total_shifts: 4, pending_count: 4, approved_count: 0, denied_count: 0, needs_correction_count: 0, exceptions_count: 0, overtime_flagged_count: 0 },
          shifts, cutoff_controls_enabled: false, can_correct_locked_time: true, pagination: { next_cursor: null },
        }),
      }));
    await page.route(/\/admin\/timekeeping_reviews\/shifts\/20\d$/, (route) => {
      const shift = shifts.find((row) => route.request().url().endsWith(`/${row.id}`));
      return route.fulfill({ contentType: 'application/json', body: JSON.stringify({ shift, can_correct_locked_time: true }) });
    });
    await page.goto('/companies/1/timekeeping-review');

    const card = (id: string) => page.getByTestId(`shift-row-${id}`);
    await expect(card('201')).toContainText('North Operations · Worker entry');
    await expect(card('201')).not.toContainText('Manager entry');
    await expect(card('202')).toContainText('North Operations · Manager entry');
    await expect(card('203')).toContainText('North Operations · Phone clock');
    await expect(card('203')).toContainText('Worker-entered stop time (recorded at 5:00 PM)');
    await expect(card('204')).toContainText('North Operations · Time clock');
    await card('201').evaluate((el) => {
      el.scrollIntoView({ block: 'start' });
      window.scrollBy(0, -90);
    });
    await expectNoSidewaysScroll(page);
    await capture(page, '01-worker-and-manager-cards', viewport.width);

    const open = async (name: string) => {
      await page.getByRole('button', { name: new RegExp(`^(Review|Fix) ${name}'s shift`) }).click();
      const dialog = page.getByRole('dialog');
      await dialog.getByText(/History & audit log/).click();
      return dialog;
    };

    let dialog = await open('Ana Cruz');
    await expect(dialog.getByText('North Operations · Worker entry')).toBeVisible();
    const timeline = dialog.getByRole('region', { name: 'Shift timeline' });
    await expect(timeline.getByText('Worker-entered clock-in')).toBeVisible();
    await expect(dialog.getByText('clock in (Worker entry)')).toBeVisible();
    await expect(dialog).not.toContainText('Manager entry');
    await timeline.evaluate((el) => el.scrollIntoView({ block: 'start' }));
    await expectNoSidewaysScroll(page);
    await capture(page, '02-worker-entry-drawer', viewport.width);
    await dialog.getByRole('button', { name: 'Close shift details' }).click();
    await expect(page.getByRole('dialog')).toHaveCount(0);

    dialog = await open('Ben Santos');
    await expect(dialog.getByText('North Operations · Manager entry')).toBeVisible();
    await expect(dialog.getByText('clock in (Manager entry)')).toBeVisible();
    await expect(dialog).not.toContainText('Worker entry');
  });
}
