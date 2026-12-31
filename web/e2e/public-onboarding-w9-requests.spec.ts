import { expect, test, type Page } from '@playwright/test';

// Onboarding slice 2: a client manager adds a contractor W-9 first, sees the
// W-9 request on the directory and the contractor's page, Engages, and marks
// a misdirected W-9 as "reached the wrong person". Mocked API, fictional data
// only. Set E2E_SCREENSHOT_DIR to save shots.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const companyId = 98;
const contractorId = 701;

const company = {
  id: companyId, organization_id: 4, organization_name: 'Cornerstone', name: 'Example Client Co', active: true,
  active_employees: 3, total_employees: 3, pay_frequency: 'biweekly', payroll_intake_source_types: [],
  historical_payroll_enabled: false, client_capabilities: [], client_management: false, payroll_environment: 'live',
  test_workspace: false, test_workspace_purpose: null, test_workspace_purpose_label: null, test_workspace_expires_at: null,
  test_workspace_archived_at: null, test_workspace_sealed_at: null, test_workspace_expired: false, test_workspace_read_only: false,
  migration_rehearsal_status: null, migration_source_company_id: null, migration_source_company_name: null,
  migration_source_batch_id: null, migration_rehearsal_completed_at: null, migration_rehearsal_error: null,
  practice_portal: false, workspace_can_write: true, workspace_write_permissions: null,
  w9_digital_enabled: true, client_portal_enabled: true,
};

const clientManager = {
  id: 41, email: 'manager@example.test', name: 'Example Manager', role: 'client', client_access_level: 'manager',
  organization_id: 4, organization_name: 'Cornerstone', company_id: companyId, company_name: company.name,
  home_company_id: companyId, assigned_company_ids: [companyId],
};

const permissions = {
  add_contractor: true, close_intake: true, cancel_request: true, request_w9_first: true, engage: true, quarantine: true,
};

const baseEmployee = {
  company_id: companyId, middle_name: null, department_id: null, department: null, pay_frequency: 'biweekly',
  pay_rate: 0, salary_type: null, filing_status: null, allowances: 0, additional_withholding: 0, retirement_rate: 0,
  roth_retirement_rate: 0, hire_date: null, termination_date: null, address_line1: null, city: null, state: null, zip: null,
  phone: null, wage_rates: [], deductions: [],
};

const worker = {
  ...baseEmployee, id: 702, first_name: 'Morgan', last_name: 'Example', full_name: 'Morgan Example', email: 'morgan@example.test',
  employment_type: 'hourly', status: 'active', pay_rate: 18, hire_date: '2026-01-05',
};

const intake = {
  ...baseEmployee, payment_delivery_method: 'paper_check', created_at: '2026-12-18T20:00:00Z', updated_at: '2026-12-18T20:00:00Z',
  id: contractorId, first_name: 'Riley', last_name: 'Fictional', full_name: 'Riley Fictional',
  email: 'riley.fictional@example.test', employment_type: 'contractor', contractor_type: 'individual', status: 'inactive',
  w9_intake_pending: true, w9_intake_closed_at: null,
};

const openRequest = {
  id: 31, employee_id: contractorId, form_kind: 'w9', channel: 'w9_link', status: 'open', close_reason: null,
  cancel_reason: null, requested_at: '2026-12-18T20:00:00Z', requested_by_id: 41, due_on: '2026-12-23', closed_at: null,
  employee_w9_invite_id: 12,
};

const w9Overview = {
  employee_id: contractorId, w9_on_file: false, recipient_email_default: 'riley.fictional@example.test',
  delivery_blocked: false, delivery_blocked_status: null, delivery_blocked_at: null, paper_uploads_enabled: false,
  can_invite: true, ceremony_gate_blocked: false, can_upload_paper: false, can_download_paper: false,
  paper_retention_notice: '',
  invites: [{
    id: 12, status: 'pending', revoke_reason: null, masked_email: 'r***@example.test', email_binding_confirmed_at: '2026-12-18T20:00:00Z',
    expires_at: '2026-12-25T20:00:00Z', created_at: '2026-12-18T20:00:00Z', completed_at: null, delivery_status: 'delivered',
    delivery_status_at: '2026-12-18T20:01:00Z',
  }],
  submissions: [],
  onboarding: { permissions, w9_intake: { pending: true, closed_at: null, w9_applied: false }, open_request: openRequest, quarantined_at: null },
};

const pendingReview = {
  id: 33, employee_id: 703, employee_name: 'Contractor 03', company_name: company.name, status: 'pending',
  source: 'contractor_esigned', form_revision: '2024-03', received_on: '2026-12-18', tin_type: 'ssn', masked_tin: '***-**-0303',
  backup_withholding_item2_struck: false, applied_for: false, tin_follow_up_due_on: null, follow_up_overdue: false, flags: [],
  created_at: '2026-12-18T01:00:00Z', proposed_name: { first_name: 'Contractor', middle_name: null, last_name: '03', name_suffix: null },
  paper_profile: null, can_review: true, can_apply: true, apply_blocked_reason: null, can_download_agency_copy: false,
  can_quarantine: true, signed_form_upload_id: null, typed_name: 'Contractor 03', signer_title: null, signed_at: '2026-12-18T01:00:00Z',
  auth_method: 'invite_email_otp', verified_at: '2026-12-18T00:55:00Z', payload_sha256: 'x', ceremony_digest: 'y',
  access_events_count: 1, reviewed_by_name: null, reviewed_at: null, applied_at: null, review_reason_code: null,
  review_reason_label: null, review_notes: null, form: null, comparison: [{ label: 'W-9 on file', before: 'No', after: 'Yes' }],
};

