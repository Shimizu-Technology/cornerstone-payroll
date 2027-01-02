import { expect, test, type Page, type Route } from '@playwright/test';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// p2.105: the firm pages people need around year-end. At phone and computer widths each one shows its
// next step, fits the screen and keeps its actions in view. Everyone and every amount is made up.
//
// FIRM_PAGES_EVIDENCE=<folder> writes pictures there; FIRM_PAGES_PHASE=before skips the checks (old code).
const evidenceDir = process.env.FIRM_PAGES_EVIDENCE;
const before = process.env.FIRM_PAGES_PHASE === 'before';
const NOW = new Date('2027-01-02T02:00:00Z'); // Jan 2, noon in Guam.
const CLIENT = { id: 1, name: 'Harbor Finch Kitchen', active: true, pay_frequency: 'biweekly', active_employees: 4, total_employees: 6, payroll_environment: 'live',
  organization_id: 1, organization_name: 'Example Firm', form_941x_workspace_available: true, client_capabilities: ['manage_client_configuration', 'manage_employee_status'] };

type Bodies = Record<string, unknown>;
type Answer = (route: Route) => Promise<void>;
/** before: what to do on the page before its picture. */
type Screen = { name: string; path: string; bodies: Bodies; before?: (page: Page) => Promise<void>; check: (page: Page, width: number) => Promise<void> };

const BOOKS: Bodies = { '/admin/finance_books': { effective_finance_book_id: 1, finance_books: [{ id: 1, organization_id: 1, company_id: null, name: 'Example Firm',
  legal_name: 'Example Firm', kind: 'organization', is_default: true, active: true }] } };
const vendor = (id: number, name: string) => ({ id, organization_id: 1, name, active: true });
const expense = (id: number, vendorId: number, name: string, extra: Record<string, unknown> = {}) => ({ id, organization_id: 1, expense_vendor_id: vendorId, vendor_name: name,
  category: 'Software', entry_kind: 'bill', description: 'Monthly plan', expense_on: '2026-12-10', due_on: '2027-01-10', currency: 'USD', total_amount: '200.00', amount_paid: '0.00',
  balance_due: '200.00', payment_status: 'open', artifact_count: 0, ...extra });
const PEOPLE = Array.from({ length: 6 }, (_, index) => ({ id: index + 11, name: `Sample Person ${index + 1}`, email: `sample.person.${index + 1}@example.test`,
  role: index < 2 ? 'org_admin' : index < 4 ? 'accountant' : 'client', client_access_level: index < 4 ? null : 'manager', active: true, last_active_at: '2026-12-28T05:00:00Z',
  assigned_company_ids: index < 2 ? [] : [1], assigned_companies: index < 2 ? [] : [{ id: 1, name: CLIENT.name }], created_at: '2026-01-01', updated_at: '2026-01-01' }));
const limits = (year: number) => ({ id: year, tax_year: year, elective_deferral_limit: 24500, catch_up_limit: 8000, enhanced_catch_up_limit: 11250, roth_catch_up_wage_threshold: 150000,
  annual_additions_limit: 72000, compensation_limit: 360000, source_name: `IRS ${year} announcement`, source_url: 'https://www.irs.gov/newsroom' });
const LETTERS = { data: [{ id: 102, company_id: 1, company_name: CLIENT.name, is_demo: false, module_enabled: true, agency: 'guam_drt', agency_label: 'Guam DRT', notice_code: 'DRT-W1',
  title: 'Question about a W-1 payment', tax_year: 2026, quarter: 3, notice_date: '2026-12-20', received_on: '2026-12-22', response_due_on: '2027-01-07', overdue: false, due_soon: true,
  eastern_time_cutoff_warning: false, eastern_time_cutoff_message: null, routing_warning: false, routing_warning_message: null, status: 'open', disposition: null, assigned_to_id: null,
  assigned_to_name: null, linked_filing_record_id: null, linked_w2c_batch_id: null, linked_form_941x_id: null, active_document_count: 1, proof_document_count: 1, lock_version: 0 }],
summary: { overdue_count: 0, due_soon_count: 1, open_count: 1, demo_open_count: 0 }, meta: { total_count: 1, page: 1, per_page: 50, total_pages: 1, as_of_chst: '2027-01-02',
  timezone: 'Pacific/Guam', eligible_companies: [{ id: 1, name: CLIENT.name, is_demo: false }], filter_companies: [{ id: 1, name: CLIENT.name, is_demo: false, module_enabled: true }], filter_assignees: [] } };

