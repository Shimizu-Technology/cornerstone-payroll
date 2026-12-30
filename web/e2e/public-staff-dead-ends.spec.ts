import { expect, test, type Page, type Route } from '@playwright/test';

// Staff dead ends (usability piece 4a-ii). Every name, amount and company here
// is made up. Set CAPTURE_EVIDENCE=1 to write screenshots to
// docs/evidence/staff-dead-ends/ (CAPTURE_PREFIX=before- with this spec run
// against main's screens, which only takes the pictures).
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../docs/evidence/staff-dead-ends';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const after = PREFIX !== 'before-';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];

async function shot(page: Page, name: string, width: number, fullPage = false): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${width}-${name}.png`, fullPage });
}

function json(route: Route, body: unknown, status = 200): Promise<void> {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

const PEOPLE = ['Casey Example', 'Jordan Sample', 'Riley Placeholder', 'Morgan Test', 'Avery Demo', 'Quinn Fixture'];
const items = PEOPLE.map((name, index) => ({
  id: 30 + index, employee_id: 70 + index, employee_name: name, company_id: 1, employment_type: 'hourly', pay_rate: 12,
  hours_worked: 80, overtime_hours: 0, gross_pay: 960 + index * 10, net_pay: 860 + index * 9, total_deductions: 100,
  withholding_tax: 50, check_number: String(2001 + index), check_status: 'printed', effective_payment_delivery_method: 'paper_check',
}));
const committedRun = {
  id: 2, company_id: 1, start_date: '2026-11-30', end_date: '2026-12-13', pay_date: '2026-12-18', status: 'committed',
  cycle: 'regular', run_purpose: 'regular', payroll_items: items, can_issue_corrective_paycheck: true,
};
const bonusRun = {
  id: 5, company_id: 1, start_date: '2026-12-24', end_date: '2026-12-24', pay_date: '2026-12-24', status: 'draft',
  cycle: 'regular', run_purpose: 'bonus',
  payroll_items: [{ ...items[0], id: 50, hours_worked: 0, gross_pay: 0, net_pay: 0, total_deductions: 0, withholding_tax: 0, check_number: null, check_status: null, bonus: 0 }],
};
const metric = (current: number, previous: number) => ({ current, previous, delta: current - previous, percent_delta: previous ? Math.round((current - previous) / previous * 10_000) / 100 : null });
const comparison = {
  comparison_kind: 'previous_period',
  current_pay_period: { id: 2, start_date: '2026-11-30', end_date: '2026-12-13', pay_date: '2026-12-18', status: 'committed' },
  previous_pay_period: { id: 1, start_date: '2026-11-16', end_date: '2026-11-29', pay_date: '2026-12-04', status: 'committed' },
  summary: {
    employee_count: metric(6, 6), gross_pay: metric(5910, 5875.5), net_pay: metric(5295, 5260.25),
    fit: metric(300, 296), reported_tips: metric(0, 0), loan_deduction: metric(0, 0),
  },
  employee_changes: [],
  review_flags: { status: 'ok', warning_count: 0, review_count: 0, message: 'No changes need a look.' },
  benchmark: null,
};
const historyRow = {
  key: 'native:2', record_type: 'native', id: 2, company_id: 1, start_date: '2026-11-30', end_date: '2026-12-13', pay_date: '2026-12-18',
  status: 'calculated', run_purpose: 'regular', includes_base_salary: true, includes_recurring_items: true, correction_status: null,
  notes: null, compliance_warnings: [], parallel_run: false, test_workspace_role: null, employee_count: 6, total_gross: 5910, total_net: 5295,
  processed_at: null, processed_by_name: null, source: { system: 'cornerstone', label: 'Cornerstone', detail: 'Cornerstone', locked: false },
  capabilities: { view: true, edit: true, delete: true, enter_hours: true, run: true, approve: true, commit: true },
};
const periodDetail = {
  ref: '88', id: 88, start_date: '2026-11-30', end_date: '2026-12-13', label: 'Nov 30 – Dec 13, 2026', pay_date: '2026-12-18',
  accepts_files: true, status: 'waiting_for_files', status_label: 'Waiting for files', open_for_files: true, opens_on: '2026-12-10',
  current_revision: null, last_submitted_at: null, status_changed_at: null, source: 'pay_period', pay_period_id: 2,
  schedule_note: '', thread_id: null, allowed_actions: [], file_requests: [], standing_changes: [], submissions: [], drafts: [], history: [],
};

type Options = { readinessDelayMs?: number; companyTwo?: boolean };

async function fixture(page: Page, options: Options = {}) {
  page.on('console', message => { if (message.type() === 'error') console.log(`console error: ${message.text()}`); });
  await page.route('**/api/v1/**', async route => {
    const request = route.request();
    const path = new URL(request.url()).pathname.replace(/^.*\/api\/v1/, '');
    const company = request.headers()['x-company-id'] ?? '';
    if (path.endsWith('/cable_ticket')) return json(route, { error: 'Live updates unavailable in this fixture' }, 403);
    if (path === '/admin/pay_periods/2/comparison') return json(route, comparison);
    if (path.endsWith('/comparison')) return json(route, { error: 'No earlier payday in this fixture' }, 404);
    if (path.endsWith('/tax_year_readiness')) {
      if (options.readinessDelayMs) await new Promise(resolve => setTimeout(resolve, options.readinessDelayMs));
      return json(route, options.readinessDelayMs
        ? { verified_years: [2026], warnings: [{ tax_year: 2027, message: '2027 tax tables are waiting for a final check before payroll for 2027 can be calculated.' }] }
        : { verified_years: [2026, 2027], warnings: [] });
    }
    if (path.endsWith('/client_inbox/pay_period_readiness')) return json(route, { data: [], meta: { lead_days: 5 } });
    if (path.endsWith('/auth/me')) {
      return json(route, { user: { id: 1, name: 'Review Admin', email: 'review@example.test', role: 'admin', organization_id: 1, company_id: 1,
        assigned_company_ids: [1, 2], capabilities: ['payroll_operations'] } });
    }
    if (path.endsWith('/companies')) {
      return json(route, {
        companies: [
          { id: 1, organization_id: 1, name: 'First client', active: true, payroll_environment: 'live', pay_frequency: 'biweekly' },
          ...(options.companyTwo ? [{ id: 2, organization_id: 1, name: 'Second client', active: true, payroll_environment: 'live', pay_frequency: 'biweekly' }] : []),
        ],
        can_manage_clients: true, can_switch_company: Boolean(options.companyTwo), current_company_id: 1,
      });
    }
    if (/\/companies\/\d+$/.test(path)) return json(route, { company: { id: Number(path.split('/').pop()), name: 'First client' } });
    if (path === '/admin/payroll_submission_periods/88') {
      return company === '2' ? json(route, { error: 'Pay period not found' }, 404) : json(route, { data: periodDetail });
    }
    if (path === '/admin/payroll_submission_periods') return json(route, { data: company === '2' ? [] : [periodDetail], meta: { derives_from_schedule: false } });
    if (path === '/admin/pay_periods/2') return json(route, { pay_period: committedRun });
    if (path === '/admin/pay_periods/5') return json(route, { pay_period: bonusRun });
    if (path === '/admin/pay_periods' && request.method() === 'POST') return json(route, { pay_period: bonusRun }, 201);
    if (path.endsWith('/payroll_history')) {
      return json(route, { data: [historyRow], meta: { current_page: 1, per_page: 50, total_count: 1, total_pages: 1, statuses: { calculated: 1 }, sources: { cornerstone: 1 }, years: [2026] } });
    }
    if (path.endsWith('/agency_notices')) {
      return json(route, { data: [], summary: { overdue_count: 0, due_soon_count: 0, open_count: 0, demo_open_count: 0 },
        meta: { total_count: 0, page: 1, per_page: 25, total_pages: 0, as_of_chst: '2026-12-27T09:00:00+10:00', timezone: 'Pacific/Guam',
          scope_cue: 'All clients you can see', eastern_time_cutoff_message: '', eligible_companies: [] } });
    }
    if (path === '/admin/employees' && new URL(request.url()).searchParams.get('eligible_pay_period_id') === '5') {
      return json(route, { data: [
        { id: 70, company_id: 1, first_name: 'Casey', last_name: 'Example', employment_type: 'hourly', pay_rate: 12, status: 'active', pay_frequency: 'biweekly' },
        { id: 71, company_id: 1, first_name: 'Jordan', last_name: 'Sample', employment_type: 'hourly', pay_rate: 12, status: 'active', pay_frequency: 'biweekly' },
      ], meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 100 } });
    }
    if (path.endsWith('/checks')) return json(route, { checks: [], meta: { total: 0 } });
    if (path.endsWith('/non_employee_checks')) return json(route, { non_employee_checks: [] });
    if (path.endsWith('/supplemental_pay_periods')) return json(route, { supplemental_pay_periods: [] });
    if (path.endsWith('/timecards')) return json(route, []);
    if (path.endsWith('/payroll_field_inputs')) return json(route, { payroll_field_inputs: { fields: [], assignments: [] } });
    return json(route, { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0, per_page: 50 } });
  });
}

async function switchToSecondClient(page: Page, width: number) {
  if (width < 1024) await page.getByRole('button', { name: 'Open navigation' }).click();
  const menu = width < 1024 ? page.getByRole('dialog', { name: 'Navigation' }) : page.getByRole('navigation', { name: 'Main menu' });
  await menu.getByRole('button', { name: /First client/ }).click();
  await page.getByRole('button', { name: 'Second client' }).click();
}

for (const viewport of VIEWPORTS) {
  const { width } = viewport;
  test.describe(`staff dead ends at ${width}px`, () => {
    test.beforeEach(async ({ page }) => { await page.setViewportSize(viewport); });

    test('switching clients on a pay period file goes to the new client’s pay periods', async ({ page }) => {
      await fixture(page, { companyTwo: true });
      await page.goto('/companies/1/payroll-submissions/88');
      await expect(page.getByText('Nov 30 – Dec 13, 2026').first()).toBeVisible();
      await switchToSecondClient(page, width);
      await page.waitForLoadState('networkidle');
      await page.waitForTimeout(2_500);
      await shot(page, '1-client-switch', width);
      if (!after) return;
      await expect(page).toHaveURL(/\/companies\/2\/payroll-submissions$/);
      await expect(page.getByText('Pay period not found')).toHaveCount(0);
    });

    test('payroll corrections say how to fix one person, and the last row’s menu is not cut off', async ({ page }) => {
      await fixture(page);
      await page.goto('/companies/1/pay-runs/2/work');
      await expect(page.getByRole('region', { name: 'Payroll workspace' })).toBeVisible();
      await page.waitForLoadState('networkidle');
      const compare = page.locator('summary').filter({ hasText: /Compare with last payday|Prior-period comparison/ }).first();
      const firstPerson = page.getByText('Avery Demo').filter({ visible: true }).first();
      if (after) expect((await compare.boundingBox())!.y).toBeLessThan((await firstPerson.boundingBox())!.y);
      await compare.click();
      await page.getByText('Gross pay').filter({ visible: true }).last().waitFor();
      await compare.evaluate(element => element.scrollIntoView({ block: 'start' }));
      await page.waitForTimeout(300);
      await shot(page, '3-compare-above-list', width);
      if (after) {
        const cards = compare.locator('xpath=..').locator('.grid').first().locator('> *');
        for (const card of await cards.all()) {
          const box = (await card.boundingBox())!;
          expect(box.x + box.width).toBeLessThanOrEqual(width);
        }
      }
      await compare.click();

      const lastMenu = page.getByLabel('More actions for Riley Placeholder').filter({ visible: true }).first();
      await lastMenu.evaluate(element => element.scrollIntoView({ block: 'end' }));
      await page.waitForTimeout(200);
      await lastMenu.click();
      await page.waitForTimeout(300);
      await shot(page, '2b-last-row-menu', width);
      if (after) {
        const panel = page.locator('details[data-result-menu][open] [data-result-menu-panel]');
        const box = (await panel.boundingBox())!;
        expect(box.y + box.height).toBeLessThanOrEqual(viewport.height);
        expect(box.x).toBeGreaterThanOrEqual(0);
        expect(box.x + box.width).toBeLessThanOrEqual(width);
      }
      await page.keyboard.press('Escape');

      await page.getByRole('navigation', { name: 'Pay-run workspace sections' }).getByRole('link', { name: /Activity/ }).click();
      const heading = page.getByRole('heading', { name: /corrections/i }).first();
      await heading.waitFor();
      await page.locator('#payroll-corrections').evaluate(element => element.scrollIntoView({ block: 'start' }));
      await page.waitForTimeout(300);
      await shot(page, '2a-corrections', width);
      if (!after) return;
      await expect(page.locator('#payroll-corrections').getByText('Fix one person’s pay')).toBeVisible();
      await expect(page.getByRole('link', { name: 'Go to Results' })).toBeVisible();
    });

    test('a one-day bonus run is accepted, and its page says what comes next', async ({ page }) => {
      await fixture(page);
      await page.goto('/companies/1/pay-runs?new_regular=2026-12-24_2026-12-24_2026-12-24');
      const form = page.getByRole('dialog', { name: /New Pay Period|Create Pay Period/ });
      await expect(form).toBeVisible();
      await form.getByLabel('Run purpose').selectOption('bonus');
      if (after) {
        await expect(form.getByLabel('Start Date')).toHaveCount(0);
        await expect(form.getByLabel('End Date')).toHaveCount(0);
        await expect(form.getByLabel('Bonus payday')).toHaveValue('');
        await form.getByLabel('Bonus payday').fill('2026-12-24');
        await expect(form.getByText(/one day/)).toBeVisible();
      }
      await shot(page, '4a-one-day-bonus-form', width);
      const created = after ? page.waitForRequest(request => request.method() === 'POST' && new URL(request.url()).pathname.endsWith('/api/v1/admin/pay_periods')) : null;
      await form.getByRole('button', { name: /^Create/ }).click();
      if (created) {
        // The screen sent the run, as a bonus on one day, and the window closed.
        const sent = (await created).postDataJSON().pay_period;
        expect(sent).toMatchObject({ run_purpose: 'bonus', start_date: '2026-12-24', end_date: '2026-12-24' });
        await expect(form).toBeHidden();
        await expect(page.getByText(/Only a bonus, commission or off-cycle tips run can be a single day/)).toHaveCount(0);
      } else {
        await page.waitForTimeout(800);
      }
      await shot(page, '4b-one-day-bonus-created', width);

      await page.goto('/companies/1/pay-runs/5/work');
      await expect(page.getByRole('region', { name: 'Payroll workspace' })).toBeVisible();
      await page.waitForLoadState('networkidle');
      await page.getByText(/Enter (bonus amounts|Hours)/).filter({ visible: true }).first().evaluate(element => element.scrollIntoView({ block: 'start' }));
      await page.waitForTimeout(300);
      await shot(page, '5-bonus-run', width, width < 1024);
      if (!after) return;
      await expect(page.getByText('Enter bonus amounts').first()).toBeVisible();
      await expect(page.getByText('What comes next')).toBeVisible();
      await expect(page.getByText('Enter Hours', { exact: true })).toHaveCount(0);
      const enterPay = page.getByRole('button', { name: 'Enter pay', exact: true });
      await enterPay.focus();
      await enterPay.press('Enter');
      await expect(page.getByRole('textbox', { name: 'Bonus this payroll for Jordan Sample' })).toBeFocused();
    });

    test('the pay period list does not move while the notice above it loads', async ({ page }) => {
      await fixture(page, { readinessDelayMs: 1_200 });
      await page.goto('/companies/1/pay-runs');
      const row = page.getByText('Nov 30 – Dec 13, 2026').filter({ visible: true }).first();
      await row.waitFor();
      const firstY = (await row.boundingBox())!.y;
      await page.waitForTimeout(1_800);
      const settledY = (await row.boundingBox())!.y;
      console.log(`${PREFIX}${width}: first row first seen at y=${firstY}, after load at y=${settledY}`);
      await shot(page, '6-list-loaded', width);
      if (after) expect(settledY).toBe(firstY);
    });

    test('reopening a saved bonus draft restores the amount without focusing or scrolling', async ({ page }) => {
      await fixture(page);
      await page.route('**/api/v1/admin/pay_periods/5', route => json(route, { pay_period: {
        ...bonusRun, worksheet_draft_enabled: true, worksheet_draft: {
          lock_version: 1, payload: { employees: { 71: { bonus: 125 } }, additional_employee_ids: [71] },
        },
      } }));
      await page.goto('/companies/1/pay-runs/5/work');
      const amount = page.getByRole('textbox', { name: 'Bonus this payroll for Jordan Sample' });
      await expect(amount).toHaveValue('125.00');
      await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
      await expect(amount).not.toBeFocused();
      expect(await page.evaluate(() => Math.max(window.scrollY, ...Array.from(document.querySelectorAll('main'), node => node.scrollTop)))).toBe(0);
    });

    test('agency letters with the module off say who turns it on and where', async ({ page }) => {
      await fixture(page);
      await page.goto('/app/agency-notices');
      await page.waitForLoadState('networkidle');
      await shot(page, '7-agency-letters-off', width);
      if (!after) return;
      await expect(page.getByText(/How this client runs/).first()).toBeVisible();
      await expect(page.getByRole('link', { name: /(Turn it on|See Modules) for First client/ })).toBeVisible();
      await expect(page.getByRole('button', { name: /Log Agency Notice/ })).toHaveCount(0);
    });
  });
}
