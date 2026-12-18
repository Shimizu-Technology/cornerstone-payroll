import { expect, test, type Page } from '@playwright/test';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// AP-5 at phone and desktop widths, every API call mocked with made-up people:
// all-or-nothing bulk approval (up to 100), the 15-minute single-shift Undo, and
// the client portal's Switch work on Team. CAPTURE_EVIDENCE=1 also saves the
// screenshots under docs/evidence/ap5-atomic-bulk-undo-client-switch/.

const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 900 },
];
const EVIDENCE_DIR = '../docs/evidence/ap5-atomic-bulk-undo-client-switch';

async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage: false });
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
  expect(overflow).toBeLessThanOrEqual(0);
}

const now = () => new Date().toISOString();

const whosWorking = () => ({
  company_id: 1,
  timezone: 'Pacific/Guam',
  as_of: now(),
  work_date: '2026-12-07',
  working: [
    {
      employee_id: 55, full_name: 'Ana Cruz', shift_id: '501', status: 'working', clocked_in_at: '2026-12-07T08:56:00+10:00',
      worked_seconds_so_far: 4_140, on_break_since: null, break_type: null, work_category_id: '1', work_category_name: 'Front counter',
      site_name: 'Main Kitchen', allowed_work_categories: [{ id: '1', name: 'Front counter' }, { id: '2', name: 'Prep line' }],
      attendance: {
        status: 'on_time', capture_channel: 'phone', flexible_hours: false, unscheduled_review_required: false, scheduled_shift_id: '901',
        scheduled_starts_at: '2026-12-07T09:00:00+10:00', scheduled_ends_at: '2026-12-07T17:00:00+10:00', early_clock_in_minutes: 5,
        minutes_from_scheduled_start: -4,
      },
    },
  ],
  scheduled_not_clocked_in: [],
  break_types: ['paid_rest', 'unpaid_meal'],
  summary: { working_count: 1, on_break_count: 0, starting_count: 0, late_count: 0, missed_count: 0, upcoming_count: 0 },
});

const activity = {
  company_id: 1,
  timezone: 'Pacific/Guam',
  week_start: '2026-12-06',
  week_end: '2026-12-12',
  previous_week_start: '2026-11-29',
  next_week_start: '2026-12-13',
  workers: [
    { employee_id: 55, full_name: 'Ana Cruz', scheduled_seconds: 28_800, scheduled_count: 1, worked_seconds: 4_140, shift_count: 1,
      early_count: 0, on_time_count: 1, late_count: 0, unscheduled_count: 0, review_flag_count: 0, currently: 'working' },
  ],
  recordable_workers: [{ employee_id: 55, full_name: 'Ana Cruz' }],
  refused_clock_ins: [],
  break_types: ['paid_rest', 'unpaid_meal'],
  summary: { worker_count: 1, scheduled_seconds: 28_800, worked_seconds: 4_140, late_count: 0, review_flag_count: 0,
    refused_clock_in_count: 0, refused_clock_ins_truncated: false },
};