const SCHEDULE = { id: 11, effective_on: '2026-01-01', frequency: 'biweekly', period_rule: 'biweekly', period_start_weekday: 0, period_anchor_date: '2026-01-04',
  pay_date_rule: 'days_after_period_end', pay_date_offset_days: 6, payroll_cutoff_days_before: 7, time_tracking_cutoff_rule: 'before_pay_date', time_tracking_cutoff_days: 5,
  payroll_cutoff_at_minutes: 1020, timezone: 'Pacific/Guam', source: 'operator_confirmed', confirmation_status: 'confirmed', notes: 'The owner, by phone' };
const WORKWEEK = { id: 12, effective_on: '2026-01-01', starts_on_weekday: 0, starts_at_minutes: 0, timezone: 'Pacific/Guam', source: 'operator_confirmed', confirmation_status: 'confirmed', notes: 'The owner, by phone' };
const RULE = { rule: 'keep_in_calendar_year', rule_label: 'Previous business day', calendar: 'fed_and_guam' };
const yearEndFile = (key: string, title: string, more: Record<string, unknown> = {}) => ({ key, title, description: 'For the agencies’ own sites.', detail: '4 people.', format: 'txt',
  contains_full_ssn: true, draft: false, available: true, unavailable_reason: null, download: { path: `/admin/reports/${key}`, params: { year: 2026 } }, ...more });

const inView = (page: Page, name: string | RegExp, role: 'button' | 'link' = 'button') => expect(page.getByRole(role, { name }).filter({ visible: true }).first()).toBeInViewport({ ratio: 1 });

