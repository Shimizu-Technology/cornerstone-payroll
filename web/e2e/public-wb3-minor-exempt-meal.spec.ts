import { expect, test, type Page } from '@playwright/test';
import { cleanWaitingShift, mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// W-B3 at 390 and 1280 px, every API call mocked with made-up people: a minor's
// missing 4-hour break (19 GCA § 11106(d)) reads in plain words on the review
// row, a confirmed exempt worker's long day shows no missed-meal warning, and a
// nonexempt worker's long day without a meal still does.
//
// Set CAPTURE_EVIDENCE=1 to write screenshots to docs/evidence/wb3-minors-exempt-meal-rules/.
const EVIDENCE_DIR = '../docs/evidence/wb3-minors-exempt-meal-rules';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];

async function shot(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png` });
}

type Shift = typeof cleanWaitingShift;
const person = (id: number, name: string, inAt: string, outAt: string, over: Partial<Shift>): Shift => {
  const times = { ...cleanWaitingShift.effective, clocked_in_at: inAt, clocked_out_at: outAt, paid_break_seconds: 0, unpaid_break_seconds: 0 };
  return {
    ...cleanWaitingShift, id: String(id), employee: { id, full_name: name, status: 'active' },
    original: { ...cleanWaitingShift.original, ...times }, effective: times,
    source_revision: { ...cleanWaitingShift.source_revision, shift_id: String(id), revision_token: `s${id}:c0:d0` }, ...over,
  };
};

const MINOR_DETAIL = 'Minor break needed (over 4 continuous hours without a 30-min break)';

const shifts: Shift[] = [
  person(201, 'Kai Student', '2026-12-05T09:00:00+10:00', '2026-12-05T13:15:00+10:00', {
    has_exceptions: true,
    policy_summary: {
      minor_rule_applies: true, minor_break_required: true, minor_break_missing: true, minor_longest_continuous_work_seconds: 15300, meal_required: false,
    },
    compensable_time: { ...cleanWaitingShift.compensable_time, known_compensable_worked_seconds: 15300, original_worked_seconds: 15300 },
  }),
  person(202, 'Ezra Manager', '2026-12-05T08:00:00+10:00', '2026-12-05T16:30:00+10:00', {
    current_review_status: 'approved', auto_approved: true,
    policy_summary: { meal_required: false, meal_rule_exempt: true, minor_break_missing: false },
    compensable_time: { ...cleanWaitingShift.compensable_time, known_compensable_worked_seconds: 30600, original_worked_seconds: 30600 },
  }),
  person(203, 'Hale Cashier', '2026-12-05T08:00:00+10:00', '2026-12-05T14:00:00+10:00', {
    has_exceptions: true,
    policy_summary: { meal_required: true, meal_rule_exempt: false, minor_break_missing: false },
    compensable_time: { ...cleanWaitingShift.compensable_time, known_compensable_worked_seconds: 21600, original_worked_seconds: 21600 },
  }),
];

async function mockReview(page: Page): Promise<void> {
  await mockPhoneLayoutApi(page);
  await page.route(/\/api\/v1\/admin\/timekeeping_reviews(\?|$)/, async (route) => {
    const count = (value: string) => shifts.filter((row) => row.current_review_status === value).length;
    await route.fulfill({ json: {
      company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 0, assigned_review_groups: [{ id: 3, name: 'North Operations', code: 'NORTH', status: 'active' }],
      summary: {
        total_shifts: shifts.length, pending_count: count('pending'), approved_count: count('approved'), denied_count: 0,
        needs_correction_count: 0, exceptions_count: 2, overtime_flagged_count: 0,
      },
      cutoff_controls_enabled: false, review_batches_available: false, pagination: { next_cursor: null }, shifts,
    } });
  });
}

for (const viewport of VIEWPORTS) {
  test.describe(`Minor break and exempt meal rules at ${viewport.width}px`, () => {
    test.use({ viewport, timezoneId: 'Pacific/Guam', colorScheme: 'light' });

    test("names a minor's missing 4-hour break and shows no meal warning for a confirmed exempt worker", async ({ page }) => {
      await mockReview(page);
      await page.goto('/companies/1/timekeeping-review');

      const minorRow = page.getByTestId('shift-row-201');
      await expect(minorRow.getByText('Minor break needed', { exact: true })).toBeVisible();
      await expect(minorRow.getByTestId('shift-row-policy-reasons')).toHaveText(MINOR_DETAIL);
      await expect(minorRow.getByText('4.25 h').filter({ visible: true })).toHaveCount(1);
      await expect(minorRow.getByText('Missed meal break', { exact: true })).toHaveCount(0);

      const exemptRow = page.getByTestId('shift-row-202');
      await expect(exemptRow).toBeVisible();
      await expect(exemptRow.getByText('Missed meal break', { exact: true })).toHaveCount(0);
      await expect(exemptRow.getByTestId('shift-row-policy-reasons')).toHaveCount(0);

      const hourlyRow = page.getByTestId('shift-row-203');
      await expect(hourlyRow.getByText('Missed meal break', { exact: true })).toBeVisible();

      const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
      expect(overflow).toBeLessThanOrEqual(0);

      await minorRow.evaluate((el) => el.scrollIntoView({ block: 'start' }));
      await shot(page, '01-minor-break-needed', viewport.width);
      await exemptRow.evaluate((el) => el.scrollIntoView({ block: 'start' }));
      await shot(page, '02-exempt-no-meal-warning', viewport.width);
    });
  });
}
