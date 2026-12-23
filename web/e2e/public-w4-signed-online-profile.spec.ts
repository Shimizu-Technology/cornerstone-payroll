import { expect, test, type Page } from '@playwright/test';

// A worker's profile after Cornerstone applies a W-4 they signed through an emailed link (Dec 23 walkthrough QA):
// the onboarding task, the W-4 summary and its print sheet say "signed online" with the payroll it starts on, and
// the Documents and Activity tabs list the signed form and its events. Every call is mocked with fictional people.
// Set CAPTURE_EVIDENCE=1 to write docs/evidence/forms-tracker-polish-20261223/.
const EVIDENCE_DIR = '../docs/evidence/forms-tracker-polish-20261223';
const companyId = 1;
const employeeId = 2;
const CHANNEL = 'Signed online through an emailed link';

const election = {
  id: 301, effective_on: '2026-12-23', in_effect_for_pay_date: true, used_by_payroll: false, status_for_pay_date: 'active',
  filing_status: 'married', w4_form_version: 2026, w4_signed_on: '2026-12-23', received_on: '2026-12-23',
  receipt_method: 'employee_esign', signed_by_label: 'Employee (electronic)', w4_step2_multiple_jobs: false,
  w4_dependent_credit: 0, w4_step4a_other_income: 0, w4_step4b_deductions: 0, additional_withholding: 0, allowances: 0,
  withholding_exempt: false, exempt_tax_year: null, nonresident_alien: false,
  source: 'employee_esigned', source_label: 'Employee e-signed', signing_channel: CHANNEL, first_pay_date: '2027-01-05',
  w4_source_reference: null, reason: 'Apply received Form W-4', created_at: '2026-12-23T01:00:00Z', entered_by_name: 'Dana Staff',
  approved_by_name: 'Dana Staff', approved_at: '2026-12-23T01:00:00Z', approval_status: 'employee_esigned',
  approval_status_label: 'E-signed and applied by Cornerstone',
  exempt_claim: { claimed: false, exempt_year: null, renewal_year: null, renewal_due_on: null, renewal_status: 'none', notice: null },
  completeness_hints: [],
};

const summary = {
  applicable: true, audience: 'staff', as_of_pay_date: '2026-12-23', guam_today: '2026-12-23', default_pay_date: '2026-12-23',
  default_pay_date_source: 'today', default_pay_date_label: 'Today', signed_form_uploads_enabled: false,
  company: { id: companyId, name: 'Harbor Finch Synthetic Co' },
  employee: { id: employeeId, full_name: 'Jordan Synthetic', status: 'active', employment_type: 'hourly', hire_date: '2026-12-01',
    department_name: 'Operations', ssn_last_four: '0001', ssn_masked: '***-**-0001' },
  effective_election: election, upcoming_election: null, elections: [election],
  payroll_usage: { has_payroll_item: false, pay_period_id: null, pay_period_status: null, payroll_item_id: null, used_election_id: null,
    current_history_election_id: 301, differs_from_current_history: false, summary_label: null, warning: null },
  exempt_renewal: { flagged: false, possible_exempt: false, election_id: null, exempt_year: null, renewal_year: null,
    renewal_due_on: null, status: 'none', paper_only: false, notice: null },
  completeness_hints: [], linked_documents: [], withholding_requirement: null,
};

const employeePayload = {
  id: employeeId, company_id: companyId, first_name: 'Jordan', last_name: 'Synthetic', employment_type: 'hourly', pay_rate: 22,
  pay_frequency: 'biweekly', filing_status: 'married', allowances: 0, additional_withholding: 0, w4_dependent_credit: 0,
  w4_step2_multiple_jobs: false, w4_step4a_other_income: 0, w4_step4b_deductions: 0, w4_form_version: 2026,
  w4_effective_on: '2026-12-23', w4_signed_on: '2026-12-23', retirement_rate: 0, roth_retirement_rate: 0, status: 'active',
  ssn_last_four: '0001', hire_date: '2026-12-01', department: { id: 3, name: 'Operations' }, payment_delivery_method: 'paper_check',
  created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-23T00:00:00Z',
};