const SCREENS: Screen[] = [
  { name: 'finances', path: '/tools/finance', bodies: { ...BOOKS, '/admin/finance_overview': { finance_book_id: 1, as_of: '2027-01-02', currencies: [] } }, check: async (page) => {
    await inView(page, 'New invoice', 'link');
    for (const label of ['Owed to you', 'You owe']) await expect(page.getByText(label, { exact: true })).toBeInViewport();
    await expect(page.getByText('$0.00')).toHaveCount(4);
    await expect(page.getByRole('link', { name: 'Add a bill' })).toBeVisible();
  } },
  { name: 'bills-empty', path: '/tools/expenses', bodies: { ...BOOKS, '/admin/expense_vendors': { expense_vendors: [] }, '/admin/expenses': { expenses: [],
    meta: { page: 1, per_page: 50, total_count: 0 }, summary: { currencies: [], overdue_count: 0 } } }, check: async (page) => {
    await inView(page, 'Bill or purchase');
    await expect(page.getByRole('heading', { name: 'No bills or purchases yet' })).toBeInViewport();
    await page.getByRole('button', { name: 'Add a bill' }).click();
    await expect(page.getByRole('region', { name: 'Add expense' })).toBeVisible();
  } },
  { name: 'bills', path: '/tools/expenses', bodies: { ...BOOKS, '/admin/expense_vendors': { expense_vendors: [vendor(1, 'Sample Software Co'), vendor(2, 'Example Office Supply')] }, '/admin/expenses': {
    expenses: [expense(1, 1, 'Sample Software Co'), expense(2, 2, 'Example Office Supply', { category: 'Supplies', payment_status: 'paid', amount_paid: '100.00', total_amount: '100.00', balance_due: '0.00' })],
    meta: { page: 1, per_page: 50, total_count: 2 }, summary: { currencies: [{ currency: 'USD', total_amount: '300.00', amount_paid: '100.00', balance_due: '200.00' }], overdue_count: 0 } } }, check: async (page) => {
    await expect(page.getByRole('button', { name: /Open Sample Software Co/ })).toContainText('Owe $200.00');
    await page.getByRole('button', { name: 'More for bills and purchases' }).click();
    await expect(page.getByRole('menuitem', { name: 'Download this list' })).toBeVisible();
    await page.keyboard.press('Escape');
  } },
  { name: 'fix-a-filed-941', path: '/app/form-941x', bodies: { '/admin/form_941x_corrections': { data: [], meta: { switch_on: true, can_write: true, can_record_disposition: true, can_mark_ready: true,
    as_of_chst: '2027-01-02', guam_w1_guidance: 'Guam employers skip Form 941-X Lines 6-7.', line_definitions: [], original_filing_records: [], w2c_batches: [], depositor_schedules_by_year: {} } } }, check: async (page) => {
    await expect(page.getByRole('heading', { name: 'No corrections for this client yet' })).toBeVisible();
    await expect(page.getByRole('button', { name: 'Start a correction' })).toHaveCount(1);
    await inView(page, 'Start a correction');
  } },
  { name: 'tax-agency-letters', path: '/app/agency-notices', bodies: { '/admin/agency_notices': LETTERS }, check: async (page, width) => {
    await inView(page, 'Log a letter');
    await expect(page.getByRole('button', { name: 'Question about a W-1 payment' })).toBeInViewport();
    if (width === 390) {
      await expect(page.getByLabel('Status')).toBeHidden();
      await page.getByRole('button', { name: 'Filters' }).click();
    }
    await expect(page.getByLabel('Status')).toHaveValue('active');
  } },
  { name: 'tax-rates', path: '/settings/tax-config', bodies: { '/admin/annual_retirement_limits': { data: [limits(2026)], can_manage: true } }, check: async (page) => {
    // No 2027 limits yet, and 2027 is the year in use: say so before last year's numbers.
    await expect(page.getByText('The 2027 limits haven’t been added.')).toBeInViewport();
    await expect(page.getByText('2026 limits', { exact: true })).toBeVisible();
  } },
  { name: 'users', path: '/settings/users', bodies: { '/admin/users': { data: PEOPLE } }, check: async (page) => {
    await inView(page, 'Invite user');
    await page.getByRole('searchbox', { name: 'Find a person' }).fill('person 5');
    await expect(page.getByRole('button', { name: 'Edit' }).filter({ visible: true })).toHaveCount(1);
    await page.getByRole('button', { name: 'Edit' }).filter({ visible: true }).click();
    await expect(page.getByRole('dialog').getByRole('button', { name: /^Save/ })).toBeInViewport({ ratio: 1 });
  } },
  { name: 'pay-schedule-days-refused', path: '/pay-schedule-settings', bodies: {
    '/admin/pay_schedule_settings': { pay_schedule_settings: { pay_schedule: SCHEDULE, workweek: WORKWEEK, payday_rule: RULE, payday_rule_at_effective_on: RULE, operating_profile_lock_version: 1 } },
    '/admin/pay_schedule_settings/payday_preview': (route: Route) => route.fulfill({ status: 422, json: { error: 'Enter a whole number of days from 0 to 31.', field: 'pay_date_offset_days' } }),
  }, before: async (page) => {
    await page.getByRole('button', { name: 'Change schedule or workweek' }).click();
    await page.getByLabel('Effective date').fill('2027-01-17');
    await page.getByLabel('Days after period end').fill('40');
    if (!before) await expect(page.getByLabel('Days after period end')).toHaveAttribute('aria-invalid', 'true');
    await page.getByLabel('Days after period end').evaluate((element) => element.scrollIntoView({ block: 'center' }));
  }, check: async (page) => {
    // Beside its box and said once; the preview points back to it.
    await expect(page.getByText('Enter a whole number of days from 0 to 31.')).toHaveCount(1);
    await expect(page.getByText('Enter a whole number of days from 0 to 31.')).toBeInViewport();
    await expect(page.getByText('Fix the box marked in red above to see the new paydays.')).toBeVisible();
  } },
  { name: 'year-end-one-file-waiting', path: '/companies/1/year-end?year=2026', bodies: { '/admin/year_end/checklist': { data: {
    company: { id: 1, name: CLIENT.name, active: true, test_workspace: false }, tax_year: 2026, status: 'ready', issue_count: 0, next_step: null, files_w2: true, files_1099: true,
    permissions: { can_record_decision: true, can_mark_ready: true, can_acknowledge: true },
    steps: [{ key: 'print_and_file', number: 9, title: 'Print and file', status: 'available', summary: 'The 2026 forms are ready.', issues: [], data: { final: true, documents: [
      yearEndFile('w2_efile', 'W-2 e-file (SSA and GuamTax)'),
      yearEndFile('form_1099_pub1220', '1099 e-file for GuamTax', { available: false, missing_transmitter_code: true }) ] } }] } } }, check: async (page) => {
    await expect(page.getByText('You can file the W-2s now. The 1099 file still needs: Guam e-file code (TCC).')).toBeInViewport();
    await inView(page, 'Print and file', 'link');
    await expect(page.getByRole('link', { name: 'Add e-file details' }).first()).toBeVisible();
    await page.getByRole('link', { name: 'Print and file', exact: true }).click();
    await expect(page.getByRole('heading', { name: 'Step 9: Print and file' })).toBeInViewport();
    await expect(page.getByRole('button', { name: 'Download W-2 e-file' })).toBeEnabled();
  } },
  { name: 'daily-tasks', path: '/tax/daily-tasks?date=2026-12-09', bodies: {}, check: async (page, width) => {
    if (width < 1280) return;
    const table = page.getByRole('table', { name: 'Daily tasks' });
    await expect(table.getByRole('columnheader', { name: 'Status' })).toBeInViewport({ ratio: 1 });
    // Nothing is cut off: the table fits its box at 1280.
    expect(await table.evaluate((element) => element.parentElement!.scrollWidth - element.parentElement!.clientWidth)).toBeLessThanOrEqual(0);
  } },
];