async function mockApi(page: Page, digitalW9 = true): Promise<void> {
  await page.route('**/api/v1/**', async (route) => {
    const url = new URL(route.request().url());
    const path = url.pathname;
    const method = route.request().method();
    let body: unknown = { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } };
    if (path.endsWith('/auth/me')) {
      body = { user: clientManager, roles: { staff: false, client: true, employee_links_count: 0 } };
    } else if (path.endsWith('/companies')) {
      body = { companies: [{ ...company, w9_digital_enabled: digitalW9 }], can_manage_clients: false, can_view_client_management: false, can_switch_company: false,
        billing_company_ids: [], current_company_id: companyId };
    } else if (path.endsWith('/client/onboarding_permissions')) {
      body = { data: permissions };
    } else if (path.endsWith('/client/employees') && method === 'GET') {
      const scope = url.searchParams.get('w9_intake');
      const rows = scope === 'only' ? [intake] : scope === 'include' ? [worker, intake] : [worker];
      body = { data: rows, meta: { current_page: 1, total_pages: 1, total_count: rows.length, per_page: 500 } };
    } else if (path.endsWith(`/client/employees/${contractorId}`)) {
      body = { data: intake };
    } else if (path.endsWith(`/client/employees/${contractorId}/w9_intake`)) {
      body = { data: { ...w9Overview.onboarding, open_request: null } };
    } else if (path.endsWith(`/client/employees/${contractorId}/w9`)) {
      body = { data: w9Overview };
    } else if (path.endsWith('/employee_pay_history')) {
      body = { report: { history: [], summary: {} } };
    } else if (path.endsWith('/employee_app')) {
      body = { data: { enabled: false, status: 'not_invited' } };
    } else if (path.includes('/pay_stubs/employee/')) {
      body = { pay_stubs: [] };
    } else if (path.endsWith('/readiness_override')) {
      body = { data: null };
    } else if (path.endsWith('/client/w9_reviews/33')) {
      body = { data: pendingReview };
    } else if (path.endsWith('/client/w9_reviews/33/quarantine')) {
      body = { data: { id: 33, employee_id: 703, status: 'quarantined' } };
    }
    await route.fulfill({ json: body });
  });
}

async function fillEngage(page: Page): Promise<void> {
  await page.getByLabel('Amount per pay period').fill('500');
  await page.getByLabel('Taxpayer ID type').selectOption('ein');
  await page.getByLabel('Taxpayer ID', { exact: true }).fill('00-0000000');
  await page.getByLabel("Why there's no applied W-9").fill('Paper W-9 at the office');
}

async function shot(page: Page, name: string, width: number): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${name}-${width}.png`, fullPage: true });
}

for (const width of [390, 1280]) {
  test(`a client manager runs a W-9-first contractor at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await mockApi(page);

    await page.goto(`/companies/${companyId}/employees`);
    await expect(page.getByRole('button', { name: 'Add contractor (W-9 first)' })).toBeVisible();
    const chips = page.getByRole('group', { name: 'People to show' });
    await expect(chips).toBeVisible();
    await chips.getByRole('button', { name: 'W-9 requested' }).click();
    await expect(page.getByText('Riley Fictional').locator('visible=true').first()).toBeVisible();
    await expect(page.locator('main').getByText('W-9 requested', { exact: true }).locator('visible=true').last()).toBeVisible();
    await shot(page, '01-directory-w9-requested', width);

    await page.getByRole('button', { name: 'Add contractor (W-9 first)' }).click();
    await expect(page.getByRole('dialog', { name: 'Add contractor (W-9 first)' })).toBeVisible();
    await shot(page, '02-add-contractor-dialog', width);
    await page.keyboard.press('Escape');

    await page.goto(`/companies/${companyId}/employees/${contractorId}/overview`);
    const panel = page.getByTestId('w9-intake-panel');
    await expect(panel).toBeVisible();
    await expect(panel.getByText(/due/)).toBeVisible();
    await panel.scrollIntoViewIfNeeded();
    await shot(page, '03-contractor-w9-request', width);

    await panel.getByRole('button', { name: 'Engage' }).click();
    await expect(page.getByRole('dialog', { name: 'Engage contractor' })).toBeVisible();
    await expect(page.getByLabel('Taxpayer ID type')).toBeVisible();
    await fillEngage(page);
    await shot(page, '04-engage-dialog', width);
    await page.keyboard.press('Escape');

    await page.goto(`/companies/${companyId}/employees/w9-reviews/33`);
    await page.getByRole('button', { name: 'This reached the wrong person' }).click();
    await expect(page.getByText('Close this W-9 for everyone?')).toBeVisible();
    await shot(page, '05-wrong-person-confirm', width);
    await page.getByRole('button', { name: 'Yes, it reached the wrong person' }).click();
    await expect(page.getByTestId('w9-quarantine-done')).toBeVisible();
    await shot(page, '06-wrong-person-closed', width);
  });

  test(`a client manager can still engage with digital W-9 off at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await mockApi(page, false);
    await page.goto(`/companies/${companyId}/employees`);
    await expect(page.getByRole('button', { name: 'Add contractor (W-9 first)' })).toBeVisible();

    await page.goto(`/companies/${companyId}/employees/${contractorId}/overview`);
    const panel = page.getByTestId('w9-intake-panel');
    await expect(panel).toBeVisible();
    await expect(page.getByText('Send digital W-9 request')).toHaveCount(0);
    await panel.scrollIntoViewIfNeeded();
    await shot(page, '07-engage-digital-w9-off', width);
    await panel.getByRole('button', { name: 'Engage' }).click();
    await expect(page.getByRole('dialog', { name: 'Engage contractor' })).toBeVisible();
  });
}
