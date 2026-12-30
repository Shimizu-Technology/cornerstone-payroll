import { expect, test, type Page, type Route } from '@playwright/test';

// Correcting a saved Bonus on a finished paycheck, the 401(k) limit warning
// before approval, and the header link to fix one person's pay. Every name,
// amount and company here is made up. Set CAPTURE_EVIDENCE=1 to write
// screenshots to evidence/correct-extra-pay/ (CAPTURE_PREFIX=before- with this
// spec run against main's screens, which only takes the pictures).
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../evidence/correct-extra-pay';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const after = PREFIX !== 'before-';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];

async function shot(page: Page, name: string, width: number, fullPage = false): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  // Wait for opening animations (a window fading in) to finish first.
  await page.waitForFunction(() => document.getAnimations().every(animation => animation.playState !== 'running' ||
    animation.effect?.getComputedTiming().iterations === Infinity), undefined, { timeout: 5_000 }).catch(() => undefined);
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${width}-${name}.png`, fullPage });
}

function json(route: Route, body: unknown, status = 200): Promise<void> {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

const avery = {
  id: 31, employee_id: 71, employee_name: 'Avery Example', company_id: 1, employment_type: 'salary', pay_rate: 52000,
  hours_worked: 0, overtime_hours: 0, gross_pay: 3000, net_pay: 2000, total_deductions: 1000, withholding_tax: 300,
  retirement_payment: 500, check_number: null, check_status: null, effective_payment_delivery_method: 'direct_deposit',
};
const blake = {
  ...avery, id: 32, employee_id: 72, employee_name: 'Blake Sample', gross_pay: 4200, net_pay: 3300, total_deductions: 900,
  withholding_tax: 500, retirement_payment: 0,
};
const committedRun = {
  id: 2, company_id: 1, start_date: '2026-12-07', end_date: '2026-12-20', pay_date: '2026-12-24', status: 'committed',
  cycle: 'regular', run_purpose: 'regular', payroll_items: [avery, blake], can_issue_corrective_paycheck: true, can_void: true,
};
const limitWarning = {
  key: 'retirement_limit_addition:31:traditional:payroll_adjustment:0', code: 'retirement_limit_addition', review: null,
  employee_id: 71, payroll_item_id: 41,
  message: 'Avery Example’s 401(k) was cut to $500.00 because of the yearly limit. This paycheck also has a $1,000.00 Bonus. If that Bonus is there to cover the 401(k), change it to $500.00.',
};
const calculatedRun = {
  ...committedRun, id: 3, status: 'calculated', can_issue_corrective_paycheck: false,
  payroll_items: [{ ...avery, id: 41, net_pay: 1600, retirement_payment: 500,
    retirement_rule_snapshot: { election: { plan_name: 'Example 401(k)' }, remaining_after: '0.0', yearly_limit_cut: ['traditional'],
      requested: { traditional: '1000.0', roth: '0.0' }, applied: { traditional: '500.0', roth: '0.0' } } },
  { ...blake, id: 42 }],
  wage_warnings: [limitWarning],
};

const snapshot = (gross: number, net: number, withholding: number) => ({
  gross_pay: gross, net_pay: net, hours_worked: 0, overtime_hours: 0, holiday_hours: 0, pto_hours: 0, bonus: 0, reported_tips: 0,
  tips_paid_out: 0, pay_rate: 52000, withholding_tax: withholding, social_security_tax: 0, medicare_tax: 0,
  employer_social_security_tax: 0, employer_medicare_tax: 0, additional_withholding: 0, retirement_payment: 500,
  roth_retirement_payment: 0, employer_retirement_match: 500, employer_roth_retirement_match: 0, total_additions: 0,
  total_deductions: gross - net, custom_earnings: [], custom_deductions: [], custom_columns_data: {},
});

function preview(body: { corrected_inputs?: { pay_lines?: Array<{ key: string; amount: string }> } }) {
  const sent = body.corrected_inputs?.pay_lines?.find(line => line.key === 'adjustment:0')?.amount;
  const amount = sent === undefined ? 1000 : Number(sent);
  const lowered = amount < 1000;
  const recorded = snapshot(3000, 2000, 300);
  const corrected = lowered ? snapshot(2500, 1650, 250) : recorded;
  const deltas = Object.fromEntries(Object.entries(corrected).filter(([, value]) => typeof value === 'number')
    .map(([key, value]) => [key, Math.round(((value as number) - (recorded[key as keyof typeof recorded] as number)) * 100) / 100]));
  return {
    original: recorded, recorded, corrected, deltas,
    meta: {
      original_pay_period_id: 2, original_payroll_item_id: 31, employee_id: 71, employee_name: 'Avery Example', active_corrective_count: 0,
      review_digest: (lowered ? 'b' : 'a').repeat(64), will_generate_check: false, is_zero_change: !lowered,
      pay_lines: [{ key: 'adjustment:0', label: 'Bonus', kind: 'taxable_addition', source: 'payroll_adjustment', recorded: 1000, corrected: amount }],
      // Blake Sample's earlier correction lowered this payroll's income tax by $50.00.
      income_tax_change: lowered ? -50 : 0, auto_income_tax_deposits: true, income_tax_checks_on_record: 1000,
      income_tax_after_correction: lowered ? 900 : 950, income_tax_deposit_difference: lowered ? 100 : 50,
    },
  };
}

async function fixture(page: Page) {
  await page.route('**/api/v1/**', async route => {
    const request = route.request();
    const path = new URL(request.url()).pathname.replace(/^.*\/api\/v1/, '');
    if (path.endsWith('/cable_ticket')) return json(route, { error: 'Live updates unavailable in this fixture' }, 403);
    if (path.endsWith('/comparison')) return json(route, { error: 'No earlier payday in this fixture' }, 404);
    if (path.endsWith('/tax_year_readiness')) return json(route, { verified_years: [2026, 2027], warnings: [] });
    if (path.endsWith('/client_inbox/pay_period_readiness')) return json(route, { data: [], meta: { lead_days: 5 } });
    if (path.endsWith('/auth/me')) {
      return json(route, { user: { id: 1, name: 'Review Admin', email: 'review@example.test', role: 'admin', organization_id: 1, company_id: 1,
        assigned_company_ids: [1], capabilities: ['payroll_operations'] } });
    }
    if (path.endsWith('/companies')) {
      return json(route, {
        companies: [{ id: 1, organization_id: 1, name: 'First client', active: true, payroll_environment: 'live', pay_frequency: 'biweekly' }],
        can_manage_clients: true, can_switch_company: false, current_company_id: 1,
      });
    }
    if (/\/companies\/\d+$/.test(path)) return json(route, { company: { id: 1, name: 'First client' } });
    if (path === '/admin/pay_periods/2') return json(route, { pay_period: committedRun });
    if (path === '/admin/pay_periods/3') return json(route, { pay_period: calculatedRun });
    if (path === '/admin/pay_periods/2/corrective_paycheck_preview') return json(route, preview(request.postDataJSON()));
    if (path.endsWith('/source_freshness')) return json(route, { source_freshness: { applies: false, release_allowed: true } });
    if (path.endsWith('/checks')) return json(route, { checks: [], meta: { total: 0 } });
    if (path.endsWith('/non_employee_checks')) return json(route, { non_employee_checks: [] });
    if (path.endsWith('/supplemental_pay_periods')) return json(route, { supplemental_pay_periods: [] });
    if (path.endsWith('/timecards')) return json(route, []);
    if (path.endsWith('/payroll_field_inputs')) return json(route, { payroll_field_inputs: { fields: [], assignments: [] } });
    return json(route, { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0, per_page: 50 } });
  });
}

for (const viewport of VIEWPORTS) {
  const { width } = viewport;
  test.describe(`correct extra pay at ${width}px`, () => {
    test.beforeEach(async ({ page }) => { await page.setViewportSize(viewport); await fixture(page); });

    test('a finished payroll points to Results to fix one person’s pay, from Payroll and Paychecks', async ({ page }) => {
      await page.goto('/companies/1/pay-runs/2/work');
      // The first page of a run can wait on the dev server compiling it.
      await expect(page.getByRole('region', { name: 'Payroll workspace' })).toBeVisible({ timeout: 30_000 });
      await page.waitForLoadState('networkidle');
      await shot(page, 'c1-payroll-header', width);

      await page.getByRole('navigation', { name: 'Pay-run workspace sections' }).getByRole('link', { name: /Paychecks/ }).click();
      await expect(page).toHaveURL(/\/pay-runs\/2\/checks/);
      await page.waitForLoadState('networkidle');
      await expect(page.locator('div[aria-busy="true"]')).toHaveCount(0, { timeout: 10_000 });
      await expect(page.getByRole('heading', { name: 'Checks and direct deposit' })).toBeVisible();
      await shot(page, 'c2-paychecks-header', width);
      if (!after) return;
      const header = page.getByRole('region', { name: 'Payroll processing actions' });
      await header.getByRole('link', { name: 'Fix one person’s pay' }).click();
      await expect(page).toHaveURL(/\/pay-runs\/2\/work\?.*#payroll-results$/);
      await expect(page.locator('#payroll-results')).toBeInViewport();
      await shot(page, 'c3-results-after-link', width);
    });

    test('the Correct window lists the saved Bonus and says what to do when pay goes down', async ({ page }) => {
      await page.goto('/companies/1/pay-runs/2/work');
      await page.waitForLoadState('networkidle');
      await page.getByLabel('More actions for Avery Example').filter({ visible: true }).first().click();
      await page.getByRole('button', { name: 'Correct' }).filter({ visible: true }).first().click();
      const dialog = page.getByRole('dialog');
      await expect(dialog).toBeVisible();
      await page.waitForLoadState('networkidle');
      await shot(page, 'a1-correct-window', width);
      if (!after) return;

      await expect(dialog.getByText('Extra pay on this paycheck')).toBeVisible();
      const bonus = dialog.getByLabel('Bonus', { exact: true });
      await expect(bonus).toHaveValue('1000');
      await bonus.fill('500');
      const payDown = dialog.getByText('Take-home pay goes down by $350.00. No payment will be issued.');
      await expect(payDown).toBeVisible();
      await expect(dialog.getByText(/If nobody has been paid yet, close this and check whether you can reopen it with Reopen unpaid payroll in/)).toBeVisible();
      await expect(dialog.getByRole('link', { name: 'Payroll corrections' })).toHaveAttribute('href', '/companies/1/pay-runs/2/activity#payroll-corrections');
      await expect(dialog.getByText(/Already paid\? The original deposit stays at \$2,000\.00 in the app\. Correct pay is \$1,650\.00\./)).toBeVisible();
      const taxes = dialog.getByRole('note').filter({ hasText: 'Guam income tax goes down by $50.00.' });
      await expect(taxes).toContainText('Tax checks on record$1,000.00');
      await expect(taxes).toContainText('Tax after this correction$900.00');
      await expect(taxes).toContainText('Difference$100.00');
      await expect(taxes).toContainText('Before changing or sending any tax check, compare these figures with what has really been deposited and any credit already taken.');
      await expect(taxes).not.toContainText('change it so');
      await expect(taxes).not.toContainText('should be');
      await expect(taxes).not.toContainText('next Guam income tax deposit');
      await expect(dialog.getByText(/overpaid/)).toHaveCount(0);
      await taxes.scrollIntoViewIfNeeded();
      await shot(page, 'a2-correct-pay-down', width);
    });

    test('before approval the pay run says the 401(k) was cut but the Bonus was not', async ({ page }) => {
      await page.goto('/companies/1/pay-runs/3/work');
      await page.waitForLoadState('networkidle');
      await shot(page, 'b1-limit-warning', width);
      if (!after) return;
      await expect(page.getByRole('heading', { name: '401(k) limit warnings' })).toBeVisible();
      await expect(page.getByText(limitWarning.message)).toBeVisible();
      await expect(page.getByRole('link', { name: 'Open Avery Example’s paycheck' })).toHaveAttribute('href', /\/pay-runs\/3\/payroll-items\/41\?/);
      await expect(page.getByText(/401\(k\) cut to \$500\.00 by the yearly limit/).filter({ visible: true }).first()).toBeVisible();
      await page.getByText(/401\(k\) cut to \$500\.00 by the yearly limit/).filter({ visible: true }).first().scrollIntoViewIfNeeded();
      await shot(page, 'b2-results-cut', width);
    });
  });
}