async function picture(page: Page, name: string, width: number): Promise<void> {
  if (!evidenceDir) return;
  await page.evaluate(() => document.fonts.ready);
  await page.screenshot({ path: `${evidenceDir}/${before ? 'before' : 'after'}-${width}-${name}.png`, animations: 'disabled' });
}

test.use({ timezoneId: 'Pacific/Guam', colorScheme: 'light' });

for (const viewport of [{ width: 390, height: 844 }, { width: 1280, height: 800 }]) {
  for (const screen of SCREENS) {
    test(`${screen.name} shows its next step and fits ${viewport.width}px`, async ({ page }) => {
      await page.setViewportSize(viewport);
      await page.clock.setFixedTime(NOW);
      await mockPhoneLayoutApi(page);
      const bodies: Bodies = { '/companies': { companies: [CLIENT], current_company_id: 1, can_switch_company: false, can_manage_clients: true, billing_company_ids: [1] }, ...screen.bodies };
      await page.route('**/api/v1/**', (route: Route) => {
        const path = new URL(route.request().url()).pathname.replace(/^.*\/api\/v1/, '');
        const body = bodies[path];
        if (typeof body === 'function') return (body as Answer)(route);
        return path in bodies ? route.fulfill({ json: body }) : route.fallback();
      });
      await page.goto(screen.path);
      await expect(page.getByRole('heading', { level: 1 }).first()).toBeVisible();
      await page.waitForLoadState('networkidle');
      await screen.before?.(page);
      await picture(page, screen.name, viewport.width);
      if (before) return;
      expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
      await screen.check(page, viewport.width);
      expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
    });
  }
}
