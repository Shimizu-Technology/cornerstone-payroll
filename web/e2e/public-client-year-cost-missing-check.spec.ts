import { expect, test, type Page, type Route } from '@playwright/test';

// Piece 2c at 390 and 1280 px, every API call mocked with a made-up firm and
// restaurant: this year's payroll cost on Home and first in Reports, "A check
// didn't arrive?" on a finished payday and in Find, and payroll pages that
// open at the top (round 1: R1, R2, K1, K2).
//
// Set CAPTURE_EVIDENCE=1 to write screenshots to docs/evidence/client-year-cost/
// (CAPTURE_PREFIX=before- with this spec run against main's screens, which
// only takes the pictures).
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../docs/evidence/client-year-cost';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const after = PREFIX !== 'before-';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];
const FIRM = 'Tasa Bookkeeping';

async function shot(page: Page, name: string, width: number, fullPage = false): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${width}-${name}.png`, fullPage });
}

function json(route: Route, body: unknown, status = 200): Promise<void> {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

const company = {
  id: 97, organization_id: 4, organization_name: FIRM, name: 'Harbor Finch Kitchen', active: true,
  active_employees: 3, total_employees: 3, pay_frequency: 'biweekly', payroll_intake_source_types: [],
  portal_payroll_files_enabled: false, historical_payroll_enabled: false, client_capabilities: [], client_management: true,
  payroll_environment: 'live', test_workspace: false, practice_portal: false, workspace_can_write: true, workspace_write_permissions: null,
};

const recent = Array.from({ length: 5 }, (_, index) => {
  const end = new Date(Date.UTC(2026, 11, 27 - (index * 14)));
  const start = new Date(end.getTime() - (13 * 86400000));
  const pay = new Date(end.getTime() + (4 * 86400000));
  const iso = (date: Date) => date.toISOString().slice(0, 10);
  return { id: 90 - index, key: `native:${90 - index}`, record_type: 'native', start_date: iso(start), end_date: iso(end), pay_date: iso(pay),
    period_description: `${iso(start)} - ${iso(end)}`, employee_count: 3, total_net: 4163.71, source: 'cornerstone', run_purpose: 'regular' };
});

const totals = {
  paycheck_count: 3, gross_pay: '5211.11', non_taxable_pay: '0.00', employee_taxes: '612.40', other_employee_deductions: '25.00',
  loan_repayments: '0.00', tips_paid_out: '410.00', net_pay: '4163.71', check_count: 2, check_disbursement_total: '1500.00',
  direct_deposit_count: 1, direct_deposit_disbursement_total: '2663.71', non_disbursed_adjustment: '0.00', employer_taxes: '398.65',
  employer_contributions: '240.00', total_payroll_cost: '5849.76', no_pay_count: 0, reported_tips: '750.00', tips_in_checks: '340.00',
};

const item = (id: number, name: string, extra: Record<string, unknown>) => ({
  id, employee_id: id, employee_name: name, employment_type: 'hourly', pay_rate: 15, total_hours: 80, hours_worked: 80, gross_pay: 1200,
  net_pay: 980, total_deductions: 220, taxes_total: '200.00', other_deductions: '20.0', reported_tips: '0.0', tips_paid_in_cash: '0.0',
  tips_in_check: '0.0', effective_check_date: '2026-12-31', pay_stub_available: false, ...extra,
});

const payday = {
  id: 90, company_id: 97, start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2026-12-31', status: 'committed', run_purpose: 'regular',
  correction_status: null, client_payroll_approval_required: false, payroll_review: null, payroll_review_history: [], can_decide_payroll_review: false,
  totals, can_download_payroll: true,
  payroll_items: [
    item(1, 'Mia Sample', { payment_method: 'paper_check', check_state: null }),
    item(2, 'Leo Example', { payment_method: 'direct_deposit', check_state: null }),
    item(3, 'Ana Voided', { payment_method: 'paper_check', check_state: 'voided' }),
  ],
};

const annualRow = (year: number, cost: number, imported = 0) => ({
  year, payroll_count: 24, paycheck_count: 72, employee_count: 3, cornerstone_payroll_count: 24 - imported, cornerstone_paycheck_count: 60,
  quickbooks_payroll_count: imported, quickbooks_paycheck_count: imported * 3, quickbooks_record_count: imported * 3, opening_summary_count: 0,
  adjustment_count: 0, excluded_unlinked_paycheck_count: 0, excluded_unlinked_gross_pay: 0, excluded_unlinked_net_pay: 0, hours: 5760,
  gross_pay: cost * 0.89, non_taxable_pay: 0, adjusted_gross: cost * 0.89, pretax_deductions: 0, employee_taxes: cost * 0.1,
  after_tax_deductions: 0, net_pay: 99928.84, employer_taxes: cost * 0.07, employer_contributions: cost * 0.04, total_payroll_cost: cost,
});

async function mockClient(page: Page): Promise<void> {
  // Noon on the Dec 31 payday in Guam: the checks and deposits are due today.
  await page.clock.setFixedTime(new Date('2026-12-31T02:00:00Z'));
  // Anything else the screens load answers empty. Registered first, so the routes below take precedence.
  await page.route('**/api/v1/**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25 }, stats: {} }));
  await page.route('**/api/v1/auth/me', route => json(route, { user: {
    id: 41, email: 'manager@harborfinch.example', name: 'Wren Example', role: 'client', client_access_level: 'manager',
    organization_id: 4, organization_name: FIRM, company_id: 97, company_name: company.name, home_company_id: 97, assigned_company_ids: [97],
  } }));
  await page.route('**/api/v1/companies', route => json(route, {
    companies: [company], can_manage_clients: false, can_view_client_management: false, can_switch_company: false, billing_company_ids: [], current_company_id: 97,
  }));
  await page.route('**/api/v1/client/dashboard_summary**', route => json(route, { data: { enabled: false } }));
  await page.route('**/api/v1/client/documents**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 1 } }));
  await page.route('**/api/v1/client/reports/dashboard', route => json(route, { stats: {
    total_employees: 3, active_employees: 3, current_pay_period: null, recent_payrolls: recent,
    ytd_totals: { year: 2026, gross_pay: 140380.5, net_pay: 99928.84, total_payroll_cost: 157726.4, payroll_count: 24, imported_payroll_count: 6,
      imported_opening_summary_count: 0, withholding_tax: 0, social_security_tax: 0, medicare_tax: 0, retirement: 0 },
  } }));
  await page.route('**/api/v1/client/reports/annual_payroll_summary', route => json(route, {
    current_year: 2026,
    report: { type: 'annual_payroll_summary', meta: { company_id: 97, company_name: company.name, generated_at: '2026-12-27T00:00:00Z', period_basis: 'pay_date' },
      source_statement: 'Payroll from before Cornerstone is shown exactly as it was in QuickBooks.',
      years: [annualRow(2026, 157726.4, 6), annualRow(2025, 151002.18, 24)],
      totals: { ...annualRow(0, 308728.58), year_count: 2 } },
  }));
  await page.route('**/api/v1/client/pay_periods?**', route => json(route, {
    pay_periods: recent.map(row => ({ ...row, status: 'committed', company_id: 97, includes_base_salary: true, includes_recurring_items: true,
      total_gross: 5211.11, source: { system: 'cornerstone', label: 'Cornerstone', detail: '', locked: false } })),
    meta: { current_page: 1, total_pages: 1, total_count: 5, per_page: 25, statuses: {}, sources: {}, years: [2026] }, open_period: null,
  }));
  await page.route(/\/api\/v1\/client\/pay_periods\/\d+$/, route => json(route, { pay_period: payday }));
  await page.route('**/api/v1/client/portal_threads**', route => json(route, { data: [], meta: { has_more: false, total_count: 0 } }));
}

/** Where the app page is scrolled: the document below lg, <main> from lg. */
function scrolled(page: Page): Promise<number> {
  return page.evaluate(() => {
    const main = document.querySelector('main');
    return main && ['auto', 'scroll'].includes(getComputedStyle(main).overflowY) ? main.scrollTop : window.scrollY;
  });
}

for (const viewport of VIEWPORTS) {
  test.describe(`Client year cost and missing check at ${viewport.width}px`, () => {
    test.use({ viewport, timezoneId: 'Pacific/Guam', colorScheme: 'light' });

    test("this year's payroll cost, a payroll that opens at the top, and A check didn't arrive?", async ({ page }) => {
      await mockClient(page);

      // Home: this year's payroll cost, not net pay.
      await page.goto('/app');
      await expect(page.getByText('Recent payrolls').first()).toBeVisible();
      if (after) {
        await expect(page.getByText("This year's payroll cost")).toBeVisible();
        await expect(page.getByText('$157,726.40')).toBeVisible();
        await expect(page.getByText('YTD net pay')).toHaveCount(0);
      }
      await page.getByText(after ? "This year's payroll cost" : 'YTD net pay').scrollIntoViewIfNeeded();
      await shot(page, 'home-cost', viewport.width);

      // Opening a payroll from far down Home starts at its top.
      const row = page.getByRole('button', { name: /Dec 31, 2026/ }).last();
      // Home briefly runs taller while it loads (its loading lines can last longer than a moment on a
      // busy machine); take its place once nothing is loading and its height holds still.
      await expect(page.locator('main [aria-busy="true"]')).toHaveCount(0);
      // The app's font arriving re-wraps the text and makes Home shorter.
      await page.evaluate(async () => { await document.fonts.ready; });
      const toBottom = () => page.evaluate(() => {
        const main = document.querySelector('main');
        const scroller = main && ['auto', 'scroll'].includes(getComputedStyle(main).overflowY) ? main : document.scrollingElement!;
        scroller.scrollTop = scroller.scrollHeight;
        return scroller.scrollHeight;
      });
      let height = await toBottom();
      await expect.poll(async () => {
        const before = height;
        await page.waitForTimeout(200);
        height = await toBottom();
        return height === before;
      }).toBe(true);
      const homeScroll = await scrolled(page);
      // A phone scrolls far down Home to reach it; a computer may fit Home on one screen.
      if (viewport.width < 1024) expect(homeScroll).toBeGreaterThan(0);
      // A plain click: Playwright's click() would scroll the row into view first and move the place being left.
      await row.dispatchEvent('click');
      await expect(page.getByRole('heading', { name: 'Dec 31, 2026 payday' }).first()).toBeVisible();
      await page.waitForTimeout(300);
      if (after) expect(await scrolled(page)).toBe(0);
      await shot(page, 'payday-opened-from-home', viewport.width);

      // Back returns to the place on Home.
      if (after) {
        await page.goBack();
        await expect(page.getByText("This year's payroll cost")).toBeVisible();
        await expect.poll(() => scrolled(page)).toBeGreaterThanOrEqual(homeScroll - 5);
        await page.goForward();
        await expect(page.getByRole('heading', { name: 'Dec 31, 2026 payday' }).first()).toBeVisible();
      }

      if (!after) return;
      // A check didn't arrive? on the finished payday.
      const panel = page.locator('#missing-check');
      await panel.scrollIntoViewIfNeeded();
      await panel.getByLabel('Who?').selectOption({ label: 'Ana Voided · paper check' });
      await expect(panel).toContainText('Paper check');
      await expect(panel).toContainText('Check date: Dec 31, 2026');
      await expect(panel).toContainText(`This check shows as voided. Don't cash it. Ask ${FIRM} whether a new check is coming.`);
      await panel.getByLabel('Who?').selectOption({ label: 'Mia Sample · paper check' });
      await expect(panel).toContainText('Paper check');
      await expect(panel).not.toContainText('Paid by');
      // Forward is still returning the page to its place for a moment; a person's own scroll would stop it.
      await expect(async () => {
        await panel.evaluate(element => element.scrollIntoView({ block: 'center' }));
        await page.waitForTimeout(200);
        await expect(panel).toBeInViewport({ ratio: 0.5, timeout: 100 });
      }).toPass();
      await shot(page, 'payday-missing-check', viewport.width);
      await panel.getByRole('button', { name: `Tell ${FIRM}` }).click();
      await expect(page).toHaveURL(/\/messages$/);
      const body = page.getByLabel(`Message ${FIRM}`).first();
      await expect(body).toHaveValue("Mia Sample's paper check from the Dec 31, 2026 payday (pay period Dec 14 – 27, 2026) hasn't arrived. Can you look into it?");
      await shot(page, 'message-ready', viewport.width);
    });

    test("Reports starts with this year's payroll cost; Find knows A check didn't arrive?", async ({ page }) => {
      await mockClient(page);
      await page.goto('/reports');
      await expect(page.getByRole('heading', { name: 'Reports', level: 1 })).toBeVisible();
      if (after) {
        const card = page.locator('#this-years-payroll-cost');
        await expect(card).toContainText('$157,726.40');
        await expect(card).toContainText('2026 · 24 paydays');
        await expect(card).toContainText('For paydays from your earlier payroll records, it uses the total cost those records show.');
      }
      await shot(page, 'reports-top', viewport.width);
      if (after) {
        // Two older paychecks whose employer amounts couldn't be confirmed: one short line says so.
        await page.route('**/api/v1/client/reports/annual_payroll_summary', route => json(route, {
          current_year: 2026,
          report: { type: 'annual_payroll_summary', meta: { company_id: 97, company_name: company.name, generated_at: '2026-12-27T00:00:00Z', period_basis: 'pay_date' },
            source_statement: 'Payroll from before Cornerstone is shown exactly as it was in QuickBooks.',
            years: [{ ...annualRow(2026, 157726.4, 6), unconfirmed_employer_paycheck_count: 2 }, annualRow(2025, 151002.18, 24)],
            totals: { ...annualRow(0, 308728.58), year_count: 2 } },
        }));
        await page.reload();
        const card = page.locator('#this-years-payroll-cost');
        await expect(card).toContainText(`2 older paychecks have employer amounts we couldn't confirm. Ask ${FIRM} before using this number.`);
        await shot(page, 'reports-unconfirmed', viewport.width);

        // "See every year" goes to the annual totals, which say it again under 2026; Back returns to where the link was pressed.
        const everyYear = page.getByRole('link', { name: 'See every year' });
        await everyYear.scrollIntoViewIfNeeded();
        // Let the page note where it is before leaving it.
        await page.evaluate(() => new Promise<void>((done) => requestAnimationFrame(() => requestAnimationFrame(() => done()))));
        const left = await scrolled(page);
        await everyYear.click();
        const annual = page.locator('#annual-payroll-totals');
        await expect(annual).toContainText(`2 older paychecks have employer amounts we couldn't confirm. Ask ${FIRM} before using this number.`);
        await expect.poll(() => scrolled(page)).toBeGreaterThan(left + 200);
        await page.waitForTimeout(400);
        // The phone cards or the table, whichever this width shows.
        const yearNote = annual.locator('p:visible', { hasText: '2 older paychecks have employer amounts' });
        await expect(yearNote).toHaveCount(1);
        await yearNote.evaluate(element => element.scrollIntoView({ block: 'center' }));
        await page.waitForTimeout(200);
        await shot(page, 'annual-totals-unconfirmed', viewport.width);
        await page.goBack();
        await expect(page).not.toHaveURL(/#annual-payroll-totals/);
        await expect.poll(() => scrolled(page)).toBe(left);
      }

      await page.getByRole('button', { name: /^Find a page…?$/ }).first().click();
      await page.getByRole('textbox', { name: 'Find a page' }).fill('check');
      await shot(page, 'find-check', viewport.width);
      if (!after) return;
      await page.getByRole('button', { name: /A check didn't arrive\?/ }).click();
      await expect(page).toHaveURL(/\/missing-check$/);
      await expect(page.getByLabel('Which payday?')).toBeVisible();
      await page.getByLabel('Who?').selectOption({ label: 'Leo Example · bank deposit' });
      await expect(page.locator('#missing-check')).toContainText('Bank deposit');
      await expect(page.locator('#missing-check')).toContainText('Deposit date: Dec 31, 2026');
      await shot(page, 'find-missing-check-page', viewport.width);
    });
  });
}
