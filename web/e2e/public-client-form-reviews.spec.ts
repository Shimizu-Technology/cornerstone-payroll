import { expect, test, type Page } from '@playwright/test';

// Onboarding slice 3: a client manager reviews W-4s and W-9s, and staff see the
// W-9 Apply guards. Mocked API, fictional data only. Set E2E_SCREENSHOT_DIR to
// save shots.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const companyId = 97;

const company = {
  id: companyId, organization_id: 4, organization_name: 'Cornerstone', name: 'Example Client Co', active: true,
  active_employees: 4, total_employees: 4, pay_frequency: 'biweekly', payroll_intake_source_types: [],
  historical_payroll_enabled: false, client_capabilities: [], client_management: false, payroll_environment: 'live',
  test_workspace: false, test_workspace_purpose: null, test_workspace_purpose_label: null, test_workspace_expires_at: null,
  test_workspace_archived_at: null, test_workspace_sealed_at: null, test_workspace_expired: false, test_workspace_read_only: false,
  migration_rehearsal_status: null, migration_source_company_id: null, migration_source_company_name: null,
  migration_source_batch_id: null, migration_rehearsal_completed_at: null, migration_rehearsal_error: null,
  practice_portal: false, workspace_can_write: true, workspace_write_permissions: null,
};

const clientManager = {
  id: 41, email: 'manager@example.test', name: 'Example Manager', role: 'client', client_access_level: 'manager',
  organization_id: 4, organization_name: 'Cornerstone', company_id: companyId, company_name: company.name,
  home_company_id: companyId, assigned_company_ids: [companyId],
};

const staff = {
  id: 2, email: 'staff@example.test', name: 'Example Administrator', role: 'org_admin', organization_id: 4, company_id: companyId,
  capabilities: ['payroll_operations', 'manage_organization'],
  company_capabilities: { [companyId]: ['payroll_operations', 'manage_client_configuration', 'manage_client_administration'] },
};

const w9Base = {
  employee_id: 501, company_name: company.name, status: 'pending', form_revision: '2024-03', received_on: '2026-12-15',
  tin_type: 'ssn', backup_withholding_item2_struck: false, applied_for: false, tin_follow_up_due_on: null,
  follow_up_overdue: false, flags: [], created_at: '2026-12-15T01:00:00Z',
};

const paperW9 = {
  ...w9Base, id: 31, employee_name: 'Contractor 01', source: 'paper_upload', masked_tin: '***-**-0101',
  proposed_name: null, can_review: true, can_apply: true, apply_blocked_reason: null, can_download_agency_copy: false,
  paper_profile: { name: 'Contractor 01', masked_tin: '***-**-0101', address: '101 Example Way\nHagåtña, GU 96910', version: 'v1' },
  signed_form_upload_id: 77, typed_name: null, signer_title: null, signed_at: null, auth_method: null, verified_at: null,
  payload_sha256: 'x', ceremony_digest: null, access_events_count: 0, reviewed_by_name: null, reviewed_at: null, applied_at: null,
  review_reason_code: null, review_reason_label: null, review_notes: null, form: null,
  comparison: [{ label: 'W-9 on file', before: 'No', after: 'Yes' }],
};

const signedW9 = {
  ...w9Base, id: 32, employee_name: 'Contractor 02', source: 'contractor_esigned', masked_tin: '***-**-2020',
  proposed_name: { first_name: 'Contractor', middle_name: null, last_name: '02', name_suffix: null },
  paper_profile: null, can_review: true, can_apply: true, apply_blocked_reason: null, can_download_agency_copy: true,
  tin_replacement: { current_masked_tin: '***-**-1010', proposed_masked_tin: '***-**-2020', on_file_version: 'e2e-on-file' }, tin_match_status: 'not_checked',
  signed_form_upload_id: null, typed_name: 'Contractor 02', signer_title: null, signed_at: '2026-12-15T01:00:00Z',
  auth_method: 'invite_email_otp', verified_at: '2026-12-15T00:55:00Z', payload_sha256: 'x', ceremony_digest: 'y',
  access_events_count: 2, reviewed_by_name: null, reviewed_at: null, applied_at: null, review_reason_code: null,
  review_reason_label: null, review_notes: null,
  form: {
    line1_name: 'Contractor 02', line2_business_name: null, line3a_tax_classification: 'individual_sole_proprietor',
    line3a_tax_classification_label: 'Individual/sole proprietor', line3a_llc_tax_code: null, line3a_other_description: null,
    line3b_foreign_partners: false, line4_exempt_payee_code: null, line4_fatca_exemption_code: null,
    line5_address: '202 Example Way', line6_city: 'Hagåtña', line6_state: 'GU', line6_zip: '96910',
    line7_account_numbers: null, tin_type: 'ssn', masked_tin: '***-**-2020', backup_withholding_item2_struck: false,
  },
  comparison: [{ label: 'Taxpayer ID', before: '***-**-1010', after: '***-**-2020' }],
};

