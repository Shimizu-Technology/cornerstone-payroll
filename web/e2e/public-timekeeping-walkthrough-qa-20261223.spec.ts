import { mkdirSync, readFileSync } from 'node:fs';
import { expect, test, type Page } from '@playwright/test';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// Dec 23 walkthrough QA, supervisor side, at phone (390px) and desktop (1280px). The review
// workspace bodies are real server output: a request spec ran each scenario against a private
// test database and saved GET /admin/timekeeping_reviews (fictional people). split-day-before-main
// is the same scenario on main's policy evaluator, for comparison.
//
// - After the supervisor approves Friday's overtime, Monday to Thursday are still "Needs
//   re-approval": that week-wide reset lives in a frozen file (see the PR's write-up).
// - A split day (an 8:00-5:00 shift with lunch, then a 1.5-hour entry at 6 PM, then a short shift
//   the next day with a lunch tapped by mistake) no longer shows "Long day" or "Missed lunch".
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under docs/evidence/timekeeping-walkthrough-qa-20261223/.
const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 800 },
];
const EVIDENCE_DIR = '../docs/evidence/timekeeping-walkthrough-qa-20261223';
const FIXTURES = new URL('./fixtures/timekeeping-walkthrough-qa-20261223/', import.meta.url);

const json = (body: unknown, status = 200) => ({ status, contentType: 'application/json', body: JSON.stringify(body) });

function fixture(name: string): Record<string, unknown> & { shifts: Array<{ id: string }> } {
  const body = JSON.parse(readFileSync(new URL(`${name}.json`, FIXTURES), 'utf8')) as Record<string, unknown> & { shifts: Array<{ id: string }> };
  return { ...body, company_id: 1 };
}

/** The shifts list itself: the page scrolls inside the app shell, so a full-page shot stops above it. */
async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  mkdirSync(EVIDENCE_DIR, { recursive: true });
  await page.getByRole('region', { name: 'Shifts list' }).screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png` });
}

async function openReview(page: Page, name: string): Promise<ReturnType<typeof fixture>> {
  const body = fixture(name);
  await mockPhoneLayoutApi(page);
  await page.route('**/api/v1/admin/timekeeping_reviews/batches', (route) => route.fulfill(json({ batches: [] })));
  await page.route('**/api/v1/admin/timekeeping_today/whos_working', (route) => route.fulfill(json({
    company_id: 1, timezone: 'Pacific/Guam', as_of: '2026-12-22T12:00:00+10:00', work_date: '2026-12-22', review_groups_assigned: true,
    working: [], scheduled_not_clocked_in: [],
    summary: { total_clocked_in: 0, working_count: 0, on_break_count: 0, stale_count: 0, starting_count: 0, late_count: 0, missed_count: 0, upcoming_count: 0 },
  })));
  // The status filters ask the server again; answer the way it does (To do and Waiting leave out decided shifts).
  await page.route((url) => url.pathname.endsWith('/api/v1/admin/timekeeping_reviews'), (route) => {
    const status = new URL(route.request().url()).searchParams.get('status');
    const shifts = status && status !== 'all'
      ? body.shifts.filter((shift) => (shift as { current_review_status?: string }).current_review_status === 'pending')
      : body.shifts;
    return route.fulfill(json({ ...body, shifts }));
  });
  await page.goto('/companies/1/timekeeping-review?status=all');
  await expect(page.getByTestId(`shift-row-${body.shifts[0].id}`)).toBeVisible();
  return body;
}

for (const viewport of VIEWPORTS) {
  test.describe(`Timekeeping walkthrough QA (Dec 23) at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
      await page.emulateMedia({ colorScheme: 'light' });
    });

    test('To do after approving Friday overtime: Friday leaves, Monday to Thursday still need re-approval (frozen, written up)', async ({ page }) => {
      const body = await openReview(page, 'ot-week-after-friday-approval');
      const [friday, ...earlier] = body.shifts;
      await expect(page.getByTestId(`shift-row-${friday.id}`)).toContainText('Approved');
      for (const shift of earlier) {
        await expect(page.getByTestId(`shift-row-${shift.id}`)).toContainText('Needs re-approval');
      }
      // The To do filter: Friday has left it, the earlier days have not.
      await page.getByRole('button', { name: /^To do/ }).click();
      await expect(page.getByTestId(`shift-row-${friday.id}`)).toHaveCount(0);
      await expect(page.getByTestId(`shift-row-${earlier[0].id}`)).toBeVisible();
      await capture(page, 'supervisor-todo-after-ot-approval', viewport.width);
    });

    test('a split day shows no Long day or Missed lunch badges', async ({ page }) => {
      await openReview(page, 'split-day-after');
      await expect(page.getByText(/Long day|over 14|Missed lunch|Missed meal/)).toHaveCount(0);
      await capture(page, 'split-day-badges-after', viewport.width);
    });

    test('the same split day on main showed the wrong badges', async ({ page }) => {
      await openReview(page, 'split-day-before-main');
      await expect(page.getByText(/Missed meal break|Missed lunch/).first()).toBeVisible();
      await capture(page, 'split-day-badges-before-main', viewport.width);
    });
  });
}
