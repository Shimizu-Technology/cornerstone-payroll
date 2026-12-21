import { expect, test, type Page } from '@playwright/test';
import { cleanWaitingShift, mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// W-B2 "Mark lunch paid (worked)" in the shift drawer at phone (390px) and desktop (1280px)
// widths, every call mocked with fictional people: a worker reported working during an unpaid
// lunch, the reviewer marks it paid in one tap, and the drawer reloads to "Marked paid".
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under docs/evidence/wb2-break-lunch-phone-kiosk-ui/.
const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 800 },
];
const EVIDENCE_DIR = '../docs/evidence/wb2-break-lunch-phone-kiosk-ui';

async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/drawer-${width}-${name}.png`, fullPage: false });
}

const lunch = {
  id: '77', break_type: 'unpaid_meal', break_type_label: 'Lunch', status: 'completed', paid: false, qualifying_unpaid_meal: true,
  started_at: '2026-12-05T12:00:00+10:00', ended_at: '2026-12-05T12:30:00+10:00', duration_seconds: 1800, notes: null,
};
const source = (markedPaid: boolean) => ({
  break_id: '77', label: 'Lunch', started_at: lunch.started_at, ended_at: lunch.ended_at, duration_seconds: 1800,
  meal_relief_source: 'company_policy', marked_paid: markedPaid,
  worker_report: { id: '1039', recorded_at: '2026-12-05T16:40:00+10:00', capture_channel: 'phone', status: markedPaid ? 'resolved_paid' : 'waiting' },
});
const reported = {
  ...cleanWaitingShift,
  has_exceptions: true,
  breaks: [lunch],
  lunch_paid_sources: [source(false)],
  exceptions: [{
    id: '1039', exception_type: 'meal_interruption_report', authority_kind: 'worker_report', capture_channel: 'phone', work_date: '2026-12-05',
    related_shift_id: null, worker_consented: true, employer_consented: false, extraordinary_emergency: false,
    reason: 'Worked during lunch', evidence_summary: 'Worker says they worked during their 12:00 PM lunch.',
    recorded_at: '2026-12-05T16:40:00+10:00', actor_user_id: 22, actor_name: 'Ben Santos',
  }],
};
const paid = {
  ...reported,
  lunch_paid_sources: [source(true)],
  effective: { ...reported.effective, corrected: true, worked_meal_break_ids: ['77'] },
  source_revision: { ...reported.source_revision, correction_revision: 1, revision_token: 's103:c1:d0' },
};

for (const viewport of VIEWPORTS) {
  test.describe(`W-B2 Mark lunch paid at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
    });

    test('marks a reported lunch paid in one tap and shows Marked paid', async ({ page }) => {
      let marked = false;
      const posts: Record<string, unknown>[] = [];
      await mockPhoneLayoutApi(page, false, { reviewBatches: true });
      await page.route('**/api/v1/admin/timekeeping_reviews/batches', (route) =>
        route.fulfill({ contentType: 'application/json', body: JSON.stringify({ batches: [] }) }));
      // The queue reloads in the background after the save: answer it with the current shift.
      await page.route((url) => url.pathname.endsWith('/api/v1/admin/timekeeping_reviews'), (route) => {
        const current = marked ? paid : reported;
        return route.fulfill({
          contentType: 'application/json',
          body: JSON.stringify({
            company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 0,
            assigned_review_groups: [{ id: 3, name: 'North Operations', code: 'NORTH', status: 'active' }],
            summary: { total_shifts: 1, pending_count: 1, approved_count: 0, denied_count: 0, needs_correction_count: 0, exceptions_count: 1, overtime_flagged_count: 0 },
            shifts: [current], cutoff_controls_enabled: false, can_correct_locked_time: true, pagination: { next_cursor: null }, review_batches_available: true,
          }),
        });
      });
      await page.route('**/api/v1/admin/timekeeping_reviews/shifts/103', (route) =>
        route.fulfill({ contentType: 'application/json', body: JSON.stringify({ shift: { ...(marked ? paid : reported), history: [] }, can_correct_locked_time: true }) }));
      await page.route('**/api/v1/admin/timekeeping_reviews/shifts/103/lunch_paid', (route) => {
        posts.push(route.request().postDataJSON() as Record<string, unknown>);
        marked = true;
        return route.fulfill({ status: 201, contentType: 'application/json', body: JSON.stringify({ action: 'correct_shift', correction: { id: '5' }, shift: paid }) });
      });

      await page.goto('/companies/1/timekeeping-review');
      await expect(page.getByRole('heading', { level: 1, name: 'Review shifts' })).toBeVisible();
      await page.getByRole('button', { name: /^(Review|Fix|Details for) Ben Santos's shift$/ }).first().click();
      const dialog = page.getByRole('dialog');
      const panel = dialog.getByTestId('lunch-paid-panel');
      await panel.scrollIntoViewIfNeeded();
      await expect(panel).toHaveAttribute('data-reported', 'true');
      await expect(panel).toContainText('The worker says they worked during lunch');
      const button = panel.getByRole('button', { name: 'Mark lunch paid (worked)' });
      expect((await button.boundingBox())?.height).toBeGreaterThanOrEqual(44);
      const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
      expect(overflow).toBeLessThanOrEqual(0);
      await capture(page, '01-mark-lunch-paid', viewport.width);

      await button.click();
      await expect(panel.getByText('Marked paid', { exact: true })).toBeVisible();
      // Saved in place: the confirmation stays, and the panel leaves the yellow "waiting" look.
      await expect(panel.getByTestId('lunch-paid-status')).toHaveText('Lunch marked paid. Original punches stay in history.');
      await expect(panel).toHaveAttribute('data-state', 'paid');
      await expect(panel).not.toHaveAttribute('data-reported', 'true');
      expect(posts).toHaveLength(1);
      expect(posts[0]).toMatchObject({ break_id: '77', expected_correction_revision: 0, expected_revision_token: 's103:c0:d0' });
      expect(typeof posts[0].action_key).toBe('string');
      await capture(page, '02-lunch-marked-paid', viewport.width);
    });
  });
}
