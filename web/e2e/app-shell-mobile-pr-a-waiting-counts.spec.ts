import { expect, test, type Page } from '@playwright/test';
import type { TimekeepingShiftReviewItem } from '../src/services/timekeeping-reviews';
import { cleanWaitingShift, mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// Waiting counts at phone and desktop widths, every API call mocked with made-up people. The mocked
// API counts as the server does (api/spec/requests/timekeeping_today_whos_working_spec.rb proves the
// server's own counts agree); this covers the cutoff card recounting after an approval and its Undo
// without a page reload. CAPTURE_EVIDENCE=1 also saves the screenshots.

const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 900 },
];
const EVIDENCE_DIR = '../docs/evidence/pr-a-waiting-counts';

async function check(page: Page, name: string, width: number): Promise<void> {
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
  expect(overflow).toBeLessThanOrEqual(0);
  if (process.env.CAPTURE_EVIDENCE === '1') await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage: true });
}

const named = (id: string, name: string, extra: Partial<TimekeepingShiftReviewItem> = {}): TimekeepingShiftReviewItem => ({
  ...cleanWaitingShift,
  id,
  employee: { id: Number(id), full_name: name, status: 'active' },
  source_revision: { ...cleanWaitingShift.source_revision, shift_id: id, revision_token: `s${id}:c0:d0` },
  ...extra,
});

async function mockWaitingCounts(page: Page): Promise<void> {
  await mockPhoneLayoutApi(page, false, { reviewBatches: true });
  let shifts = [
    named('201', 'Ben Santos'),
    named('202', 'Ana Cruz'),
    named('203', 'Cara Lee'),
    named('204', 'Dan Perez', {
      status: 'working',
      original: { ...cleanWaitingShift.original, clocked_out_at: null, clock_out_work_date: null },
      effective: { ...cleanWaitingShift.effective, clocked_out_at: null, clock_out_work_date: null },
    }),
  ];
  const waiting = () => shifts.filter((s) => s.status === 'completed' && s.current_review_status === 'pending').length;
  const setStatus = (id: string, status: TimekeepingShiftReviewItem['current_review_status']) => {
    shifts = shifts.map((s) => (s.id === id ? { ...s, current_review_status: status } : s));
    return shifts.find((s) => s.id === id)!;
  };
  const batch = () => ({
    id: '61', action_key: 'single-201', review_status: 'approved', status: 'active', reversible: true, reason: 'Approved one shift in review.',
    actor_user_id: 3, actor_name: 'Demo Owner', actor_role: 'super_admin', requested_count: 1, saved_count: 1, refused_count: 0,
    review_group_ids: [3], created_at: new Date().toISOString(), finalized_at: new Date().toISOString(),
    undo_expires_at: new Date(Date.now() + 15 * 60_000).toISOString(), undone_at: null, undone_by_user_id: null, undone_by_name: null,
    undo_reason: null, reverted_count: 0, preserved_count: 0,
  });
  const reply = (path: string | RegExp, body: () => unknown) => page.route(path, (route) =>
    route.fulfill({ contentType: 'application/json', body: JSON.stringify(body()) }));

  await reply(/\/api\/v1\/admin\/timekeeping_reviews(\?.*)?$/, () => ({
    company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 0,
    assigned_review_groups: [{ id: 3, name: 'North Operations', code: 'NORTH', status: 'active' }],
    summary: {
      total_shifts: shifts.length, pending_count: waiting(), open_count: shifts.filter((s) => s.status !== 'completed').length,
      approved_count: shifts.filter((s) => s.current_review_status === 'approved').length,
      denied_count: 0, needs_correction_count: 0, exceptions_count: 0, overtime_flagged_count: 0,
    },
    shifts, review_batches_available: true, cutoff_controls_enabled: true, can_correct_locked_time: true, pagination: { next_cursor: null },
  }));
  await reply('**/api/v1/admin/timekeeping_reviews/batches', () => ({ batches: [] }));
  await reply('**/api/v1/admin/timekeeping_reviews/shifts/201/decisions', () => ({
    action: 'decide_shift', decision: { id: '901', review_status: 'approved' }, shift: setStatus('201', 'approved'), review_batch: batch(),
  }));
  await reply('**/api/v1/admin/timekeeping_reviews/batches/61/undo', () => {
    setStatus('201', 'pending');
    return {
      action: 'undo_batch', already_undone: false, batch: { ...batch(), status: 'undone', reversible: false },
      summary: { total: 1, reverted: 1, preserved: 0 }, results: [{ shift_id: '201', outcome: 'reverted', review_status: 'pending' }],
    };
  });
  await reply('**/api/v1/admin/timekeeping_cutoff', () => ({
    enabled: true, can_manage: false, notice: null,
    cutoff: {
      period: { id: 77, start_date: '2026-12-01', end_date: '2026-12-15', pay_date: '2026-12-20' },
      cutoff_at: '2026-12-17T17:00:00+10:00', policy_cutoff_at: '2026-12-17T17:00:00+10:00', source: 'policy', state: 'scheduled',
      stage: '24h', notice_version: 0, time_zone: 'Pacific/Guam', pending_approval_count: waiting(), pending_approval_scope: 'review_groups',
    },
  }));
  await reply('**/api/v1/admin/timekeeping_today', () => {
    const items = [{
      category: 'pending_time_and_overtime', title: 'Pending time and overtime', count: waiting(), severity: 'warning',
      summary: `${waiting()} shifts awaiting approval`, review_path: '/companies/1/timekeeping-review?status=pending',
      review_label: 'Review shifts', details: { pending_approval_count: waiting(), overtime_pending_count: 0 },
    }];
    return {
      company_id: 1, scope: 'staff', timezone: 'Pacific/Guam', as_of: '2026-12-16T10:00:00+10:00', work_date: '2026-12-16',
      review_groups_assigned: true, attention_count: waiting(), attention_items: items, categories: items,
      whos_working: {
        company_id: 1, timezone: 'Pacific/Guam', as_of: '2026-12-16T10:00:00+10:00', work_date: '2026-12-16', review_groups_assigned: true,
        working: [], scheduled_not_clocked_in: [], break_types: [],
        summary: { working_count: 0, on_break_count: 0, starting_count: 0, late_count: 0, missed_count: 0, upcoming_count: 0 },
      },
    };
  });
}