const hrTasks = {
  turned_off_at: null,
  tasks: [{
    id: 5, label: 'Complete your W-4', task_key: 'complete_your_w4', lifecycle_kind: 'onboarding', owner_party: 'employee',
    status: 'done', completed_on: '2026-12-23', writable: false, lock_version: 1, activation_ended_on: null,
    due_on: '2026-01-20', due_basis: 'Before first payday', completed_via: CHANNEL, completed_signed_on: '2026-12-23',
  }],
};

const signedForms = { data: [{
  form: 'w4', review_id: 41, status: 'applied', channel: CHANNEL, signed_at: '2026-12-22T23:10:00Z',
  applied_at: '2026-12-23T01:00:00Z', effective_on: '2026-12-23', pdf: true,
}] };

function activity(id: number, action: string, display: string, at: string) {
  return { id, action, display_action: display, display_subject: 'Jordan Synthetic', summary: display, detail_lines: [],
    event_category: 'compliance', record_type: 'EmployeeW4Election', record_id: 301, subject_name: null, user_id: 22,
    actor_type: 'user', actor_id: 22, actor_name: 'Dana Staff', actor_role: 'org_admin', metadata: {}, created_at: at };
}

async function mockApi(page: Page, role: 'staff' | 'client' = 'staff') {
  const isClient = role === 'client';
  await page.route('**/api/v1/**', async (route) => {
    const url = new URL(route.request().url());
    const path = url.pathname;
    let body: unknown = { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } };
    if (path.endsWith('/auth/me')) {
      const capabilities = ['staff_workspace', 'payroll_operations', 'manage_client_configuration', 'view_audit_history'];
      body = isClient
        ? { user: { id: 41, name: 'Pat Manager', role: 'client', client_access_level: 'manager', organization_id: 1,
          company_id: companyId, assigned_company_ids: [companyId], capabilities: [], company_capabilities: { [companyId]: [] } },
          roles: { staff: false, client: true, employee_links_count: 0 } }
        : { user: { id: 22, name: 'Dana Staff', role: 'org_admin', client_access_level: null, organization_id: 1,
          company_id: companyId, assigned_company_ids: [companyId], capabilities, company_capabilities: { [companyId]: capabilities } },
          roles: { staff: true, client: false, employee_links_count: 0 } };
    } else if (path.endsWith('/companies')) {
      body = { companies: [{ id: companyId, organization_id: 1, name: 'Harbor Finch Synthetic Co', pay_frequency: 'biweekly', active: true,
        active_employees: 1, total_employees: 1, historical_payroll_enabled: false, payroll_environment: 'live', w4_summary_enabled: true,
        workspace_can_write: true }], current_company_id: companyId, can_switch_company: false, can_manage_clients: false };
    } else if (path.endsWith(`/employees/${employeeId}/w4_summary`)) {
      const clientElection = { ...election, w4_source_reference: undefined, reason: undefined,
        entered_by_name: 'Cornerstone', approved_by_name: 'Cornerstone' };
      body = { data: isClient
        ? { ...summary, audience: 'client', effective_election: clientElection, elections: [clientElection] }
        : summary };
    } else if (path.endsWith(`/employees/${employeeId}/hr_tasks`)) {
      body = hrTasks;
    } else if (path.endsWith(`/employees/${employeeId}/signed_forms`)) {
      body = signedForms;
    } else if (path.endsWith(`/record_activities/employees/${employeeId}`)) {
      body = { creator: null, data: [
        activity(3, 'employee_w4#applied', 'Dana Staff applied a Form W-4 for Jordan Synthetic', '2026-12-23T01:00:00Z'),
        { ...activity(2, 'employee_w4#signed', 'Jordan Synthetic signed a Form W-4', '2026-12-22T23:10:00Z'),
          actor_name: 'Jordan Synthetic', actor_type: 'employee', user_id: null, record_type: 'EmployeeW4Signature' },
        activity(1, 'onboarding_forms#w4_invite_sent', 'Dana Staff sent a W-4 invite to Jordan Synthetic', '2026-12-22T22:00:00Z'),
      ], meta: { current_page: 1, per_page: 25, total_count: 3, total_pages: 1 } };
    } else if (path.endsWith(`/employees/${employeeId}`)) {
      body = { data: employeePayload };
    } else if (path.endsWith('/employee_pay_history')) {
      body = { report: { history: [], summary: {} } };
    } else if (path.endsWith('/employee_app')) {
      body = { data: { enabled: false, status: 'not_invited' } };
    } else if (path.includes('/pay_stubs/employee/')) {
      body = { pay_stubs: [] };
    } else if (path.endsWith('/readiness_override')) {
      body = { data: null };
    }
    await route.fulfill({ json: body });
  });
}

