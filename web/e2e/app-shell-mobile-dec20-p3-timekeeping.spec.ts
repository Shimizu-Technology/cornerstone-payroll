import { expect, test, type Page } from '@playwright/test';
import { cleanWaitingShift, mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// The supervisor's shift review: a refused overlap names the other shift, and break minutes match
// the worker's phone. Every call is mocked with fictional people. Set CAPTURE_EVIDENCE=1 to write
// docs/evidence/p3-dec20-timekeeping/.
const EVIDENCE_DIR = '../docs/evidence/p3-dec20-timekeeping';
const OVERLAP = 'This overlaps their 7:15 PM shift.';

// A 31 min 40 sec unpaid lunch.
const breaks = { unpaid_break_seconds: 1_900, paid_break_seconds: 0 };
const shift = {
  ...cleanWaitingShift, breaks: [],
  original: { ...cleanWaitingShift.original, ...breaks },
  effective: { ...cleanWaitingShift.effective, ...breaks, corrected: true },
};

async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.waitForTimeout(800); // the drawer finishes sliding in
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png` });
}

for (const viewport of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  test(`31m on the card and drawer, and a plain overlap refusal at ${viewport.width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await mockPhoneLayoutApi(page, false, { reviewBatches: true });
    await page.route('**/api/v1/admin/timekeeping_reviews/batches', (route) =>
      route.fulfill({ contentType: 'application/json', body: JSON.stringify({ batches: [] }) }));
    await page.route(/\/admin\/timekeeping_reviews(\?.*)?$/, (route) => route.fulfill({
      contentType: 'application/json',
      body: JSON.stringify({
        company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 0,
        assigned_review_groups: [{ id: 3, name: 'Kitchen', code: 'KITCHEN', status: 'active' }],
        summary: {
          total_shifts: 1, pending_count: 1, approved_count: 0, denied_count: 0, needs_correction_count: 0, exceptions_count: 0, overtime_flagged_count: 0,
        },
        shifts: [shift], cutoff_controls_enabled: false, can_correct_locked_time: true, pagination: { next_cursor: null },
      }),
    }));
    await page.route(`**/api/v1/admin/timekeeping_reviews/shifts/${shift.id}`, (route) =>
      route.fulfill({ contentType: 'application/json', body: JSON.stringify({ shift, can_correct_locked_time: true }) }));
    await page.route(`**/api/v1/admin/timekeeping_reviews/shifts/${shift.id}/corrections`, (route) =>
      route.fulfill({ status: 409, contentType: 'application/json', body: JSON.stringify({ code: 'overlapping_shift', error: OVERLAP }) }));

    await page.goto('/companies/1/timekeeping-review');
    const summary = page.getByText('31m unpaid lunch').filter({ visible: true }).first();
    await expect(summary).toBeVisible();
    await summary.evaluate((el) => el.scrollIntoView({ block: 'center' }));
    await capture(page, '03-review-card-31m', viewport.width);

    await page.getByRole('button', { name: /^(Review|Fix) .*shift/ }).filter({ visible: true }).first().click();
    const dialog = page.getByRole('dialog');
    await expect(dialog.getByText('31 min', { exact: true })).toBeVisible();
    await expect(dialog.getByLabel('Lunch, unpaid (minutes)')).toHaveValue('31');
    await dialog.getByLabel('Clock out').fill('2026-12-05T19:20');
    await dialog.getByLabel('Note for employee (required)').fill('Stayed to hand over the kitchen');
    await dialog.getByRole('button', { name: 'Save time edits only' }).click();
    await expect(dialog.getByRole('alert')).toHaveText(OVERLAP);
    await capture(page, '04-review-overlap-named', viewport.width);
  });
}