for (const viewport of VIEWPORTS) {
  test.describe(`AP-5 review and team at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
    });

    test('an all-or-nothing bulk approval lists the shift that stopped it and saves none', async ({ page }) => {
      await mockPhoneLayoutApi(page, false, { reviewBatches: true });
      await page.route('**/api/v1/admin/timekeeping_reviews/batches', (route) =>
        route.fulfill({ contentType: 'application/json', body: JSON.stringify({ batches: [] }) }));
      await page.route('**/api/v1/admin/timekeeping_reviews/bulk_decisions', (route) => {
        const requested = (route.request().postDataJSON() as { items: unknown[] }).items.length;
        return route.fulfill({
        status: 409,
        contentType: 'application/json',
        body: JSON.stringify({
          code: 'bulk_review_refused',
          error: `Nothing was saved. 1 of ${requested} selected shifts can't be approved right now. Refresh, then fix or unselect it and try again.`,
          requested,
          saved: 0,
          refused: [{ shift_id: '102', code: 'stale_review_revision',
            message: 'This shift or its review evidence was updated. Refresh to inspect the latest evidence before saving.' }],
        }),
        });
      });

      await page.goto('/companies/1/timekeeping-review');
      await expect(page.getByRole('heading', { level: 1, name: 'Review shifts' })).toBeVisible();
      const bar = page.getByTestId('bulk-review-bar');
      await expect(bar.getByText('Up to 100 at a time · all or nothing')).toBeVisible();
      await bar.getByLabel('Select every eligible shift on this page').check();
      await bar.getByRole('button', { name: 'Approve selected' }).click();

      const dialog = page.getByRole('dialog');
      await expect(dialog.getByText(/All or nothing/)).toBeVisible();
      await dialog.getByLabel('Bulk review reason').fill('Matches the posted schedule');
      await dialog.getByRole('button', { name: /^Approve \d+$/ }).click();
      await expect(dialog.getByText(/Nothing was saved\. 1 of \d+ selected shifts/)).toBeVisible();
      await expect(dialog.getByRole('list', { name: 'Shifts that stopped this bulk review' })).toBeVisible();
      await expectNoSidewaysScroll(page);
      await capture(page, 'review-01-bulk-all-or-nothing-refused', viewport.width);
    });

    test('a single approval offers Undo for 15 minutes', async ({ page }) => {
      await mockPhoneLayoutApi(page, false, { reviewBatches: true });
      await page.route('**/api/v1/admin/timekeeping_reviews/batches', (route) =>
        route.fulfill({ contentType: 'application/json', body: JSON.stringify({ batches: [] }) }));

      await page.goto('/companies/1/timekeeping-review');
      await page.getByRole('button', { name: "Approve Ben Santos's shift" }).click();
      const notice = page.getByTestId('single-undo-notice');
      await expect(notice.getByText(/You can undo it for 15 more minutes/)).toBeVisible();
      // No toast floats over the notice.
      await expect(page.locator('[data-feedback-portal] [data-feedback-tone]')).toHaveCount(0);
      await notice.getByRole('button', { name: 'Undo' }).click();
      await expect(notice.getByLabel('Undo approval reason')).toBeVisible();
      await notice.getByLabel('Undo approval reason').fill('Approved the wrong day');
      await expectNoSidewaysScroll(page);
      await notice.scrollIntoViewIfNeeded();
      await capture(page, 'review-02-single-shift-undo', viewport.width);
    });

    test('a client manager switches a worker to another category from Team', async ({ page }) => {
      await mockPhoneLayoutApi(page, true);
      let switchPath = '';
      await page.route('**/api/v1/client/timekeeping_team/whos_working', (route) =>
        route.fulfill({ contentType: 'application/json', body: JSON.stringify(whosWorking()) }));
      await page.route('**/api/v1/client/timekeeping_team/activity**', (route) =>
        route.fulfill({ contentType: 'application/json', body: JSON.stringify(activity) }));
      await page.route('**/api/v1/*/timekeeping_team/staff_assisted_category_switches', (route) => {
        switchPath = new URL(route.request().url()).pathname;
        return route.fulfill({
          status: 201,
          contentType: 'application/json',
          body: JSON.stringify({
            action: 'staff_assisted_switch_work_category', saved: true, employee_id: 55, actor_name: 'Demo Owner',
            switch: { id: '9', to_work_category_name: 'Prep line', switched_at: '2026-12-07T09:30:00+10:00', reason: 'Moved to prep' },
          }),
        });
      });

      await page.goto('/companies/1/timekeeping-team');
      const switchButton = page.getByRole('button', { name: 'Switch work' });
      await expect(switchButton).toBeVisible();
      await expectNoSidewaysScroll(page);
      await switchButton.scrollIntoViewIfNeeded();
      await capture(page, 'team-01-client-switch-work-button', viewport.width);

      await switchButton.click();
      const dialog = page.getByRole('dialog');
      await dialog.getByLabel('Switched to').selectOption('2');
      await dialog.getByLabel('Reason').fill('Moved to the prep line');
      await capture(page, 'team-02-client-switch-work-dialog', viewport.width);
      await dialog.getByRole('button', { name: 'Record switch' }).click();
      await expect(page.getByText(/Recorded Ana Cruz's switch to Prep line/)).toBeVisible();
      expect(switchPath).toBe('/api/v1/client/timekeeping_team/staff_assisted_category_switches');
    });
  });
}
