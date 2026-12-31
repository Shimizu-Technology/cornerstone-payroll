import { expect, test, type Locator, type Page, type Route } from '@playwright/test';

// Extra hours for someone with no saved job or a job that is gone, hours on a New
// hire row, who has a loan taken out of pay, what answering No takes back in an
// update, and the new-hire form's hire date and W-4 dates, in a real
// browser against made-up records. With EXTRA_HOURS_SCREENSHOTS=<folder>, each
// step also saves a picture there.
const screenshotDir = process.env.EXTRA_HOURS_SCREENSHOTS;

// A small part is pictured alone; with { view: true }, the screen as it shows with that part in the middle.
async function picture(page: Page, target: Locator, name: string, { view = false } = {}): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBeLessThanOrEqual(1);
  if (!screenshotDir) return;
  const path = `${screenshotDir}/${name}-${page.viewportSize()?.width ?? 0}.png`;
  if (!view) return void await target.screenshot({ path, animations: 'disabled' });
  await target.evaluate((element) => element.scrollIntoView({ block: 'center' }));
  await page.waitForTimeout(200);
  await page.screenshot({ path, animations: 'disabled' });
}

function json(route: Route, body: unknown, status = 200): Promise<void> {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

const company = {
  id: 97, organization_id: 4, organization_name: 'Cornerstone', name: 'Harbor Finch Kitchen', active: true,
  active_employees: 3, total_employees: 3, pay_frequency: 'biweekly', payroll_intake_source_types: ['mosa_revel'],
  portal_payroll_files_enabled: true, historical_payroll_enabled: false, client_capabilities: [], client_management: true,
  payroll_environment: 'live', test_workspace: false, practice_portal: false, workspace_can_write: true, workspace_write_permissions: null,
};

const period = {
  ref: '9', id: 9, start_date: '2026-11-30', end_date: '2026-12-13', label: 'Nov 30 – Dec 13, 2026', pay_date: '2026-12-18',
  status: 'waiting_for_files', status_label: 'Waiting for files', open_for_files: true, opens_on: '2026-12-13', accepts_files: true,
  current_revision: null, last_submitted_at: null, status_changed_at: null, schedule_note: '', thread_id: null,
  allowed_actions: ['submit', 'message'], submissions: [], drafts: [], history: [], standing_changes: [],
};

const people = [
  { id: 11, first_name: 'Ken', last_name: 'Sample', employment_type: 'hourly', pay_rate: '18.13', regular_extra_hours_rate: '18.13', wage_rates: [], status: 'active' },
  { id: 12, first_name: 'Mara', last_name: 'Example', employment_type: 'hourly', pay_rate: '16.0', wage_rates: [{ id: 31, label: 'Prep', rate: '16.0' }], status: 'active' },
  { id: 13, first_name: 'Robin', last_name: 'Example', employment_type: 'hourly', pay_rate: '10.125', wage_rates: [], status: 'active' },
];

const loans = [
  { employee_id: 14, employee_name: 'Rosa Delgado-Sample', amount: '50.00', schedule: 'every_payday', left: '350.00' },
  { employee_id: 15, employee_name: 'Noel Example', amount: '25.00', schedule: 'second_payday_of_month', left: '75.00' },
];

async function mockClient(page: Page): Promise<void> {
  await page.route('**/api/v1/auth/me', route => json(route, { user: {
    id: 41, email: 'manager@harborfinch.example', name: 'Client Manager', role: 'client', client_access_level: 'manager',
    organization_id: 4, organization_name: 'Cornerstone', company_id: 97, company_name: company.name,
    home_company_id: 97, assigned_company_ids: [97],
  } }));
  await page.route('**/api/v1/companies', route => json(route, {
    companies: [company], can_manage_clients: false, can_view_client_management: false,
    can_switch_company: false, billing_company_ids: [], current_company_id: 97,
  }));
  await page.route('**/api/v1/client/employees**', route => json(route, { data: people, meta: { current_page: 1, total_pages: 1, total_count: people.length, per_page: 100 } }));
  await page.route('**/api/v1/client/employee_loans', route => json(route, { data: loans }));
  await page.route('**/api/v1/client/payroll_submission_periods/9', route => json(route, { data: period }));
  await page.route('**/api/v1/client/dashboard_summary**', route => json(route, { data: {
    enabled: true, can_act: true, pending_changes: 0, attention_items: [], accepts_files: true, next_action: { kind: 'none' },
  } }));
}

async function mockStaff(page: Page): Promise<void> {
  await page.route('**/api/v1/**', async (route) => {
    const path = new URL(route.request().url()).pathname;
    let body: unknown = { data: [], meta: { total_pages: 1, current_page: 1, total_count: 0 } };
    if (path.endsWith('/auth/me')) body = { user: { id: 1, email: 'staff@example.test', name: 'Synthetic Admin', role: 'org_admin', company_id: 1, organization_id: 1, assigned_company_ids: [1], capabilities: ['manage_client_configuration', 'manage_organization'] } };
    else if (path.endsWith('/companies')) body = { companies: [{ id: 1, name: 'Synthetic Grill Co', active: true, payroll_environment: 'live', pay_frequency: 'biweekly', client_capabilities: ['manage_client_configuration', 'manage_employee_status'] }], can_manage_clients: true, can_switch_company: false, current_company_id: 1 };
    else if (path.endsWith('/employee_intake_settings')) body = { data: { enabled: false, can_manage: true } };
    else if (path.endsWith('/admin/payroll_fields')) body = { payroll_fields: [] };
    else if (path.endsWith('/payroll_fields')) body = { employee_payroll_fields: [] };
    await route.fulfill({ contentType: 'application/json', body: JSON.stringify(body) });
  });
}

for (const size of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  test.describe(`at ${size.width} wide`, () => {
    test.beforeEach(async ({ page }) => { await page.setViewportSize(size); });

    test('Add a change: someone with no saved job, hours on a new hire, and who has a loan', async ({ page }) => {
      await mockClient(page);
      await page.goto('/payroll-files/9');
      await expect(page.getByRole('heading', { name: 'Send this payday’s files' })).toBeVisible();
      await page.getByLabel('Yes, add what changed').check();

      // A fractional-cent rate is missing from the choices. A whole-cent rate is offered as saved.
      await page.getByRole('combobox', { name: 'Add a change' }).selectOption('extra_hours');
      await page.getByRole('button', { name: 'Add change' }).click();
      const employee = page.getByRole('combobox', { name: 'Employee', exact: true }).first();
      await employee.selectOption({ label: 'Robin Example' });
      const job = page.getByRole('combobox', { name: 'Which job (and pay rate)' }).first();
      await expect(job.locator('option')).toHaveText(['Choose a job']);
      await expect(page.getByText(/Robin Example has no saved job.*write the hours in “Notes for Cornerstone”/)).toBeVisible();
      await employee.selectOption({ label: 'Ken Sample' });
      await expect(job.locator('option')).toHaveText(['Choose a pay rate', 'Regular pay rate · $18.13/hr']);
      await employee.focus();
      await page.keyboard.press('Tab');
      await expect(job).toBeFocused();
      await job.selectOption('regular');
      await expect(job).toHaveValue('regular');
      await picture(page, job, 'extra-hours-regular-rate', { view: true });

      // Mara's saved job is offered with its rate, by keyboard.
      await page.getByRole('combobox', { name: 'Employee', exact: true }).first().selectOption({ label: 'Mara Example' });
      await expect(job.locator('option')).toHaveText(['Choose a job', 'Prep · $16.00/hr']);
      await job.focus();
      await job.selectOption('31');
      await expect(job).toHaveValue('31');

      // Someone added today goes on a New hire row with this payday's hours.
      await page.getByRole('combobox', { name: 'Add a change' }).selectOption('new_hire');
      await page.getByRole('button', { name: 'Add change' }).click();
      await page.getByLabel('Name').last().fill('Paul Sample');
      await page.getByLabel('Starting wage ($)').last().fill('15');
      await page.getByLabel('Hours worked this payday (optional)').fill('12.5');
      await expect(page.getByText('Cornerstone adds these to payroll once they approve the new hire.')).toBeVisible();
      await picture(page, page.getByLabel('Hours worked this payday (optional)'), 'new-hire-hours', { view: true });

      // Who has a loan: a closed section that opens by keyboard.
      const summary = page.getByText('Loans taken out of pay (2)');
      await summary.focus();
      await page.keyboard.press('Enter');
      const list = page.getByRole('list', { name: 'Loans taken out of pay' });
      await expect(list.getByRole('listitem')).toHaveText([
        /Rosa Delgado-Sample\s*\$50\.00 every payday · \$350\.00 left/,
        /Noel Example\s*\$25\.00 on the second payday of the month · \$75\.00 left/,
      ]);
      await picture(page, list, 'loans-taken-out', { view: true });
    });

    test('Send an update: a saved job that is gone, and what answering No takes back', async ({ page }) => {
      // Last time Mara's hours went on her Cook job, which is gone now; she still has Prep.
      const sent = {
        id: 1, revision: 1, current: true, superseded: false, submitted_at: '2026-12-14T02:00:00Z', submitted_by_name: 'Client Manager',
        acknowledged_at: null, acknowledged_by_name: null, no_changes: false, notes: null, changes_link_url: null, workbook_choice: 'none',
        changes: [
          { kind: 'extra_hours', label: 'Hours not in your files', employee_id: 12, employee_name: 'Mara Example', employee_wage_rate_id: 30, wage_rate_label: 'Cook', wage_rate: '17.0', hours: '4', regular_hours: '4', overtime_hours: '0', hours_mode: 'split' },
          { kind: 'paid_leave', label: 'Vacation or other paid time off', employee_id: 11, employee_name: 'Ken Sample', hours: '8' },
        ],
        documents: [{ role: 'revel_payroll', file_name: 'revel-dec.pdf', file_size: 10, document: {
          id: 501, title: 'revel-dec.pdf', file_name: 'revel-dec.pdf', content_type: 'application/pdf', file_size: 10, category: 'payroll_source',
          created_at: '2026-12-14T02:00:00Z', visible_to_client: true, shared_by_staff: false, uploaded_by_id: 41, preview_status: 'not_required', preview_available: true, scan_status: 'clean',
        } }],
      };
      await mockClient(page);
      await page.route('**/api/v1/client/payroll_submission_periods/9', route => json(route, { data: {
        ...period, status: 'submitted', status_label: 'Sent to Cornerstone', client_state: 'files_sent', client_payroll_status: 'preparing',
        current_revision: 1, last_submitted_at: sent.submitted_at, submissions: [sent],
      } }));
      await page.goto('/payroll-files/9');
      await page.getByRole('button', { name: 'Send an update' }).click();
      await expect(page.getByRole('heading', { name: 'Send an update' })).toBeVisible();

      const gone = page.getByText('The Cook job is no longer one of Mara Example’s jobs. Choose one of their current jobs, or remove this row and write the hours in “Notes for Cornerstone” below.');
      await expect(gone).toBeVisible();
      const job = page.getByRole('combobox', { name: 'Which job (and pay rate)' });
      await expect(job).toHaveValue('');
      await expect(job.locator('option')).toHaveText(['Choose a job', 'Prep · $16.00/hr']);
      await expect(page.getByText(/reload/i)).toHaveCount(0);
      await picture(page, job, 'extra-hours-job-gone', { view: true });

      // Answering No: before Send, the form lists what it takes back.
      await page.getByLabel('No, nothing else changed').check();
      const takenBack = page.getByRole('list', { name: 'Changes taken back' });
      await expect(page.getByText('You answered No, so these 2 changes you sent last time are taken back:')).toBeVisible();
      await expect(takenBack.getByRole('listitem')).toHaveText([/^Hours not in your files: Mara Example/, /^Vacation or other paid time off: Ken Sample/]);
      // The opening line promises only files, so it can't contradict the list of changes taken back.
      await expect(page.getByText(/anything you don’t change is sent again/i)).toHaveCount(0);
      await picture(page, takenBack, 'no-takes-back', { view: true });
    });

    test('An every-period entry whose job is gone comes off in one press, and typed hours move to the notes', async ({ page }) => {
      await mockClient(page);
      await page.route('**/api/v1/client/payroll_submission_periods/9', route => json(route, { data: {
        ...period, standing_changes: [{ kind: 'extra_hours', standing_change_id: 5, employee_id: 12, employee_name: 'Mara Example', employee_wage_rate_id: 30, wage_rate_label: 'Cook', label: 'Mara Example · Cook', required: true, allow_none: false }],
      } }));
      await page.goto('/payroll-files/9');
      const off = page.getByRole('button', { name: 'Take this entry off: Mara Example · Cook' });
      await expect(off).toBeVisible();
      await page.getByLabel('Regular hours: Mara Example · Cook').fill('4');
      await picture(page, off, 'every-period-job-gone', { view: true });
      expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
      await off.click();
      await expect(off).toHaveCount(0);
      const notes = page.getByLabel('Notes for Cornerstone (optional)');
      await expect(notes).toHaveValue('Mara Example · Cook: 4 regular hours');
      await expect(notes).toBeFocused();
      await picture(page, notes, 'every-period-taken-off', { view: true });
    });

    test('New hire: the hire date year stops at 4 digits, a half-typed date is refused, and the W-4 date is staff’s to set', async ({ page }) => {
      await mockStaff(page);
      await page.goto('/companies/1/employees/new');
      const hireDate = page.locator('[name="hire_date"]');
      await expect(hireDate).toBeVisible();

      // Real typing: skip the month, then day 12 and six year digits.
      await hireDate.focus();
      await page.keyboard.press('ArrowRight');
      await page.keyboard.type('12262026');
      expect(await hireDate.evaluate((input: HTMLInputElement) => input.validity.badInput)).toBe(true);
      // Tab leaves by way of the box's calendar button.
      await page.keyboard.press('Tab');
      await page.keyboard.press('Tab');
      const message = 'This isn’t a full, real date. Enter the month, day and a 4-digit year.';
      await expect(page.getByText(message)).toBeVisible();
      await expect(hireDate).toHaveAttribute('aria-invalid', 'true');
      await picture(page, hireDate.locator('xpath=ancestor::div[2]'), 'hire-date-half-typed');

      // A full date clears it. The W-4 effective date stays blank until staff type it or press Use hire date.
      await hireDate.fill('2026-11-02');
      await expect(page.getByText(message)).toHaveCount(0);
      const effective = page.locator('[name="w4_effective_on"]');
      await expect(effective).toHaveValue('');
      const useHireDate = page.getByRole('button', { name: 'Use hire date (Nov 2, 2026)' });
      await effective.scrollIntoViewIfNeeded();
      await picture(page, effective.locator('xpath=ancestor::div[2]'), 'w4-use-hire-date');
      await useHireDate.click();
      await expect(effective).toHaveValue('2026-11-02');
      await hireDate.fill('2026-11-09');
      await expect(effective).toHaveValue('2026-11-02');
    });
  });
}
