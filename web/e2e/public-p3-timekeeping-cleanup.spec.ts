import { expect, test, type Page } from '@playwright/test';
import { context, employeeBaseUrl, json, mockEmployeeApi, signIn, tenantQuery } from './employee-fixtures';
import { cleanWaitingShift, mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// Timekeeping cleanup at 390 and 1280 px, every API call mocked with made-up people:
//   row 65  the counts cover the whole list while a filter is on
//   row 66  an approval moves one shift from Waiting to Approved, with no jump
//   row 67  a re-approval says which way the split-shift span changed
//   row 68  no cutoff request while cutoff notices are off
//   row 69  the worker's notes and refusals in plain words
//
// Set CAPTURE_EVIDENCE=1 to write screenshots to docs/evidence/p3-timekeeping-cleanup/.
const EVIDENCE_DIR = '../docs/evidence/p3-timekeeping-cleanup';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];

async function shot(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png` });
}

const REAPPROVE = 'Approved earlier, but it needs a new look. The time between this shift and another shift on the same day now exceeds the 14-hour split-shift limit. Caused by: the shift on Sat Dec 5, 10:00 PM to 11:30 PM. Review and approve again.';

type Shift = typeof cleanWaitingShift;
const person = (id: number, name: string, over: Partial<Shift> = {}): Shift => ({
  ...cleanWaitingShift, id: String(id), employee: { id, full_name: name, status: 'active' },
  source_revision: { ...cleanWaitingShift.source_revision, shift_id: String(id), revision_token: `s${id}:c0:d0` }, ...over,
});

/** Answers the review list the way the server does: the filter narrows the shifts, never the counts. */
async function mockReview(page: Page): Promise<{ cutoffCalls: string[]; release: () => void }> {
  await mockPhoneLayoutApi(page);
  const cutoffCalls: string[] = [];
  page.on('request', (request) => { if (request.url().includes('timekeeping_cutoff')) cutoffCalls.push(request.url()); });
  const open = { status: 'working' as const };
  let shifts = [
    person(103, 'Ben Santos'),
    person(104, 'Cora Lujan', { current_review_status: 'pending', latest_decision: { review_status: 'approved' } as Shift['latest_decision'], reapproval_reason: { summary: REAPPROVE, changes: ['split'], caused_by: [] } }),
    person(105, 'Dev Perez', open), person(106, 'Eli Reyes', open), person(107, 'Fay Cruz', open),
    ...['Gia Mesa', 'Hugo Diaz', 'Ivy Taitano', 'Jude Flores', 'Kai Blas'].map((name, i) => person(110 + i, name, { current_review_status: 'approved' })),
  ];
  let hold: Promise<void> | null = null;
  let release = () => {};
  await page.route(/\/api\/v1\/admin\/timekeeping_reviews(\?|$)/, async (route) => {
    if (hold) await hold;
    const status = new URL(route.request().url()).searchParams.get('status');
    const count = (value: string) => shifts.filter((row) => row.current_review_status === value).length;
    await route.fulfill({ json: {
      company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 0, assigned_review_groups: [{ id: 3, name: 'North Operations', code: 'NORTH', status: 'active' }],
      summary: {
        total_shifts: shifts.length, pending_count: shifts.filter((row) => row.status === 'completed' && row.current_review_status === 'pending').length,
        open_count: shifts.filter((row) => row.status === 'working').length, approved_count: count('approved'), denied_count: 0, needs_correction_count: 0, exceptions_count: 0, overtime_flagged_count: 0,
      },
      cutoff_controls_enabled: false, review_batches_available: false, pagination: { next_cursor: null },
      shifts: shifts.filter((row) => !status || row.current_review_status === status),
    } });
  });
  await page.route('**/api/v1/admin/timekeeping_reviews/shifts/103/decisions', async (route) => {
    const approved = { ...shifts[0], current_review_status: 'approved' as const };
    shifts = [approved, ...shifts.slice(1)];
    hold = new Promise((resolve) => { release = resolve; });
    await route.fulfill({ json: { action: 'decide_shift', decision: { review_status: 'approved' }, shift: approved } });
  });
  return { cutoffCalls, release: () => release() };
}

for (const viewport of VIEWPORTS) {
  test.describe(`Timekeeping cleanup at ${viewport.width}px`, () => {
    test.use({ viewport, timezoneId: 'Pacific/Guam' });

    test('keeps every count under the Waiting filter, moves one on approval, and never asks for a cutoff (rows 65 to 68)', async ({ page }) => {
      const mock = await mockReview(page);
      await page.goto('/companies/1/timekeeping-review');
      const chips = page.getByTestId('review-filter-chips');
      const chip = (name: string) => chips.getByRole('button', { name: new RegExp(`^${name} ?\\d`) });
      await expect(chip('All')).toHaveText('All10');

      await chip('Waiting').click();
      await expect(page.getByRole('button', { name: "Approve Ben Santos's shift" })).toBeVisible();
      await expect(page.getByRole('button', { name: /Gia Mesa's shift/ })).toHaveCount(0);
      await expect(chip('All')).toHaveText('All10');
      // Waiting lists the 3 people still clocked in too (their shifts wait for review), so it
      // counts them: 2 finished shifts and 3 open ones are the 5 cards it shows.
      await expect(chip('Waiting')).toHaveText('Waiting5');
      await expect(chip('Approved')).toHaveText('Approved5');
      await shot(page, '01-waiting-filter-keeps-every-count', viewport.width);

      const reason = page.getByTestId('shift-row-reapproval-reason');
      await expect(reason).toContainText('now exceeds the 14-hour split-shift limit');
      await reason.evaluate((el) => el.scrollIntoView({ block: 'center' }));
      await shot(page, '02-re-approval-says-which-way', viewport.width);

      // The reload is held, so these are the counts shown right after the approval.
      await page.getByRole('button', { name: "Approve Ben Santos's shift" }).click();
      await expect(chip('Approved')).toHaveText('Approved6');
      await expect(chip('Waiting')).toHaveText('Waiting4');
      await chips.evaluate((el) => el.scrollIntoView({ block: 'center' }));
      await expect(page.getByText("Approved Ben Santos's shift (8.00 h).")).toBeVisible();
      await page.waitForTimeout(process.env.CAPTURE_EVIDENCE === '1' ? 600 : 0);
      await shot(page, '03-right-after-an-approval', viewport.width);
      mock.release();
      await expect(page.getByRole('button', { name: "Approve Ben Santos's shift" })).toHaveCount(0);
      await expect(chip('Approved')).toHaveText('Approved6');
      await expect(chip('Waiting')).toHaveText('Waiting4');
      expect(mock.cutoffCalls).toEqual([]);
    });

    test.describe('worker phone', () => {
      test.use({ baseURL: employeeBaseUrl });

      test('shows notes and a refusal in plain words (row 69)', async ({ page }) => {
        const note = (id: string, over: Record<string, unknown>) => ({
          id, exception_type: 'meal_waiver', authority_kind: 'worker_report', capture_channel: 'phone', related_shift_id: null,
          recorded_at: '2026-12-09T13:10:00+10:00', work_date: '2026-12-09', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam',
          worker_consented: true, employer_consented: false, extraordinary_emergency: false, reason: 'Short day', evidence_summary: 'Agreed with Rosa',
          actor_name: 'Ana Cruz', authorization_status: 'pending_employer_attestation', effective_eligible: false, ...over,
        });
        const done = {
          id: '803', status: 'completed', entry_source: 'phone', timezone: 'Pacific/Guam', workweek_started_on: '2026-12-06', crosses_midnight: false,
          clocked_in_at: '2026-12-09T08:00:00+10:00', clocked_out_at: '2026-12-09T13:00:00+10:00', clock_in_work_date: '2026-12-09', clock_out_work_date: '2026-12-09',
          worked_seconds: 18_000, paid_break_seconds: 0, unpaid_break_seconds: 0, active_break: null, punches: [], breaks: [], recoveries: [], review_status: 'pending',
          exceptions: [
            note('1', {}),
            note('2', { authority_kind: 'employer_attestation', authorization_status: 'effective', effective_eligible: true, actor_name: 'Rosa Admin' }),
            note('3', { exception_type: 'split_shift_emergency', authorization_status: 'pending_employer_approval', reason: 'Power outage, stayed to help' }),
          ],
        };
        await mockEmployeeApi(page, { context: { ...context, features: { ...context.features, phone_clock: true } } });
        await page.route('**/api/v1/employee/clock**', (route) => {
          const path = new URL(route.request().url()).pathname.replace(/^.*\/api\/v1\/employee/, '');
          if (path === '/clock') {
            return json(route, { status: 'clocked_out', can_clock: true, timezone: 'Pacific/Guam', server_now: '2026-12-10T10:00:00+10:00', local_date: '2026-12-10', active_shift: null, recent_shifts: [done] });
          }
          if (path === '/clock/exceptions') return json(route, { code: 'split_shift_required', error: 'A split-shift emergency exception requires another shift.' }, 409);
          return route.fulfill({ status: 404 });
        });
        await signIn(page);
        await page.goto(`/clock?${tenantQuery}`);

        const notes = page.getByRole('list', { name: 'Shift notes' });
        await expect(notes.getByText('Waiting for manager')).toHaveCount(2);
        await expect(notes.getByText('Confirmed', { exact: true })).toBeVisible();
        await expect(notes).toContainText('Emergency long day (over 14 hours)');
        await notes.evaluate((el) => el.scrollIntoView({ block: 'center' }));
        await shot(page, '04-worker-shift-notes', viewport.width);

        await page.getByRole('button', { name: 'Add a skipped-lunch or long-day note' }).click();
        const form = page.getByRole('form', { name: 'Skipped lunch or long-day note' });
        await form.getByLabel('What is this about?').selectOption('split_shift_emergency');
        await form.getByRole('checkbox').check();
        await form.getByLabel('What happened').fill('Power outage');
        await form.getByLabel('Who agreed, or a reference').fill('Rosa');
        await form.getByRole('button', { name: 'Save note' }).click();
        const refusal = form.getByText('A long-day note needs another shift within 24 hours.');
        await expect(refusal).toBeVisible();
        await expect(page.locator('body')).not.toContainText(/mutual|waiver|split-shift|documented|attest|pending employer|evidence/i);
        await refusal.evaluate((el) => el.scrollIntoView({ block: 'center' }));
        await shot(page, '05-worker-plain-refusal', viewport.width);
      });
    });
  });
}
