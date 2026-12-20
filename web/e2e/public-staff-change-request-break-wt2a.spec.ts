import { expect, test } from '@playwright/test';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// Dec 19 QA (WT2-A #5): the reviewer's comparison never rounds a 31m 40s
// unpaid break into the same "32 min" as the request. Every call is mocked
// with fictional data. Set E2E_SCREENSHOT_DIR to save screenshots.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;

const base = {
  id: '55', shift_id: '1', employee_id: '21', worker_name: 'Demo Worker', status: 'pending',
  original: { clocked_in_at: '2026-12-05T23:00:00Z', clocked_out_at: '2026-12-06T04:00:00Z', unpaid_break_seconds: 1900 },
  requested_clocked_in_at: '2026-12-05T23:00:00Z', requested_clocked_out_at: '2026-12-06T04:00:00Z',
  requested_at: '2026-12-06T23:00:00Z', decided_at: null, decided_by_name: null, decision_reason: null,
  source_revision: { correction_revision: 0, decision_number: 0, revision_token: 'tok-1' },
};
const requests = [
  { ...base, reason: 'Lunch was 32 minutes.', requested_unpaid_break_seconds: 1920 },
  { ...base, id: '56', worker_name: 'Demo Worker Two', reason: 'Started at 8:55.', requested_clocked_in_at: '2026-12-05T22:55:00Z', requested_unpaid_break_seconds: null },
];

for (const viewport of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  test(`the change-request comparison shows exact break minutes at ${viewport.width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await mockPhoneLayoutApi(page);
    await page.route(/\/api\/v1\/(admin|client)\/timekeeping_shift_change_requests/, (route) => route.fulfill({
      contentType: 'application/json',
      body: JSON.stringify({ status: 'pending', can_decide: true, requests }),
    }));
    await page.goto('/companies/1/timekeeping-review');
    const breakRow = page.getByTestId('change-request-55');
    await expect(breakRow).toContainText('31 min 40 sec unpaid break');
    await expect(breakRow).toContainText('32 min unpaid break');
    const timeOnly = page.getByTestId('change-request-56');
    await expect(timeOnly).toContainText('No break change');
    await breakRow.scrollIntoViewIfNeeded();
    if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${viewport.width}-wt2a-06-supervisor-break-comparison.png` });
  });
}
