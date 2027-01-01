import { expect, test } from '@playwright/test';
import { retestBaseline, retestShot } from './helpers/retest-small-3-evidence';

const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const before = process.env.E2E_BEFORE === '1' || retestBaseline;
const treasury = 'United States Treasury';
const drt = 'Guam Department of Revenue and Taxation';
const obligations = [
  { pay_period_id: 19, authority: treasury, calculated_amount: 400, paid_amount: 150, outstanding_amount: 250, status: 'partially_paid' },
  { pay_period_id: 19, authority: drt, calculated_amount: 200, paid_amount: 225, outstanding_amount: -25, status: 'credit' },
  { pay_period_id: 18, authority: treasury, calculated_amount: 125, paid_amount: 0, outstanding_amount: 125, status: 'unpaid', period_start: '2026-11-16', period_end: '2026-11-29', pay_date: '2026-11-30', due_date: '2026-12-21' },
  { pay_period_id: 20, authority: drt, calculated_amount: 40, paid_amount: 0, outstanding_amount: 40, status: 'unpaid' },
].map(row => ({
  key: `${row.pay_period_id}:${row.authority}`, liability_date: '2026-12-18',
  period_start: '2026-11-30', period_end: '2026-12-13', pay_date: '2026-12-18',
  due_date: null, prepared_amount: row.paid_amount, unreserved_amount: row.outstanding_amount,
  entry_ids: [], categories: [], payments: [], ...row,
}));

for (const width of [390, 1280]) {
  test(`taxes show the linked payday and use the batch before editing at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
    const calls: string[] = [];
    await page.route('**/api/v1/**', async route => {
      const path = new URL(route.request().url()).pathname.replace(/^.*\/api\/v1/, '');
      if (path === '/auth/me') return route.fulfill({ json: { user: {
        id: 1, role: 'admin', email: 'review@example.test', company_id: 1, organization_id: 1,
        name: 'Review Admin', organization_name: 'Tasa Bookkeeping', capabilities: ['payroll_operations'], assigned_company_ids: [1],
      } } });
      if (path === '/companies') return route.fulfill({ json: {
        companies: [{ id: 1, name: 'Coral Kitchen', organization_name: 'Tasa Bookkeeping', active: true, payroll_environment: 'live' }],
        current_company_id: 1, can_switch_company: false,
      } });
      if (path === '/admin/payroll_liability_center') return route.fulfill({ json: { payroll_liability_center: {
        company_id: 1, as_of: '2026-12-20', remittance_estimates_enabled: true, remittance_recording_enabled: false,
        totals: { calculated_amount: 765, prepared_amount: 375, paid_amount: 375, outstanding_amount: 390, unreserved_amount: 390, overdue_count: 0 },
        obligations, payments: [],
      } } });
      if (path === '/admin/payroll_liability_center/estimates') {
        calls.push('estimates');
        return route.fulfill({ json: { remittance_estimates: {
          schema_version: 'remittance_estimate.v1',
          rows: [{
            pay_period_id: 19, authority: treasury, estimated_latest_on: '2026-12-23', flags: [], review_reasons: [],
            period_start: '2026-11-30', period_end: '2026-12-13', withheld_amount: 200, employer_amount: 200,
            wage_delivery: {}, remittance: {},
          }, {
            pay_period_id: 20, authority: drt, estimated_latest_on: null, flags: [], review_reasons: [],
            period_start: '2026-11-30', period_end: '2026-12-13', withheld_amount: 40, employer_amount: 0,
            wage_delivery: {}, remittance: {},
            tax_deposit_date: { status: 'deposit_due', draft: true, due_on: '2027-01-15', rule: 'monthly', activation_id: 1 },
          }],
          coverage: { total: 1, covered: 1, reversed_only: 0, no_liability_expected: 0, missing: 0 },
          uncovered_deductions: [], pagination: { page: 1, next_page: 2 },
        } } });
      }
      if (path === '/admin/payroll_liability_center/due_date_context') {
        const params = new URL(route.request().url()).searchParams;
        calls.push(params.has('display') ? 'row display' : 'editor');
        return route.fulfill({ json: { estimated_latest_on: '2026-12-23' } });
      }
      return route.fulfill({ json: { data: [] } });
    });
    await page.goto('/checks-payments?tab=taxes-owed&payday=19&company=1');
    const payday = page.getByRole('region', { name: 'This payday · Dec 18, 2026' });
    await expect(payday).toBeVisible();
    if (!before) {
      await expect(payday.getByText('Taxes for this payday')).toHaveCount(2);
      await expect(payday).toContainText('Still owed $250.00');
      await expect(payday).toContainText('Overpaid by $25.00');
      expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBe(0);
    }
    if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${before ? 'before' : 'after'}-${width}-taxes-owed.png` });
    const monthBalance = page.getByRole('region', { name: 'Balance by payday month' });
    const estimateBar = page.locator('summary').filter({ hasText: 'Due-date estimates' });
    await expect(estimateBar).toBeVisible();
    if (!before) {
      await expect(monthBalance).toContainText(/December 2026.*Still owed \$265.00/);
      await expect(monthBalance).toContainText(/November 2026.*Still owed \$125.00/);
      await expect(page.getByText('Next due date Dec 21, 2026', { exact: true })).toBeVisible();
      const draft = page.getByText('Draft due date Jan 15, 2027. Guam DRT hasn’t confirmed the draft rule yet.');
      await expect(draft).toBeVisible();
      await expect(estimateBar.locator('..')).not.toHaveAttribute('open');
    }
    await retestShot(page, before ? page.getByText('All unpaid paydays', { exact: true }) : monthBalance, 'taxes-by-month', width);
    await retestShot(page, before ? estimateBar : page.getByText('Draft due date Jan 15, 2027. Guam DRT hasn’t confirmed the draft rule yet.'), 'tax-due-dates', width);
    if (before) return;

    const editors = page.getByLabel(/^Due date for/);
    await expect(editors).toHaveCount(4);
    for (const editor of await editors.all()) await editor.scrollIntoViewIfNeeded();
    await expect(page.getByText(/Estimated due date Dec 23, 2026/)).toHaveCount(1);
    await expect(page.getByText(/Draft deposit estimate Jan 15, 2027/)).toHaveCount(1);
    // Said once for each of the two agencies, not on every payday.
    await expect(page.getByText(/No due date entered/)).toHaveCount(2);
    expect(calls).toEqual(['estimates']);
    await editors.first().focus();
    await expect.poll(() => calls).toEqual(['estimates', 'editor']);
  });
}
