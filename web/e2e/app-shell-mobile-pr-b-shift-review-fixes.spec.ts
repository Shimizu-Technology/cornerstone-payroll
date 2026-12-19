import { expect, test, type Page } from '@playwright/test';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// PR-B shift-review fixes at phone (390px) and desktop (1280px) widths, all API
// calls mocked with fictional demo people (zero PII):
//   #3  409 overlapping_shift -> plain inline error banner, draft stays editable
//   #11 Break minute inputs -> clean whole minutes (2123s -> "35", 23s -> "0")
//   #12 Undo Batch results -> worker name + shift date instead of "Shift #ID"
//   #13 Select all -> excludes already-approved shifts from bulk Approve
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under
// docs/evidence/pr-b-shift-review-fixes/.

const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 900 },
];
const EVIDENCE_DIR = '../docs/evidence/pr-b-shift-review-fixes';

async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage: false });
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
  expect(overflow).toBeLessThanOrEqual(0);
}

for (const viewport of VIEWPORTS) {
  test.describe(`PR-B shift-review fixes at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
    });

    test('routes 409 overlapping_shift to a plain inline error banner and keeps the draft editable (#3)', async ({ page }) => {
      await mockPhoneLayoutApi(page, false, { reviewBatches: true });
      await page.route('**/api/v1/admin/timekeeping_reviews/batches', (route) =>
        route.fulfill({ contentType: 'application/json', body: JSON.stringify({ batches: [] }) }));
      await page.route('**/api/v1/admin/timekeeping_reviews/shifts/101/corrections', (route) =>
        route.fulfill({
          status: 409,
          contentType: 'application/json',
          body: JSON.stringify({
            code: 'overlapping_shift',
            error: 'The corrected interval overlaps another shift for this worker.',
          }),
        }));

      await page.goto('/companies/1/timekeeping-review');
      await expect(page.getByRole('heading', { level: 1, name: 'Review shifts' })).toBeVisible();
      await page.getByRole('button', { name: "Review Ana Cruz's shift" }).click();

      const dialog = page.getByRole('dialog');
      await expect(dialog.getByRole('heading', { name: 'Ana Cruz' })).toBeVisible();
      await dialog.getByLabel('Clock out').fill('2026-12-05T19:15');
      await dialog.getByLabel('Note for employee (required)').fill('Extended closing time to cover handoff');
      await dialog.getByRole('button', { name: 'Save & approve' }).click();

      await expect(dialog.getByText('The corrected interval overlaps another shift for this worker.', { exact: true })).toBeVisible();
      await expect(dialog.getByText(/Reload the record/i)).toHaveCount(0);
      await expect(dialog.getByText(/updated while you were reviewing it/i)).toHaveCount(0);
      await expect(dialog.getByText(/This shift changed before your time edit was saved/i)).toHaveCount(0);
      await expect(dialog.getByRole('button', { name: /Reapply/i })).toHaveCount(0);
      await expect(dialog.getByLabel('Clock out')).toHaveValue(/2026-12-05T19:15/);
      await expect(dialog.getByLabel('Note for employee (required)')).toHaveValue('Extended closing time to cover handoff');
      await expectNoSidewaysScroll(page);
      await dialog.getByTestId('shift-fix-drawer-body').evaluate((el) => { el.scrollTop = 0; });
      await capture(page, '01-overlap-409-error-banner', viewport.width);
    });

    test('displays whole break minutes instead of raw decimals in the Fix drawer (#11)', async ({ page }) => {
      await mockPhoneLayoutApi(page, false, { reviewBatches: true });
      await page.route('**/api/v1/admin/timekeeping_reviews/batches', (route) =>
        route.fulfill({ contentType: 'application/json', body: JSON.stringify({ batches: [] }) }));
      await page.route('**/api/v1/admin/timekeeping_reviews/shifts/103', (route) =>
        route.fulfill({
          contentType: 'application/json',
          body: JSON.stringify({
            can_correct_locked_time: true,
            shift: {
              id: '103',
              clock_subject_id: '5103',
              employee: { id: 103, full_name: 'Ben Santos', status: 'active' },
              review_group: { id: 3, name: 'North Operations', code: 'NORTH', status: 'active' },
              status: 'completed',
              entry_source: 'phone',
              self_review_blocked: false,
              current_review_status: 'pending',
              has_exceptions: false,
              location_flagged: false,
              original: {
                clocked_in_at: '2026-12-05T08:00:00+10:00',
                clocked_out_at: '2026-12-05T16:35:23+10:00',
                clock_in_work_date: '2026-12-05',
                clock_out_work_date: '2026-12-05',
                workweek_started_on: '2026-11-29',
                timezone: 'Pacific/Guam',
                worked_seconds: 28800,
                paid_break_seconds: 23, // 0.3833 min -> "0"
                unpaid_break_seconds: 2123, // 35.3833 min -> "35"
              },
              effective: {
                corrected: false,
                clocked_in_at: '2026-12-05T08:00:00+10:00',
                clocked_out_at: '2026-12-05T16:35:23+10:00',
                clock_in_work_date: '2026-12-05',
                clock_out_work_date: '2026-12-05',
                workweek_started_on: '2026-11-29',
                timezone: 'Pacific/Guam',
                worked_seconds: 28800,
                paid_break_seconds: 23, // 0.3833 min -> "0"
                unpaid_break_seconds: 2123, // 35.3833 min -> "35"
              },
              compensable_time: {
                known_compensable_worked_seconds: 28800,
                original_worked_seconds: 28800,
                corrected_worked_seconds: null,
                weekly_worked_seconds: 115200,
                weekly_overtime_threshold_seconds: 144000,
                weekly_overtime_seconds: 0,
                daily_over_8h: false,
                overtime_flagged: false,
                overtime_authorization_status: 'not_applicable',
                compensable_regardless_of_ot_authorization: true,
                notice: 'Known compensable worked time remains distinct from overtime authorization review.',
              },
              pay_policy: {
                workweek: { starts_on_weekday: 0, timezone: 'Pacific/Guam', confirmation_status: 'confirmed', workweek_started_on: '2026-11-29' },
                work_profile: { pay_basis: 'hourly', overtime_status: 'nonexempt', confirmation_status: 'confirmed', standard_weekly_hours: 40 },
              },
              policy_summary: { meal_waiver_pending_employer_attestation: false, split_shift_emergency_pending_approval: false },
              work_choice: null,
              punches: [{ id: '1031', punch_type: 'clock_in', capture_channel: 'phone', occurred_at: '2026-12-05T08:00:00+10:00', work_date: '2026-12-05', timezone: 'Pacific/Guam', notes: null }],
              breaks: [],
              exceptions: [],
              recovery_events: [],
              corrections: [],
              decisions: [],
              current_decision: null,
              history: [],
              source_revision: {
                shift_id: '103',
                clock_subject_id: '5103',
                correction_revision: 0,
                latest_correction_id: null,
                decision_number: 0,
                latest_decision_id: null,
                target_source_revision: null,
                decision_covers_latest_correction: false,
                effective_work_date: '2026-12-05',
                effective_workweek_started_on: '2026-11-29',
                timezone: 'Pacific/Guam',
                revision_token: 's103:c0:d0',
              },
            },
          }),
        }));

      await page.goto('/companies/1/timekeeping-review');
      await expect(page.getByRole('heading', { level: 1, name: 'Review shifts' })).toBeVisible();
      await page.getByRole('button', { name: "Fix Ben Santos's shift" }).click();

      const dialog = page.getByRole('dialog');
      await expect(dialog.getByRole('heading', { name: 'Ben Santos' })).toBeVisible();
      const unpaidInput = dialog.getByLabel('Unpaid meal (minutes)');
      const paidInput = dialog.getByLabel('Paid break (minutes)');
      await expect(unpaidInput).toHaveValue('35');
      await expect(paidInput).toHaveValue('0');
      await expectNoSidewaysScroll(page);
      await unpaidInput.scrollIntoViewIfNeeded();
      await capture(page, '02-whole-break-minutes', viewport.width);
    });

    test('shows worker names and dates in Undo Batch results instead of Shift #ID (#12)', async ({ page }) => {
      await mockPhoneLayoutApi(page, false, { reviewBatches: true });
      const activeBatch = {
        id: '14',
        action_key: 'bulk-14',
        review_status: 'approved',
        status: 'active',
        reversible: true,
        reason: 'Verified morning crew shifts',
        actor_user_id: 3,
        actor_name: 'Demo Owner',
        actor_role: 'super_admin',
        requested_count: 2,
        saved_count: 2,
        refused_count: 0,
        review_group_ids: [3],
        created_at: new Date().toISOString(),
        finalized_at: new Date().toISOString(),
        undo_expires_at: new Date(Date.now() + 15 * 60_000).toISOString(),
        undone_at: null,
        undone_by_user_id: null,
        undone_by_name: null,
        undo_reason: null,
        reverted_count: 0,
        preserved_count: 0,
      };
      let undone = false;
      await page.route('**/api/v1/admin/timekeeping_reviews/batches', (route) =>
        route.fulfill({
          contentType: 'application/json',
          body: JSON.stringify({
            batches: [
              undone
                ? { ...activeBatch, status: 'undone', reversible: false, reverted_count: 1, preserved_count: 1 }
                : activeBatch,
            ],
          }),
        }));
      await page.route('**/api/v1/admin/timekeeping_reviews/batches/14/undo', (route) => {
        undone = true;
        return route.fulfill({
          contentType: 'application/json',
          body: JSON.stringify({
            action: 'undo_batch',
            already_undone: false,
            batch: { ...activeBatch, status: 'undone', reversible: false, reverted_count: 1, preserved_count: 1 },
            summary: { total: 2, reverted: 1, preserved: 1 },
            results: [
              { shift_id: '101', outcome: 'reverted', review_status: 'pending' },
              {
                shift_id: '103',
                outcome: 'preserved',
                code: 'newer_decision_exists',
                message: 'Preserved newer decision (#2: approved) by Demo Owner.',
              },
            ],
          }),
        });
      });

      await page.goto('/companies/1/timekeeping-review');
      // Recent approvals opens as one line; Show lists the batches.
      await page.getByTestId('recent-approvals').getByRole('button', { name: 'Show' }).click();
      await page.getByRole('button', { name: 'Undo batch' }).click();

      const dialog = page.getByRole('dialog');
      await dialog.getByLabel('Undo batch reason').fill('Rechecking meal break durations');
      await dialog.getByRole('button', { name: 'Confirm undo' }).click();

      const results = dialog.getByRole('list', { name: 'Undo batch results' });
      await expect(results.getByText('Ana Cruz · Sat, Dec 5')).toBeVisible();
      await expect(results.getByText('Ben Santos · Sat, Dec 5')).toBeVisible();
      await expect(results.getByText(/Shift #101/)).toHaveCount(0);
      await expect(results.getByText(/Shift #103/)).toHaveCount(0);
      await expectNoSidewaysScroll(page);
      await capture(page, '03-undo-batch-worker-labels', viewport.width);
    });

    test('excludes already-approved shifts from Select all and bulk Approve (#13)', async ({ page }) => {
      await mockPhoneLayoutApi(page, false, { reviewBatches: true });
      await page.route('**/api/v1/admin/timekeeping_reviews/batches', (route) =>
        route.fulfill({ contentType: 'application/json', body: JSON.stringify({ batches: [] }) }));

      await page.goto('/companies/1/timekeeping-review');
      await expect(page.getByRole('heading', { level: 1, name: 'Review shifts' })).toBeVisible();

      const bar = page.getByTestId('bulk-review-bar');
      await bar.getByLabel('Select every eligible shift on this page').check();
      await expect(bar.getByText('2 selected')).toBeVisible();
      await expect(page.getByLabel('Select Ana Cruz on 2026-12-05')).toBeChecked();
      await expect(page.getByLabel('Select Ben Santos on 2026-12-05')).toBeChecked();
      await expect(page.getByLabel('Select Alexandrina Featherstonehaugh-Montgomery on 2026-12-05')).not.toBeChecked();
      await expectNoSidewaysScroll(page);
      if (viewport.width <= 480) {
        await bar.evaluate((el) => el.scrollIntoView({ block: 'start' }));
      }
      await capture(page, '04-select-all-excludes-approved', viewport.width);

      await bar.getByRole('button', { name: 'Approve selected' }).click();
      const dialog = page.getByRole('dialog');
      await expect(dialog.getByRole('heading', { name: 'Approve 2 selected shifts' })).toBeVisible();
    });
  });
}