const signedW4 = {
  id: 41, company_name: company.name, employee_id: 601, employee_name: 'Employee 01', received_on: '2026-12-15',
  due_on: '2026-12-31', apply_by: { effective_on: '2026-12-20', pay_date: '2027-01-02', runs: [] }, attention: false,
  status: 'pending', signing_mode: 'self_service', flags: [],
  changes: [{ label: 'Filing status', before: 'Single', after: 'Married filing jointly' }],
  comparison: [{ label: 'Filing status', before: 'Single', after: 'Married filing jointly' }],
  can_review: true, can_apply: false, apply_blocked_reason: 'Cornerstone will review this one.',
  can_download_agency_copy: true, scan_upload_ids: [], form_year: 2026, signed_on: '2026-12-15', original_location: null,
  rejection: null, lock_in_grid: null,
  timing: {
    default_effective_on: '2026-12-20', default_pay_date: '2027-01-02', conflict: null, unavailable_reason: null,
    targets: [{
      effective_on: '2026-12-20', pay_date: '2027-01-02', runs: [], recalculation_needed: false, current_election_id: null,
      needs_confirmation: false, late: false, lock_in_grid: null,
      changes: [{ label: 'Filing status', before: 'Single', after: 'Married filing jointly' }],
      withholding_preview: { before: 112.4, after: 86.1, gross: 1500 },
    }],
  },
};

async function mockApi(page: Page, user: typeof clientManager | typeof staff): Promise<void> {
  await page.route('**/api/v1/**', async (route) => {
    const path = new URL(route.request().url()).pathname;
    let body: unknown = { data: [] };
    if (path.endsWith('/auth/me')) {
      body = { user };
    } else if (path.endsWith('/companies')) {
      body = { companies: [company], can_manage_clients: false, can_view_client_management: false, can_switch_company: false,
        billing_company_ids: [], current_company_id: companyId };
    } else if (path.endsWith('/client/w9_reviews')) {
      body = { data: [paperW9], permissions: { review_w9: true, review_w4: true, full_form_copy: true } };
    } else if (path.endsWith('/client/w9_reviews/31')) {
      body = { data: paperW9 };
    } else if (path.endsWith('/admin/w9_reviews/32')) {
      body = { data: signedW9 };
    } else if (path.endsWith('/client/w4_reviews/41')) {
      body = { data: signedW4 };
    }
    await route.fulfill({ json: body });
  });
}

async function shot(page: Page, name: string, width: number): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${name}-${width}.png`, fullPage: true });
}

for (const width of [390, 1280]) {
  test(`a client manager reviews forms, and Cornerstone keeps e-signed ones, at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await mockApi(page, clientManager);

    await page.goto(`/companies/${companyId}/employees/w9-reviews`);
    await expect(page.getByRole('link', { name: 'Contractor 01' })).toBeVisible();
    await expect(page.getByText(/Cornerstone sees every change you apply before payroll/).first()).toBeVisible();
    await shot(page, '01-client-w9-queue', width);

    await page.getByRole('link', { name: 'Contractor 01' }).click();
    await expect(page.getByRole('button', { name: 'Apply W-9 to contractor' })).toBeVisible();
    await expect(page.getByRole('button', { name: /agency/ })).toHaveCount(0);
    await shot(page, '02-client-paper-w9-apply', width);

    await page.goto(`/companies/${companyId}/employees/w4-reviews/41`);
    await expect(page.getByText(/Cornerstone will review this one\. You can still open it/)).toBeVisible();
    await expect(page.getByRole('button', { name: /^Apply starting/ })).toHaveCount(0);
    await expect(page.getByRole('button', { name: 'Treat as invalid' })).toBeVisible();
    await shot(page, '03-client-esigned-w4-staff-only', width);

    await page.getByRole('button', { name: 'Copy for tax agency' }).click();
    await expect(page.getByLabel('Why do you need the full copy?')).toBeVisible();
    await expect(page.getByRole('button', { name: 'Download full copy' })).toBeDisabled();
    await shot(page, '04-client-full-copy-reason', width);
  });

  test(`staff confirm a taxpayer ID replacement on a W-9 at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await mockApi(page, staff);

    await page.goto(`/companies/${companyId}/employees/w9-reviews/32`);
    const apply = page.getByRole('button', { name: 'Apply W-9 to contractor' });
    await expect(page.getByText(/replaces the taxpayer ID on file \(\*\*\*-\*\*-1010\) with \*\*\*-\*\*-2020/)).toBeVisible();
    await expect(page.getByText('IRS TIN check: not checked')).toBeVisible();
    await expect(apply).toBeDisabled();
    await page.getByRole('checkbox', { name: /new taxpayer ID is right/ }).check();
    await page.getByLabel('Reason for the change').fill('Contractor corrected a typo');
    await expect(apply).toBeEnabled();
    await shot(page, '05-staff-w9-tin-replacement', width);
  });
}