async function capture(page: Page, name: string, width: number, target?: ReturnType<Page['locator']>) {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.waitForTimeout(400);
  const path = `${EVIDENCE_DIR}/${width}-${name}.png`;
  if (target) await target.screenshot({ path });
  else await page.screenshot({ path });
}

for (const width of [390, 1280]) {
  test(`staff see an online-signed W-4 as signed online across the profile at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 900 });
    await mockApi(page);

    await page.goto(`/companies/${companyId}/employees/${employeeId}/pay-setup`);
    const task = page.getByRole('listitem').filter({ hasText: 'Complete your W-4' });
    await expect(task.getByText(`${CHANNEL} · Signed Dec 23, 2026`)).toBeVisible();
    await expect(task).not.toContainText('on paper');
    await expect(task).not.toContainText('Due Jan 20, 2026');
    await task.scrollIntoViewIfNeeded();
    await capture(page, 'onboarding-w4-task', width, task);

    await expect(page.getByRole('heading', { name: 'W-4 summary', exact: true })).toBeVisible();
    await expect(page.getByText(/Effective Dec 23, 2026 · first payroll Jan 5, 2027/)).toBeVisible();
    await page.getByRole('button', { name: 'Print W-4 summary' }).click();
    const dialog = page.getByRole('dialog');
    await expect(dialog.getByText('Form W-4 Summary · Signed online · Read-only')).toBeVisible();
    await expect(dialog).not.toContainText('Paper Form W-4');
    await expect(dialog.getByText(CHANNEL)).toBeVisible();
    await expect(dialog).not.toContainText('signed paper Form W-4');
    // The sheet's header names how it came in: capture from the top.
    await dialog.evaluate((element) => { element.scrollTop = 0; });
    await capture(page, 'w4-print-summary', width);
    await dialog.getByRole('button', { name: 'Close' }).click();

    await page.goto(`/companies/${companyId}/employees/${employeeId}/documents`);
    const signed = page.getByTestId('signed-form-row');
    await expect(signed).toHaveCount(1);
    await expect(signed.getByText('Applied', { exact: true })).toBeVisible();
    await expect(signed.getByRole('button', { name: 'View signed Form W-4 PDF' })).toBeVisible();
    await capture(page, 'documents-signed-forms', width);

    await page.goto(`/companies/${companyId}/employees/${employeeId}/activity`);
    await expect(page.getByText('Dana Staff applied a Form W-4 for Jordan Synthetic')).toBeVisible();
    await expect(page.getByText('Jordan Synthetic signed a Form W-4')).toBeVisible();
    await capture(page, 'activity-w4-events', width);
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
  });
}

// A client manager sees three metadata tiles (Entered by, Approval, How it came in) for an online-signed W-4:
// the grid gives them three columns on a wide screen, so none is left alone on a second row.
test('a client manager sees the online-signed W-4 details in one row at 1280px', async ({ page }) => {
  await page.setViewportSize({ width: 1280, height: 900 });
  await mockApi(page, 'client');

  await page.goto(`/companies/${companyId}/employees/${employeeId}/overview`);
  await expect(page.getByRole('heading', { name: 'W-4 summary', exact: true })).toBeVisible();
  const grid = page.locator('dl').filter({ hasText: 'How it came in' });
  await expect(grid.getByText(CHANNEL)).toBeVisible();
  await expect(page.getByText('Paper source reference')).toHaveCount(0);
  const tops = await grid.locator('dt').evaluateAll((items) => items.map((item) => Math.round(item.getBoundingClientRect().top)));
  expect(tops).toHaveLength(3);
  expect(new Set(tops).size).toBe(1);
  await grid.scrollIntoViewIfNeeded();
  if (process.env.CAPTURE_EVIDENCE === '1') {
    await page.waitForTimeout(400);
    await page.screenshot({ path: '../docs/evidence/review-nits-1540-1541/1280-client-manager-w4-signed-online.png' });
  }
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(1280);
});