for (const viewport of VIEWPORTS) {
  test(`Today, the cutoff card and Review shifts show one waiting count at ${viewport.width}px, through an approval and its Undo`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await mockWaitingCounts(page);

    await page.goto('/companies/1/timekeeping-today');
    await expect(page.getByText('3 shifts awaiting approval')).toBeVisible();
    await check(page, '01-today-3-waiting', viewport.width);

    await page.goto('/companies/1/timekeeping-review');
    const cutoff = page.getByTestId('cutoff-pending');
    // Waiting lists the one still clocked in too; its line says how many can be checked now.
    const readyLine = page.getByTestId('review-filter-help');
    await expect(cutoff).toHaveText('3 shifts in your review scope still need approval.');
    await expect(readyLine).toContainText('3 ready to check, 1 still clocked in.');
    await check(page, '02-review-3-waiting-1-clocked-in', viewport.width);

    await page.getByRole('button', { name: "Approve Ben Santos's shift" }).click();
    await expect(cutoff).toHaveText('2 shifts in your review scope still need approval.');
    await expect(readyLine).toContainText('2 ready to check, 1 still clocked in.');
    await check(page, '03-after-approval-2-waiting', viewport.width);

    const notice = page.getByTestId('single-undo-notice');
    await notice.getByRole('button', { name: 'Undo' }).click();
    await notice.getByLabel('Undo approval reason').fill('Approved the wrong day');
    await notice.getByRole('button', { name: 'Confirm undo' }).click();
    await expect(cutoff).toHaveText('3 shifts in your review scope still need approval.');
    await expect(readyLine).toContainText('3 ready to check, 1 still clocked in.');
    await check(page, '04-after-undo-3-waiting', viewport.width);
  });
}
