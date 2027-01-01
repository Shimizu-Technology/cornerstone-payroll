import { expect, test, type Page, type Route } from '@playwright/test';
import type { HistoricalClientBootstrap, HistoricalCutoverReview, HistoricalEvidenceManifest, HistoricalImportBatch, HistoricalImportDetail, HistoricalImportProvider, HistoricalPaycheck, HistoricalReport, HistoricalReportType, HistoricalYtdBridge, PayrollGoLivePayload } from '@/services/api';
import type { Employee } from '@/types';

interface MockWorker {
  id: number;
  source_name: string;
  source_status: 'active' | 'inactive' | 'unknown';
  hire_date: string | null;
  employee_id: number | null;
  employee_name: string | null;
  mapping_status: 'needs_review' | 'exact_match' | 'manual_match' | 'archive_only';
  match_method: string | null;
  match_confidence: number | null;
}

const archive = {
  applied_batch_count: 0,
  paycheck_count: 0,
  worker_count: 0,
  first_pay_date: null,
  last_pay_date: null,
  gross_pay: '0.0',
  net_pay: '0.0',
};

const acceptedArchive = {
  applied_batch_count: 1,
  paycheck_count: 2,
  worker_count: 1,
  first_pay_date: '2024-01-15',
  last_pay_date: '2024-12-31',
  gross_pay: '3000.0',
  net_pay: '2325.0',
};

const quickbooksProvider: HistoricalImportProvider = {
  key: 'quickbooks_online',
  label: 'QuickBooks Online Payroll',
  description: 'Import a complete retained QuickBooks payroll export bundle and reconcile it before use.',
  importer_version: 'quickbooks-online-payroll-v5',
  accepted_extensions: ['.xls', '.xlsx', '.pdf', '.jpg', '.jpeg', '.png'],
  max_files: 75,
  max_file_bytes: 30 * 1024 * 1024,
  max_bundle_bytes: 150 * 1024 * 1024,
  capabilities: {
    source_file_retention: true,
    cutover_verification: true,
    client_bootstrap: true,
    ytd_bridge: true,
  },
  limitations: ['Requires the complete supported QuickBooks report set.'],
};

const seededEmployeeEditPath = '/companies/1/employees/900/edit';

function historicalReport(reportType: HistoricalReportType): HistoricalReport {
  return {
    report_type: reportType,
    title: reportType === 'checks' ? 'Historical Check & Payment History' : reportType === 'taxes' ? 'Historical Tax Detail' : 'Historical Payroll Register',
    description: 'Final payroll facts preserved from QuickBooks.',
    generated_at: '2026-09-06T01:00:00Z',
    source_statement: 'Authoritative QuickBooks snapshots — never recalculated by Cornerstone Payroll',
    filters: { year: null, worker_key: null },
    available_years: [2025, 2024],
    available_workers: [{ key: 'worker alice', name: 'Worker, Alice' }],
    columns: [
      { key: 'pay_date', label: 'Pay date', format: 'date' },
      { key: 'record_kind', label: 'Record type', format: 'text' },
      { key: 'employee', label: 'Employee', format: 'text' },
      { key: 'gross_pay', label: 'Gross pay', format: 'money' },
    ],
    rows: [
      { pay_date: '2024-01-15', record_kind: 'Detailed paycheck', employee: 'Worker, Alice', gross_pay: '1000.0' },
      { pay_date: '2024-12-31', record_kind: 'Opening summary', employee: 'Worker, Alice', gross_pay: '2000.0' },
    ],
    summary: {
      row_count: 2,
      paycheck_count: 2,
      detailed_paycheck_count: 1,
      opening_summary_count: 1,
      totals: { gross_pay: '3000.0', pretax_deductions: '50.0', employee_taxes: '600.0', after_tax_deductions: '25.0', net_pay: '2325.0', employer_taxes: '300.0', employer_contributions: '50.0', total_payroll_cost: '3350.0' },
      detailed_paycheck_totals: { gross_pay: '1000.0', pretax_deductions: '50.0', employee_taxes: '200.0', after_tax_deductions: '25.0', net_pay: '725.0', employer_taxes: '100.0', employer_contributions: '50.0', total_payroll_cost: '1150.0' },
      opening_summary_totals: { gross_pay: '2000.0', pretax_deductions: '0.0', employee_taxes: '400.0', after_tax_deductions: '0.0', net_pay: '1600.0', employer_taxes: '200.0', employer_contributions: '0.0', total_payroll_cost: '2200.0' },
      missing_check_number_count: 2,
    },
    coverage: {
      first_detailed_pay_date: '2024-01-15',
      last_detailed_pay_date: '2024-01-15',
      opening_summary_start: '2024-01-01',
      opening_summary_end: '2024-12-31',
    },
    warnings: ['1 opening summary record covers 2024-01-01 through 2024-12-31. It is shown separately and is not an individual pay period.'],
    provenance: [{
      batch_id: 1,
      source_label: 'MoSa 2024 history',
      status: 'locked',
      bundle_digest: 'a'.repeat(64),
      importer_version: 'test',
      applied_at: '2026-09-06T01:00:00Z',
      locked_at: '2026-09-06T01:05:00Z',
      retained_file_count: 5,
      verified_file_count: 5,
    }],
  };
}

function batch(id: number, workers: MockWorker[] = []): HistoricalImportBatch {
  return {
    id,
    company_id: 1,
    source_system: 'quickbooks_online' as const,
    source_label: `Batch ${id}`,
    bundle_digest: `digest-${id}`,
    importer_version: 'test',
    status: 'previewed' as const,
    source_file_manifest: [],
    source_retention_summary: {
      expected_file_count: 0,
      retained_file_count: 0,
      verified_file_count: 0,
      failed_file_count: 0,
      ready: false,
      last_verified_at: null,
    },
    preview_summary: {
      file_count: 5,
      worker_count: workers.length,
      period_count: 0,
      paycheck_count: 0,
      check_number_count: 0,
      totals: {
        hours_total: '0.0',
        gross_pay: '0.0',
        adjusted_gross: '0.0',
        pretax_deductions: '0.0',
        employee_taxes: '0.0',
        federal_income_tax: '0.0',
        social_security_tax: '0.0',
        medicare_tax: '0.0',
        after_tax_deductions: '0.0',
        net_pay: '0.0',
        employer_taxes: '0.0',
        employer_contributions: '0.0',
        total_payroll_cost: '0.0',
      },
    },
    reconciliation_summary: { passed: true, errors: [] },
    tax_wage_reconciliation: { passed: false, report_count: 0, not_available: true, checks: [], errors: [] },
    worker_review_summary: {
      total: workers.length,
      needs_review: workers.filter((worker) => worker.mapping_status === 'needs_review').length,
      linked: workers.filter((worker) => worker.employee_id !== null).length,
      archive_only: workers.filter((worker) => worker.mapping_status === 'archive_only').length,
    },
    warnings: [],
    errors: [],
    created_at: '2026-09-06T00:00:00Z',
  };
}

function detailWithVerifiedSource(id: number): HistoricalImportDetail {
  const source = {
    id: 700,
    original_filename: 'Payroll Details.xls',
    content_type: 'application/vnd.ms-excel',
    byte_size: 2048,
    sha256: 'a'.repeat(64),
    report_type: 'payroll_details',
    position: 0,
    verification_status: 'verified' as const,
    verified_at: '2026-09-06T01:00:00Z',
    verification_error: null,
  };
  return {
    ...detail(id),
    source_file_manifest: [{
      position: 0,
      filename: source.original_filename,
      byte_size: source.byte_size,
      sha256: source.sha256,
      report_type: source.report_type,
    }],
    source_retention_summary: {
      expected_file_count: 1,
      retained_file_count: 1,
      verified_file_count: 1,
      failed_file_count: 0,
      ready: true,
      last_verified_at: source.verified_at,
    },
    source_files: [source],
    evidence_manifest: {
      version: 1,
      batch_id: id,
      source_system: 'quickbooks_online',
      source_label: `Batch ${id}`,
      bundle_digest: `digest-${id}`,
      batch_status: 'previewed',
      generated_at: '2026-09-06T01:00:00Z',
      summary: {
        file_count: 1,
        verified_file_count: 1,
        required_report_count: 5,
        required_present_count: 1,
        required_headers_validated_count: 1,
        tax_wage_report_count: 0,
        tax_wage_years: [],
        first_detailed_pay_date: '2024-01-15',
        last_detailed_pay_date: '2024-12-31',
        source_retention_ready: true,
        paycheck_reconciliation_ready: false,
        ytd_evidence_ready: false,
      },
      taxonomy: {
        paycheck_reconciliation: 'Payroll Details is authoritative. Paycheck History and Payroll Summary independently cross-check each paid paycheck.',
        tax_wage_ytd: 'Tax & Wage Summary files are the separate quarterly, annual, and year-to-date tax evidence layer.',
        privacy: 'The downloadable manifest excludes filenames, employee rows, and private source contents.',
      },
      rows: [{
        position: 1,
        filename: source.original_filename,
        report_type: source.report_type,
        report_label: 'Payroll Details',
        evidence_layer: 'paycheck_reconciliation',
        evidence_role: 'Authoritative paycheck values',
        description: 'Supplies the imported paycheck amounts and itemized payroll components.',
        required: true,
        required_headers: ['Name', 'Pay date', 'Gross pay - total', 'Net pay'],
        header_validation: 'validated',
        row_count: 12,
        coverage_start: '2024-01-15',
        coverage_end: '2024-12-31',
        coverage_scope: 'pay dates',
        retention_status: 'verified',
        verified_at: source.verified_at,
        byte_size: source.byte_size,
        sha256: source.sha256,
      }],
    } satisfies HistoricalEvidenceManifest,
  };
}

function detail(id: number, workers: MockWorker[] = []): HistoricalImportDetail {
  return { ...batch(id, workers), periods: [], workers, paychecks: [] };
}

function cutoverReview(status: 'verified' | 'approved', readyForApproval: boolean): HistoricalCutoverReview {
  const totals = batch(1).preview_summary.totals;
  return {
    id: 80,
    status,
    evidence: {
      version: 1,
      generated_at: '2026-09-06T02:00:00Z',
      passed: true,
      batch_id: 1,
      bundle_digest: 'a'.repeat(64),
      importer_version: 'test',
      verification_parser_version: 'test',
      checks: [
        { key: 'source_bundle', label: 'Retained originals reproduce the recorded bundle', passed: true },
        { key: 'stored_totals', label: 'Stored payroll totals match the retained originals to the cent', passed: true },
      ],
      counts: { worker_count: 1, period_count: 2, paycheck_count: 2 },
      totals,
      years: [{ year: '2024', paycheck_count: 2, detailed_paycheck_count: 1, opening_summary_count: 1, totals }],
      ledger_digests: {
        workers: { source: 'c'.repeat(64), stored: 'c'.repeat(64) },
        periods: { source: 'd'.repeat(64), stored: 'd'.repeat(64) },
        paychecks: { source: 'e'.repeat(64), stored: 'e'.repeat(64) },
      },
      source_files: [{ filename: 'Payroll Details.xls', sha256: 'a'.repeat(64), byte_size: 2048, report_type: 'payroll_details', verified: true }],
      exceptions: [{ key: 'opening-summary', message: 'Opening summaries preserve totals but are not original paycheck-level periods.' }],
      fresh_source_label: 'MoSa 2024 history',
    },
    evidence_digest: 'b'.repeat(64),
    verified_at: '2026-09-06T02:00:00Z',
    verified_by_name: 'History Admin',
    exception_dispositions: readyForApproval ? { 'opening-summary': 'Accepted; detailed coverage begins on the recorded date.' } : {},
    attestations: readyForApproval
      ? { source_restore: true, history_review: true, backup_restore: true, rollback_owner: true }
      : {},
    attestation_labels: {
      source_restore: 'A retained original was downloaded and opened without signing in to QuickBooks.',
      history_review: 'Register, employee, tax, deduction, and check history were reviewed in Cornerstone Payroll.',
      backup_restore: 'The production database and private source-storage backup and restore procedure was rehearsed or approved.',
      rollback_owner: 'A rollback owner can disable historical payroll without deleting the retained evidence.',
    },
    approval_notes: readyForApproval ? 'No remaining limitations.' : null,
    ready_for_approval: readyForApproval,
    approved_at: status === 'approved' ? '2026-09-06T02:05:00Z' : null,
    approved_by_name: status === 'approved' ? 'History Admin' : null,
    approval_acknowledgement: 'I approve this verified QuickBooks history for lock and QuickBooks cutover.',
    updated_at: status === 'approved' ? '2026-09-06T02:05:00Z' : readyForApproval ? '2026-09-06T02:03:00Z' : '2026-09-06T02:00:00Z',
  };
}

function pendingCutoverReview(): HistoricalCutoverReview {
  return {
    ...cutoverReview('verified', false),
    status: 'pending',
    evidence: {},
    evidence_digest: null,
    verified_at: null,
    verified_by_name: null,
    verification_started_at: '2026-09-06T02:00:00Z',
    updated_at: '2026-09-06T02:00:00Z',
  };
}

function clientBootstrap(
  status: 'previewed' | 'pending' | 'applied' | 'failed' = 'previewed',
  readyToApply: boolean = status === 'previewed',
): HistoricalClientBootstrap {
  return {
    id: 90,
    status,
    plan_digest: 'f'.repeat(64),
    preview_summary: {
      worker_count: 114,
      active_employee_count: 57,
      inactive_employee_count: 57,
      hourly_employee_count: 112,
      variable_pay_employee_count: 2,
      wage_rate_count: 244,
      payroll_field_assignment_count: 32,
      employees_with_recurring_setup_count: 28,
      employees_needing_review_count: 114,
      error_count: 0,
    },
    warnings: [{ message: 'A QuickBooks placeholder deduction was intentionally not activated', worker_count: 3 }],
    errors: [],
    review_items: [{
      code: 'verify_hire_date',
      message: 'QuickBooks hire dates were retained with the source evidence but were not copied into live payroll. Confirm the effective hire date.',
      worker_count: 114,
      historical_worker_ids: [1],
    }],
    ready_to_apply: readyToApply,
    apply_started_at: status === 'pending' ? '2026-09-07T02:30:00Z' : null,
    apply_error: status === 'failed' ? 'Employee preparation could not be completed. Review the current setup preview and try again.' : null,
    applied_at: status === 'applied' ? '2026-09-07T03:00:00Z' : null,
    applied_by_name: status === 'applied' ? 'History Admin' : null,
    acknowledgement: 'PREPARE CLEAN CLIENT EMPLOYEES',
    created_at: '2026-09-07T02:00:00Z',
    updated_at: status === 'applied' ? '2026-09-07T03:00:00Z' : '2026-09-07T02:00:00Z',
  };
}

function ytdBridge(status: 'previewed' | 'applied' = 'previewed', reconciliationErrors: string[] = []): HistoricalYtdBridge {
  const reconciled = reconciliationErrors.length === 0;
  return {
    id: 95,
    status,
    plan_digest: '9'.repeat(64),
    preview_summary: {
      employee_count: 114,
      balance_count: 251,
      tax_years: [2024, 2025, 2026],
      through_pay_date: '2026-08-27',
      through_period_end: '2026-08-23',
      gross_pay: '4766581.41',
      net_pay: '3392190.70',
    },
    reconciliation_summary: {
      passed: reconciled,
      checks: [
        { key: 'fit_total_wages', year: 2024, label: 'FIT total wages', source_amount: '1539489.17', bridge_amount: '1539489.17', passed: true },
        { key: 'ss_taxable_wages', year: 2025, label: 'SS taxable wages', source_amount: '1670974.21', bridge_amount: '1670974.21', passed: true },
        { key: 'medicare_wages', year: 2026, label: 'Medicare wages', source_amount: '1260788.54', bridge_amount: reconciled ? '1260788.54' : '1260788.00', passed: reconciled },
      ],
      errors: reconciliationErrors,
    },
    ready_to_apply: status === 'previewed' && reconciled,
    applied_at: status === 'applied' ? '2026-09-07T04:00:00Z' : null,
    applied_by_name: status === 'applied' ? 'History Admin' : null,
    acknowledgement: 'ACTIVATE VERIFIED HISTORICAL YTD',
    warnings: ['This bridge carries retained QuickBooks balances into future YTD calculations.'],
    errors: reconciliationErrors,
    created_at: '2026-09-07T03:30:00Z',
    updated_at: status === 'applied' ? '2026-09-07T04:00:00Z' : '2026-09-07T03:30:00Z',
  };
}

function withoutDetailCollections(value: HistoricalImportDetail): HistoricalImportBatch {
  const { periods: _periods, workers: _workers, paychecks: _paychecks, ...payload } = value;
  if (payload.client_bootstrap) {
    const {
      warnings: _warnings,
      errors: _errors,
      review_items: _reviewItems,
      ...bootstrapSummary
    } = payload.client_bootstrap;
    payload.client_bootstrap = bootstrapSummary;
  }
  if (payload.ytd_bridge) {
    const { warnings: _warnings, errors: _errors, ...bridgeSummary } = payload.ytd_bridge;
    payload.ytd_bridge = bridgeSummary;
  }
  return payload;
}

function withoutCutoverEvidence(value: HistoricalImportDetail): HistoricalImportBatch {
  const payload = withoutDetailCollections(value);
  if (!payload.cutover_review) return payload;

  const review = { ...payload.cutover_review };
  delete review.evidence;
  return { ...payload, cutover_review: review };
}

async function fulfillJson(route: Route, body: unknown, status = 200): Promise<void> {
  const url = new URL(route.request().url());
  const response = body as { meta?: Record<string, unknown> };
  const normalizedBody = url.pathname.endsWith('/admin/historical_imports')
    && response.meta
    && !('import_providers' in response.meta)
    ? { ...response, meta: { ...response.meta, import_providers: [quickbooksProvider] } }
    : body;
  await route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(normalizedBody) });
}

async function mockApplicationShell(page: Page, role: 'admin' | 'accountant' = 'admin'): Promise<void> {
  await page.route('**/api/v1/auth/me', (route) => fulfillJson(route, {
    user: {
      id: 1,
      email: 'admin@example.com',
      name: 'History Admin',
      role,
      organization_id: 1,
      organization_name: 'Test Organization',
      company_id: 1,
      company_name: 'Historical Payroll Company',
      home_company_id: 1,
      assigned_company_ids: [1],
    },
  }));
  await page.route('**/api/v1/companies', (route) => fulfillJson(route, {
    companies: [{
      id: 1,
      name: 'Historical Payroll Company',
      active: true,
      active_employees: 1,
      total_employees: 1,
      pay_frequency: 'biweekly',
      historical_payroll_enabled: true,
      client_capabilities: role === 'admin' ? ['manage_client_configuration', 'manage_employee_status', 'manage_client_check_settings', 'manage_client_administration'] : [],
    }],
    can_manage_clients: role === 'admin',
    can_view_client_management: role === 'admin',
    can_switch_company: false,
    current_company_id: 1,
  }));
  await page.route('**/api/v1/admin/employees**', (route) => fulfillJson(route, {
    data: [{ id: 900, first_name: 'Live', last_name: 'Employee', status: 'active' }],
    meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 200 },
  }));
}

function migratedEmployee(reviewStatus: 'needs_review' | 'complete' = 'needs_review'): Employee {
  return {
    id: 900,
    company_id: 1,
    first_name: 'Migrated',
    middle_name: '',
    last_name: 'Employee',
    email: 'migrated@example.test',
    ssn: '000-00-0001',
    ssn_last_four: '0001',
    date_of_birth: '1990-01-02',
    hire_date: '2024-01-01',
    employment_type: 'salary',
    salary_type: 'variable',
    pay_rate: 0,
    pay_frequency: 'biweekly',
    filing_status: 'single',
    allowances: 0,
    additional_withholding: 0,
    w4_dependent_credit: 0,
    w4_step2_multiple_jobs: false,
    w4_step4a_other_income: 0,
    w4_step4b_deductions: 0,
    w4_form_version: 2020,
    w4_effective_on: null,
    retirement_rate: 0.04,
    roth_retirement_rate: 0.03,
    employer_retirement_match_rate: 0.0425,
    employer_roth_match_rate: 0.035,
    status: 'active',
    configuration_source: 'quickbooks_history',
    configuration_review_status: reviewStatus,
    configuration_review_items: reviewStatus === 'needs_review' ? [
      { code: 'verify_hire_date', message: 'Confirm the effective hire date.', fields: ['hire_date'] },
      { code: 'legacy_w4_allowances', message: 'Confirm a current W-4.', fields: ['allowances', 'w4_form_version'] },
    ] : [],
    address_line1: '123 Main Street',
    address_line2: '',
    city: 'Hagatna',
    state: 'GU',
    zip: '96910',
    wage_rates: [],
    default_payroll_adjustments: [],
    created_at: '2026-09-07T02:00:00Z',
    updated_at: '2026-09-07T02:00:00Z',
  };
}

async function browserToday(page: Page): Promise<string> {
  return page.evaluate(() => {
    const now = new Date();
    const year = now.getFullYear();
    const month = String(now.getMonth() + 1).padStart(2, '0');
    const day = String(now.getDate()).padStart(2, '0');
    return `${year}-${month}-${day}`;
  });
}

// Work profile dates are Guam business dates (guamBusinessDate), wherever the
// browser is; the status transition dialogs use the browser's own date.
async function guamToday(page: Page): Promise<string> {
  return page.evaluate(() => {
    const parts = new Intl.DateTimeFormat('en-US', {
      timeZone: 'Pacific/Guam', year: 'numeric', month: '2-digit', day: '2-digit',
    }).formatToParts(new Date());
    const value = (type: Intl.DateTimeFormatPartTypes) => parts.find((part) => part.type === type)?.value ?? '';
    return `${value('year')}-${value('month')}-${value('day')}`;
  });
}

async function mockEmployeeFormDependencies(page: Page): Promise<void> {
  await page.route('**/api/v1/admin/employee_intake_settings', (route) => fulfillJson(route, {
    data: { enabled: false, can_manage: true, expires_at: null, reason: null, enabled_by_name: null },
  }));
  await page.route('**/api/v1/admin/departments**', (route) => fulfillJson(route, { data: [] }));
  await page.route('**/api/v1/admin/payroll_fields**', (route) => fulfillJson(route, { payroll_fields: [] }));
  await page.route('**/api/v1/admin/employees/900/payroll_fields**', (route) => fulfillJson(route, { employee_payroll_fields: [] }));
}

test('preserves decimal employer matches and explains every migrated setup review item', async ({ page }) => {
  await mockApplicationShell(page);
  await mockEmployeeFormDependencies(page);
  let submittedEmployee: Record<string, unknown> | undefined;
  await page.route('**/api/v1/admin/employees/900', async (route) => {
    if (route.request().method() === 'PATCH') {
      submittedEmployee = (await route.request().postDataJSON()).employee;
      await fulfillJson(route, { data: migratedEmployee() });
      return;
    }

    await fulfillJson(route, { data: migratedEmployee() });
  });

  await page.goto(seededEmployeeEditPath);

  await expect(page.getByText('QuickBooks setup needs review')).toBeVisible();
  await expect(page.getByText('Confirm the effective hire date.')).toBeVisible();
  await expect(page.getByText('Confirm a current W-4.')).toBeVisible();
  const pretaxMatch = page.getByLabel('Employer Pre-Tax Match (%)');
  const rothMatch = page.getByLabel('Employer Roth Match (%)');
  await expect(pretaxMatch).toHaveValue('4.25');
  await expect(rothMatch).toHaveValue('3.50');

  await pretaxMatch.fill('4.75');
  await pretaxMatch.blur();
  await page.locator('input[name="w4_effective_on"]').fill('2026-09-01');
  await page.getByLabel('Reason for this W-4 change').fill('Current signed W-4 verified during migration review');
  await page.getByRole('button', { name: 'Update Employee' }).click();

  await expect.poll(() => submittedEmployee?.employer_retirement_match_rate).toBe(0.0475);
  expect(submittedEmployee?.employer_roth_match_rate).toBe(0.035);
  expect(submittedEmployee?.w4_effective_on).toBe('2026-09-01');
  expect(submittedEmployee?.w4_change_reason).toBe('Current signed W-4 verified during migration review');
});

test('hides QuickBooks setup review outside a migrated employee needing review', async ({ page }) => {
  await mockApplicationShell(page);
  await mockEmployeeFormDependencies(page);
  await page.route('**/api/v1/admin/employees/900', (route) => fulfillJson(route, { data: migratedEmployee('complete') }));

  await page.goto(seededEmployeeEditPath);
  await expect(page.getByRole('heading', { name: 'Edit Migrated Employee' })).toBeVisible();
  await expect(page.getByText('QuickBooks setup needs review')).toHaveCount(0);

  await page.goto('/employees/new');
  await expect(page.getByRole('heading', { name: 'Add Employee / Contractor' })).toBeVisible();
  await expect(page.getByText('QuickBooks setup needs review')).toHaveCount(0);
});

test('lets Cornerstone document imported employee setup review from the employee workspace', async ({ page }) => {
  await mockApplicationShell(page, 'accountant');
  let resolvedCode: string | undefined;
  await page.route('**/api/v1/admin/employees/900/resolve_configuration_review_item', async (route) => {
    const input = await route.request().postDataJSON();
    resolvedCode = input.code;
    await fulfillJson(route, {
      data: {
        ...migratedEmployee('complete'),
        configuration_review_resolutions: [{
          id: 71,
          item_code: input.code,
          item_message: 'Confirm the effective hire date.',
          item_fields: ['hire_date'],
          resolution_note: input.resolution_note,
          reviewed_by_name: 'Test User',
          reviewed_by_email: 'user@example.test',
          reviewed_by_role: 'accountant',
          reviewed_at: '2026-09-09T04:00:00Z',
          created_at: '2026-09-09T04:00:00Z',
        }],
      },
    });
  });
  await page.route('**/api/v1/admin/employees/900', (route) => fulfillJson(route, {
    data: { ...migratedEmployee(), configuration_review_items: [{ code: 'verify_hire_date', message: 'Confirm the effective hire date.', fields: ['hire_date'] }] },
  }));
  await page.route('**/api/v1/admin/reports/employee_pay_history**', (route) => fulfillJson(route, {
    report: { history: [], summary: {}, period: {}, excluded_unlinked_imported: { count: 0, gross_pay: '0', net_pay: '0' } },
  }));

  await page.goto('/companies/1/employees/900/pay-setup');

  await expect(page.getByText('Imported setup review', { exact: true }).first()).toBeVisible();
  await page.getByLabel('What was verified or corrected?').fill('Confirmed against the signed personnel record.');
  await page.getByRole('button', { name: 'Mark reviewed' }).click();

  await expect.poll(() => resolvedCode).toBe('verify_hire_date');
  await expect(page.getByText('Setup review item documented.')).toBeVisible();
  await expect(page.getByText('Confirmed against the signed personnel record.')).toBeVisible();
  await expect(page.getByText('Complete', { exact: true })).toBeVisible();
});

test('makes successor company setup an attributed go-live gate', async ({ page }) => {
  await mockApplicationShell(page, 'accountant');
  const basePayload: PayrollGoLivePayload = {
    data: {
      id: 14,
      status: 'setup_applied',
      source_company: { id: 2, name: "MoSa's predecessor" },
      historical_import_batch_id: 11,
      effective_on: '2026-09-21',
      plan_digest: 'a'.repeat(64),
      setup_summary: { employee_count: 57 },
      setup_plan: {},
      warnings: ['The source EIN is not moved during setup transfer.'],
      errors: [],
      setup_applied_at: '2026-09-09T03:00:00Z',
      setup_applied_by_name: 'Platform Admin',
      attestations: {},
      attestation_labels: {},
      review_notes: null,
      ready_for_signoff: false,
      blockers: ['Review and confirm the successor company setup'],
      readiness: { company_setup_reviewed: false, company_setup_gaps: 0, employees_needing_review: 0 },
      company_setup: {
        status: 'needs_review',
        current: false,
        missing_required_fields: [],
        sections: [
          { key: 'legal_employer', label: 'Legal employer', description: 'Confirm the legal business name and EIN used on payroll filings.', fields: { name: true, ein: true }, missing_required_fields: [], complete: true },
          { key: 'filing_address', label: 'Filing address', description: 'Confirm the employer address used on checks and government filings.', fields: { address_line1: true, city: true, state: true, zip: true }, missing_required_fields: [], complete: true },
        ],
        reviewed_at: null,
        reviewed_by_name: null,
        review_notes: null,
        acknowledgement: 'COMPANY SETUP REVIEWED',
      },
      parallel_runs: [],
      technical_signed_at: null,
      operations_signed_at: null,
      approved_at: null,
      created_at: '2026-09-09T03:00:00Z',
      updated_at: '2026-09-09T03:00:00Z',
    },
    source_companies: [{ id: 2, name: "MoSa's predecessor", active: true, employee_count: 57 }],
    historical_imports: [{ id: 11, source_label: 'MoSa QuickBooks', status: 'locked', bootstrap_applied: true, ytd_bridge_applied: true }],
    eligible_pay_periods: [],
    permissions: { can_preview_setup: true, can_apply_setup: false, can_record_parallel: true, can_review_company_setup: true, can_sign_technical: false, can_sign_operations: false },
    acknowledgements: { apply_setup: 'COPY REVIEWED LIVE SETUP', technical: 'TECHNICAL GO-LIVE CHECKS COMPLETE', operations: 'OPERATIONS GO-LIVE CHECKS COMPLETE' },
  };
  let currentPayload = basePayload;
  let submittedReview: Record<string, string> | undefined;
  await page.route('**/api/v1/admin/payroll_go_live/review_company_setup', async (route) => {
    submittedReview = await route.request().postDataJSON();
    currentPayload = {
      ...basePayload,
      data: {
        ...basePayload.data!,
        company_setup: {
          ...basePayload.data!.company_setup,
          status: 'current',
          current: true,
          reviewed_at: '2026-09-09T04:00:00Z',
          reviewed_by_name: 'Test User',
          review_notes: submittedReview?.notes || '',
        },
      },
    };
    await fulfillJson(route, currentPayload);
  });
  await page.route('**/api/v1/admin/payroll_go_live/update_review', (route) => fulfillJson(route, currentPayload));
  await page.route('**/api/v1/admin/payroll_go_live', async (route) => {
    await fulfillJson(route, basePayload);
  });

  await page.goto('/companies/1/payroll-go-live');

  await expect(page.getByText('Company setup review', { exact: true })).toBeVisible();
  await expect(page.getByText('The EIN is intentionally never copied')).toBeVisible();
  await page.getByLabel('Company setup review note').fill('Matched the EIN and filing address to the signed employer record.');
  await page.getByRole('button', { name: 'Save readiness record' }).click();
  await expect(page.getByLabel('Company setup review note')).toHaveValue('Matched the EIN and filing address to the signed employer record.');
  await page.getByLabel('Type COMPANY SETUP REVIEWED').fill('COMPANY SETUP REVIEWED');
  await page.getByRole('button', { name: 'Mark company setup reviewed' }).click();

  await expect.poll(() => submittedReview?.acknowledgement).toBe('COMPANY SETUP REVIEWED');
  await expect(page.getByText('Confirmed', { exact: false }).first()).toBeVisible();
  await expect(page.getByText('Matched the EIN and filing address to the signed employer record.')).toBeVisible();
});

test('blocks an out-of-range imported employer match before employee submission', async ({ page }) => {
  await mockApplicationShell(page);
  await mockEmployeeFormDependencies(page);
  let submitted = false;
  await page.route('**/api/v1/admin/employees/900', async (route) => {
    if (route.request().method() === 'PATCH') {
      submitted = true;
      await fulfillJson(route, { data: migratedEmployee() });
      return;
    }

    await fulfillJson(route, {
      data: { ...migratedEmployee(), employer_retirement_match_rate: 1.25 },
    });
  });

  await page.goto(seededEmployeeEditPath);
  await page.getByRole('button', { name: 'Update Employee' }).click();

  await expect(page.getByText('Employer pre-tax match must be between 0% and 100%')).toBeVisible();
  expect(submitted).toBe(false);
});

test('does not validate hidden employer-match fields for a contractor', async ({ page }) => {
  await mockApplicationShell(page);
  await mockEmployeeFormDependencies(page);
  let submittedEmployee: Record<string, unknown> | undefined;
  const contractor = {
    ...migratedEmployee('complete'),
    employment_type: 'contractor',
    contractor_type: 'individual',
    contractor_pay_type: 'flat_fee',
    pay_rate: 100,
    employer_retirement_match_rate: 1.25,
    employer_roth_match_rate: 1.25,
  };
  await page.route('**/api/v1/admin/employees/900', async (route) => {
    if (route.request().method() === 'PATCH') {
      submittedEmployee = (await route.request().postDataJSON()).employee;
    }
    await fulfillJson(route, { data: contractor });
  });

  await page.goto(seededEmployeeEditPath);
  await expect(page.getByLabel('Employer Pre-Tax Match (%)')).toHaveCount(0);
  await page.getByRole('button', { name: 'Update Contractor' }).click();

  await expect.poll(() => submittedEmployee).toBeTruthy();
  await expect(page).toHaveURL(/\/employees\/?$/);
  expect(submittedEmployee?.retirement_rate).toBe(0);
  expect(submittedEmployee?.roth_retirement_rate).toBe(0);
  expect(submittedEmployee?.employer_retirement_match_rate).toBe(0);
  expect(submittedEmployee?.employer_roth_match_rate).toBe(0);
});

test('uses today without an invented minimum when terminating a migrated employee with no hire date', async ({ page }) => {
  await mockApplicationShell(page);
  await mockEmployeeFormDependencies(page);
  const employee = { ...migratedEmployee('complete'), hire_date: null };
  let submittedTermination: Record<string, unknown> | undefined;
  await page.route('**/api/v1/admin/employees/900', (route) => fulfillJson(route, { data: employee }));
  await page.route('**/api/v1/admin/employees/900/terminate', async (route) => {
    submittedTermination = (await route.request().postDataJSON()).termination;
    await fulfillJson(route, { data: { ...employee, status: 'terminated' } });
  });

  await page.goto(seededEmployeeEditPath);
  const today = await browserToday(page);
  const terminationTrigger = page.getByRole('button', { name: 'Terminate Employee' });
  await terminationTrigger.click();
  const dialog = page.getByRole('dialog', { name: /Terminate Migrated/ });
  const dateInputs = dialog.locator('input[type="date"]');
  await expect(dateInputs).toHaveCount(1);
  await expect(dialog.getByLabel('Last day worked')).toHaveValue(today);
  await expect(dateInputs.nth(0)).not.toHaveAttribute('min');
  await expect(dateInputs.nth(0)).toBeFocused();
  await expect(page.locator('#root')).toHaveAttribute('inert', '');
  await page.keyboard.press('Shift+Tab');
  await expect(dialog.getByRole('button', { name: 'Terminate employee' })).toBeFocused();
  await page.keyboard.press('Tab');
  await expect(dateInputs.nth(0)).toBeFocused();
  await page.keyboard.press('Escape');
  await expect(dialog).not.toBeVisible();
  await expect(page.locator('#root')).not.toHaveAttribute('inert');
  await expect(terminationTrigger).toBeFocused();

  await terminationTrigger.click();
  await dialog.getByRole('button', { name: 'Terminate employee' }).click();

  await expect.poll(() => submittedTermination).toEqual({ effective_date: today, last_worked_on: today });
});

test('keeps the page inert until the final overlapping dialog closes', async ({ page }) => {
  await mockApplicationShell(page);
  await mockEmployeeFormDependencies(page);
  const employee: Employee = {
    ...migratedEmployee('complete'),
    hire_date: null,
    current_work_profile: null,
  };
  await page.route('**/api/v1/admin/employees/900', (route) => fulfillJson(route, { data: employee }));

  await page.goto(seededEmployeeEditPath);
  const terminationTrigger = page.getByRole('button', { name: 'Terminate Employee' });
  await terminationTrigger.click();
  const terminationDialog = page.locator('[role="dialog"]').filter({ hasText: 'Terminate Migrated' });
  await expect(terminationDialog).toBeVisible();

  await page.locator('button').filter({ hasText: 'Set up profile' }).evaluate((button: HTMLButtonElement) => button.click());
  const profileDialog = page.getByRole('dialog', { name: 'Confirm a new salary work profile' });
  await expect(profileDialog).toBeVisible();
  await expect.poll(() => terminationDialog.evaluate((dialog) => dialog.closest('[data-dialog-portal]')?.hasAttribute('inert'))).toBe(true);
  await expect(page.locator('#root')).toHaveAttribute('inert', '');

  await terminationDialog.getByRole('button', { name: 'Cancel', includeHidden: true }).evaluate((button: HTMLButtonElement) => button.click());
  await expect(terminationDialog).toHaveCount(0);
  await expect(profileDialog).toBeVisible();
  await expect(page.locator('#root')).toHaveAttribute('inert', '');

  await profileDialog.getByRole('button', { name: 'Cancel' }).click();
  await expect(profileDialog).not.toBeVisible();
  await expect(page.locator('#root')).not.toHaveAttribute('inert');
  await expect(terminationTrigger).toBeFocused();
});

test('returns focus to a lower dialog when its child dialog closes', async ({ page }) => {
  await mockApplicationShell(page);
  await mockEmployeeFormDependencies(page);
  const employee: Employee = {
    ...migratedEmployee('complete'),
    hire_date: null,
    current_work_profile: null,
  };
  await page.route('**/api/v1/admin/employees/900', (route) => fulfillJson(route, { data: employee }));

  await page.goto(seededEmployeeEditPath);
  await page.getByRole('button', { name: 'Terminate Employee' }).click();
  const terminationDialog = page.getByRole('dialog', { name: /Terminate Migrated/ });
  await expect(terminationDialog).toBeVisible();
  await page.evaluate(() => {
    const realTrigger = Array.from(document.querySelectorAll('button')).find((button) => button.textContent?.includes('Set up profile'));
    const lowerDialog = document.querySelector<HTMLElement>('[role="dialog"]');
    if (!realTrigger || !lowerDialog) throw new Error('Nested dialog test controls were not found');
    const nestedTrigger = document.createElement('button');
    nestedTrigger.id = 'nested-profile-trigger';
    nestedTrigger.textContent = 'Open work profile';
    nestedTrigger.addEventListener('click', () => realTrigger.click());
    lowerDialog.appendChild(nestedTrigger);
    nestedTrigger.focus();
    nestedTrigger.click();
  });

  const profileDialog = page.getByRole('dialog', { name: 'Confirm a new salary work profile' });
  await expect(profileDialog).toBeVisible();
  await profileDialog.getByRole('button', { name: 'Cancel' }).click();

  await expect(profileDialog).not.toBeVisible();
  await expect(terminationDialog).toBeVisible();
  await expect(page.locator('#nested-profile-trigger')).toBeFocused();
  await terminationDialog.getByRole('button', { name: 'Cancel' }).click();
});

test('uses today without an invented minimum when reactivating a migrated employee with no known dates', async ({ page }) => {
  await mockApplicationShell(page);
  await mockEmployeeFormDependencies(page);
  const employee = {
    ...migratedEmployee('complete'),
    hire_date: null,
    status: 'terminated',
    termination_date: null,
  };
  let submittedReactivation: Record<string, unknown> | undefined;
  await page.route('**/api/v1/admin/employees/900', (route) => fulfillJson(route, { data: employee }));
  await page.route('**/api/v1/admin/employees/900/reactivate', async (route) => {
    submittedReactivation = (await route.request().postDataJSON()).reactivation;
    await fulfillJson(route, { data: { ...employee, status: 'active' } });
  });

  await page.goto(seededEmployeeEditPath);
  const today = await browserToday(page);
  await page.getByRole('button', { name: 'Reactivate' }).click();
  const dialog = page.getByRole('dialog', { name: /Reactivate Migrated/ });
  const effectiveDate = dialog.locator('input[type="date"]');
  await expect(effectiveDate).toHaveValue(today);
  await expect(effectiveDate).not.toHaveAttribute('min');
  await dialog.getByRole('button', { name: 'Reactivate employee' }).click();

  await expect.poll(() => submittedReactivation).toEqual({ effective_date: today });
});

async function expectMigratedSalaryProfileStartsToday(page: Page, expectedToday?: string): Promise<void> {
  await mockApplicationShell(page);
  await mockEmployeeFormDependencies(page);
  const employee = {
    ...migratedEmployee('complete'),
    hire_date: null,
    current_work_profile: null,
  };
  let submittedProfile: Record<string, unknown> | undefined;
  await page.route('**/api/v1/admin/employees/900', (route) => fulfillJson(route, { data: employee }));
  await page.route('**/api/v1/admin/employees/900/work_profiles', async (route) => {
    submittedProfile = (await route.request().postDataJSON()).work_profile;
    await fulfillJson(route, { data: { id: 77, ...submittedProfile } });
  });

  await page.goto(seededEmployeeEditPath);
  const today = await guamToday(page);
  if (expectedToday) expect(today).toBe(expectedToday);
  await page.getByRole('button', { name: 'Set up profile' }).click();
  const dialog = page.getByRole('dialog', { name: 'Confirm a new salary work profile' });
  const effectiveDate = dialog.locator('input[type="date"]').first();
  await expect(effectiveDate).toHaveValue(today);
  await expect(effectiveDate).not.toHaveAttribute('min');
  await dialog.locator('select').filter({ has: page.locator('option[value="nonexempt"]') }).selectOption('nonexempt');
  await dialog.getByPlaceholder('Example: Employment agreement confirms the weekly salary covers 45 straight-time hours.').fill('Confirmed by the employer for migration.');
  await dialog.getByRole('button', { name: 'Confirm new profile' }).click();

  await expect.poll(() => submittedProfile?.effective_on).toBe(today);
  expect(submittedProfile?.pay_basis).toBe('salary');
  expect(submittedProfile?.overtime_status).toBe('nonexempt');
}

test('initializes a migrated salary work profile today without inventing a hire-date minimum', async ({ page }) => {
  await expectMigratedSalaryProfileStartsToday(page);
});

test.describe('when the browser date is a day behind Guam', () => {
  test.use({ timezoneId: 'UTC' });

  test('initializes a migrated salary work profile on the Guam date, not the browser date', async ({ page }) => {
    // 15:00 UTC on Dec 24 is 01:00 on Dec 25 in Guam.
    await page.clock.setFixedTime(new Date('2026-12-24T15:00:00Z'));
    await expectMigratedSalaryProfileStartsToday(page, '2026-12-25');
    expect(await browserToday(page)).toBe('2026-12-24');
  });
});

test('keeps every historical batch reachable with simple pagination', async ({ page }) => {
  await mockApplicationShell(page);
  const allBatches = Array.from({ length: 51 }, (_, index) => batch(51 - index));

  await page.route('**/api/v1/admin/historical_imports?**', async (route) => {
    const requestedPage = Number(new URL(route.request().url()).searchParams.get('page') || '1');
    const data = requestedPage === 1 ? allBatches.slice(0, 50) : allBatches.slice(50);
    await fulfillJson(route, {
      data,
      meta: { current_page: requestedPage, total_pages: 2, total_count: 51, per_page: 50, archive },
    });
  });
  await page.route('**/api/v1/admin/historical_imports/*?**', async (route) => {
    const id = Number(new URL(route.request().url()).pathname.split('/').pop());
    await fulfillJson(route, {
      data: detail(id),
      meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
    });
  });

  await page.goto('/historical-payroll');
  await expect(page.getByRole('heading', { name: 'Import old payroll' })).toBeVisible();
  await expect(page.getByText('Batch page 1 of 2 · 51 total')).toBeVisible();
  await expect(page.locator('#historical-batch option')).toHaveCount(50);

  await page.getByRole('button', { name: 'Next batch page' }).click();

  await expect(page.getByText('Batch page 2 of 2 · 51 total')).toBeVisible();
  await expect(page.locator('#historical-batch option')).toHaveCount(1);
  await expect(page.locator('#historical-batch')).toHaveValue('1');
  await expect(page.getByRole('heading', { name: 'Batch 1' })).toBeVisible();
  await expect(page.getByText('No evidence inventory is attached')).toBeVisible();
});

test('drives the upload control from the registered provider contract', async ({ page }) => {
  await mockApplicationShell(page);
  const limitedUploadProvider = { ...quickbooksProvider, max_file_bytes: 4, max_bundle_bytes: 6 };
  await page.route('**/api/v1/admin/historical_imports?**', (route) => fulfillJson(route, {
    data: [],
    meta: {
      current_page: 1,
      total_pages: 0,
      total_count: 0,
      per_page: 50,
      archive,
      import_providers: [limitedUploadProvider],
    },
  }));

  await page.goto('/historical-payroll');

  await expect(page.locator('#historical-import-provider')).toHaveValue('quickbooks_online');
  await expect(page.locator('#historical-import-provider option')).toHaveText('QuickBooks Online Payroll');
  await expect(page.getByText('Importer quickbooks-online-payroll-v5')).toBeVisible();
  const fileInput = page.locator('input[type="file"]');
  await expect(fileInput).toHaveAttribute('accept', '.xls,.xlsx,.pdf,.jpg,.jpeg,.png');
  await expect(page.getByText('XLS, XLSX, PDF, JPG, JPEG, PNG · up to 75 files')).toBeVisible();

  await fileInput.setInputFiles({ name: 'too-large.xls', mimeType: 'application/vnd.ms-excel', buffer: Buffer.from('12345') });
  await expect(page.getByRole('alert')).toContainText('Each QuickBooks Online Payroll file must be 4 B or smaller.');
  await fileInput.setInputFiles([
    { name: 'part-one.xls', mimeType: 'application/vnd.ms-excel', buffer: Buffer.from('1234') },
    { name: 'part-two.xls', mimeType: 'application/vnd.ms-excel', buffer: Buffer.from('5678') },
  ]);
  await expect(page.getByRole('alert')).toContainText('The QuickBooks Online Payroll selection must be 6 B or smaller.');

  const validFile = { name: 'valid.xls', mimeType: 'application/vnd.ms-excel', buffer: Buffer.from('1234') };
  await fileInput.setInputFiles(validFile);
  await expect(page.getByText('1 file selected')).toBeVisible();
  await page.getByRole('button', { name: 'Refresh' }).click();
  await expect(page.getByText('No files selected')).toBeVisible();
  await expect.poll(() => fileInput.evaluate((input: HTMLInputElement) => input.files?.length)).toBe(0);
  await fileInput.setInputFiles(validFile);
  await expect(page.getByText('1 file selected')).toBeVisible();
});

test('hides downstream workflows the selected provider has not enabled', async ({ page }) => {
  await mockApplicationShell(page);
  const limitedProvider: HistoricalImportProvider = {
    ...quickbooksProvider,
    capabilities: { ...quickbooksProvider.capabilities, client_bootstrap: false, ytd_bridge: false },
  };
  const lockedBatch = { ...batch(1), status: 'locked' as const };
  await page.route('**/api/v1/admin/historical_imports?**', (route) => fulfillJson(route, {
    data: [lockedBatch],
    meta: {
      current_page: 1,
      total_pages: 1,
      total_count: 1,
      per_page: 50,
      archive,
      import_providers: [limitedProvider],
    },
  }));
  await page.route('**/api/v1/admin/historical_imports/1?**', (route) => fulfillJson(route, {
    data: { ...detail(1), status: 'locked' },
    meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
  }));

  await page.goto('/historical-payroll');

  await expect(page.getByRole('heading', { name: 'Batch 1' })).toBeVisible();
  await expect(page.getByText('Prepare this clean client for its next payroll')).toHaveCount(0);
  await expect(page.getByTestId('historical-ytd-bridge-card')).toHaveCount(0);
  await expect(page.getByText('Prove the archive works without QuickBooks Online Payroll')).toBeVisible();
});

test('hides the previous batch while a newly selected batch detail is delayed', async ({ page }) => {
  await mockApplicationShell(page);
  const sourceWorker: MockWorker = {
    id: 200,
    source_name: 'Previous Batch Worker',
    source_status: 'inactive',
    hire_date: '2024-01-01',
    employee_id: null,
    employee_name: null,
    mapping_status: 'needs_review',
    match_method: null,
    match_confidence: null,
  };
  let releaseNextDetail: (() => void) | undefined;
  const nextDetailGate = new Promise<void>((resolve) => { releaseNextDetail = resolve; });

  await page.route('**/api/v1/admin/historical_imports?**', (route) => fulfillJson(route, {
    data: [batch(2, [sourceWorker]), batch(1)],
    meta: { current_page: 1, total_pages: 1, total_count: 2, per_page: 50, archive },
  }));
  await page.route('**/api/v1/admin/historical_imports/*?**', async (route) => {
    const id = Number(new URL(route.request().url()).pathname.split('/').pop());
    if (id === 1) await nextDetailGate;
    await fulfillJson(route, {
      data: detail(id, id === 2 ? [sourceWorker] : []),
      meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
    });
  });

  await page.goto('/historical-payroll');
  await expect(page.locator('#migration-review table').getByText('Previous Batch Worker')).toBeVisible();
  await page.locator('#historical-batch').selectOption('1');

  await expect(page.getByText('Previous Batch Worker')).toHaveCount(0);
  await expect(page.getByRole('heading', { name: 'Batch 2' })).toHaveCount(0);
  await expect(page.getByRole('heading', { name: 'Loading selected source history…' })).toBeVisible();
  await expect(page.getByRole('status')).toContainText('Loading selected batch details…');
  releaseNextDetail?.();
  await expect(page.getByRole('heading', { name: 'Batch 1' })).toBeVisible();
});

test('never lets a completed worker mapping replace a newly selected batch', async ({ page }) => {
  await mockApplicationShell(page);
  const sourceWorker: MockWorker = {
    id: 200,
    source_name: 'Source Worker',
    source_status: 'inactive',
    hire_date: '2024-01-01',
    employee_id: null,
    employee_name: null,
    mapping_status: 'needs_review',
    match_method: null,
    match_confidence: null,
  };
  let releaseMapping: (() => void) | undefined;
  const mappingGate = new Promise<void>((resolve) => { releaseMapping = resolve; });
  const detailRequests: number[] = [];

  await page.route('**/api/v1/admin/historical_imports?**', (route) => fulfillJson(route, {
    data: [batch(2, [sourceWorker]), batch(1)],
    meta: { current_page: 1, total_pages: 1, total_count: 2, per_page: 50, archive },
  }));
  await page.route('**/api/v1/admin/historical_imports/2/workers/200', async (route) => {
    await mappingGate;
    await fulfillJson(route, { data: { ...sourceWorker, employee_id: 900, mapping_status: 'manual_match' } });
  });
  await page.route('**/api/v1/admin/historical_imports/*?**', async (route) => {
    const id = Number(new URL(route.request().url()).pathname.split('/').pop());
    detailRequests.push(id);
    await fulfillJson(route, {
      data: detail(id, id === 2 ? [sourceWorker] : []),
      meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
    });
  });

  await page.goto('/historical-payroll');
  const batchSelector = page.locator('#historical-batch');
  const workerDisposition = page.getByRole('combobox', { name: 'Disposition for Source Worker' });
  await expect(workerDisposition).toBeVisible();

  await workerDisposition.selectOption('900');
  await expect(batchSelector).toBeDisabled();

  // Mapping intentionally disables this control. Bypass it only to simulate an
  // external company/context selection change while the request is still pending.
  await batchSelector.evaluate((node) => {
    const select = node as HTMLSelectElement;
    select.disabled = false;
    select.value = '1';
    select.dispatchEvent(new Event('change', { bubbles: true }));
  });
  await expect(page.getByRole('heading', { name: 'Batch 1' })).toBeVisible();
  await expect(page.getByText('Source Worker')).toHaveCount(0);

  releaseMapping?.();
  await expect(batchSelector).toBeEnabled();
  await expect(page.getByRole('heading', { name: 'Batch 1' })).toBeVisible();
  await expect.poll(() => detailRequests.filter((id) => id === 2).length).toBe(1);
});

test('never lets a cancelled verification poll restore the previous batch', async ({ page }) => {
  await mockApplicationShell(page);
  const pendingBatch: HistoricalImportDetail = {
    ...detail(1),
    status: 'applied',
    cutover_review: pendingCutoverReview(),
  };
  const otherBatch: HistoricalImportDetail = {
    ...detail(2),
    status: 'applied',
    cutover_review: null,
  };
  const verifiedBatch: HistoricalImportDetail = {
    ...pendingBatch,
    cutover_review: cutoverReview('verified', false),
  };
  let pollingEnabled = false;
  let heldRefresh = false;
  let fulfilledInitialDetailResponseCount = 0;
  let releasePoll: (() => void) | undefined;
  let markPollStarted: (() => void) | undefined;
  let markHeldRefreshCompleted: (() => void) | undefined;
  const pollGate = new Promise<void>((resolve) => { releasePoll = resolve; });
  const pollStarted = new Promise<void>((resolve) => { markPollStarted = resolve; });
  const heldRefreshCompleted = new Promise<void>((resolve) => { markHeldRefreshCompleted = resolve; });

  await page.route('**/api/v1/admin/historical_imports?**', async (route) => {
    // Gate the actual verification refresh after initial loading, rather than
    // assuming its ordinal among StrictMode/startup requests.
    const shouldHold = pollingEnabled && !heldRefresh;
    if (shouldHold) {
      heldRefresh = true;
      markPollStarted?.();
      await pollGate;
    }
    await fulfillJson(route, {
      data: [withoutCutoverEvidence(heldRefresh ? verifiedBatch : pendingBatch), withoutDetailCollections(otherBatch)],
      meta: { current_page: 1, total_pages: 1, total_count: 2, per_page: 50, archive },
    });
    if (shouldHold) markHeldRefreshCompleted?.();
  });
  await page.route('**/api/v1/admin/historical_imports/*?**', async (route) => {
    const id = Number(new URL(route.request().url()).pathname.split('/').pop());
    const isInitialPendingDetail = id === 1 && !pollingEnabled;
    await fulfillJson(route, {
      data: id === 1 ? (pollingEnabled ? verifiedBatch : pendingBatch) : otherBatch,
      meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
    });
    if (isInitialPendingDetail) fulfilledInitialDetailResponseCount += 1;
  });

  await page.goto('/historical-payroll');
  const batchSelector = page.locator('#historical-batch');
  await expect(batchSelector).toHaveValue('1');
  // Selection comes from the list before the detail request settles. Wait for
  // the pending detail before enabling the verified polling response so that
  // an initial request cannot consume it and prevent the poll from starting.
  await expect(page.getByText('Comparing the retained source with the archive', { exact: true })).toBeVisible();
  await expect.poll(() => fulfilledInitialDetailResponseCount).toBeGreaterThanOrEqual(1);
  pollingEnabled = true;
  await pollStarted;

  await batchSelector.selectOption('2');
  await expect(page.getByRole('heading', { name: 'Batch 2' })).toBeVisible();
  releasePoll?.();

  await heldRefreshCompleted;
  await page.evaluate(() => new Promise<void>((resolve) => {
    requestAnimationFrame(() => requestAnimationFrame(() => resolve()));
  }));
  await expect(batchSelector).toHaveValue('2');
  await expect(page.getByRole('heading', { name: 'Batch 2' })).toBeVisible();
});

test('never lets a completed employee-preparation poll restore a batch the user left', async ({ page }) => {
  await mockApplicationShell(page);
  const pending: HistoricalImportDetail = {
    ...detail(1),
    client_bootstrap: clientBootstrap('pending'),
  };
  let detailRequests = 0;
  let reloadStarted = false;
  let releaseReload: (() => void) | undefined;
  const reloadGate = new Promise<void>((resolve) => { releaseReload = resolve; });

  await page.route('**/api/v1/admin/historical_imports/1?**', async (route) => {
    detailRequests += 1;
    await fulfillJson(route, {
      data: detailRequests === 1 ? pending : { ...pending, client_bootstrap: clientBootstrap('applied') },
      meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
    });
  });
  await page.route('**/api/v1/admin/historical_imports/2?**', (route) => fulfillJson(route, {
    data: detail(2),
    meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
  }));
  await page.route('**/api/v1/admin/historical_imports?**', async (route) => {
    if (detailRequests >= 2) {
      reloadStarted = true;
      await reloadGate;
    }
    await fulfillJson(route, {
      data: [withoutDetailCollections(pending), batch(2)],
      meta: { current_page: 1, total_pages: 1, total_count: 2, per_page: 50, archive },
    });
  });

  await page.goto('/historical-payroll');
  const batchSelector = page.locator('#historical-batch');
  await expect(batchSelector).toHaveValue('1');
  await expect.poll(() => reloadStarted).toBe(true);

  await batchSelector.selectOption('2');
  await expect(page.getByRole('heading', { name: 'Batch 2' })).toBeVisible();
  releaseReload?.();

  await expect(batchSelector).toHaveValue('2');
  await expect(page.getByRole('heading', { name: 'Batch 2' })).toBeVisible();
});

test('makes failed preparation retryable while pending recovery stays safely in progress', async ({ page }) => {
  await mockApplicationShell(page);
  const failed: HistoricalImportDetail = {
    ...detail(1),
    client_bootstrap: clientBootstrap('failed', true),
  };
  const recovering: HistoricalImportDetail = {
    ...detail(2),
    client_bootstrap: clientBootstrap('pending'),
  };

  await page.route('**/api/v1/admin/historical_imports?**', (route) => fulfillJson(route, {
    data: [withoutDetailCollections(failed), withoutDetailCollections(recovering)],
    meta: { current_page: 1, total_pages: 1, total_count: 2, per_page: 50, archive },
  }));
  await page.route('**/api/v1/admin/historical_imports/*?**', (route) => {
    const id = Number(new URL(route.request().url()).pathname.split('/').pop());
    return fulfillJson(route, {
      data: id === 1 ? failed : recovering,
      meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
    });
  });

  await page.goto('/historical-payroll');
  await expect(page.getByText('Preparation failed')).toBeVisible();
  await expect(page.getByText('Employee preparation could not be completed. Review the current setup preview and try again.')).toBeVisible();
  await expect(page.getByRole('button', { name: 'Refresh preview' })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Try again' })).toBeVisible();

  await page.locator('#historical-batch').selectOption('2');
  await expect(page.getByText('Preparing employees')).toBeVisible();
  await expect(page.getByText('Creating employee records…')).toBeVisible();
  await expect(page.getByRole('button', { name: 'Try again' })).toHaveCount(0);
});

test('keeps checking verification status after a temporary refresh failure', async ({ page }) => {
  await mockApplicationShell(page);
  const pendingBatch: HistoricalImportDetail = {
    ...detail(1),
    status: 'applied',
    cutover_review: pendingCutoverReview(),
  };
  const verifiedBatch: HistoricalImportDetail = {
    ...pendingBatch,
    cutover_review: cutoverReview('verified', false),
  };
  let detailRequestCount = 0;
  let fulfilledDetailResponseCount = 0;
  let failNextDetailRequest = false;
  let pollFailureCount = 0;
  let verificationComplete = false;
  let markPollFailed: (() => void) | undefined;
  const pollFailed = new Promise<void>((resolve) => { markPollFailed = resolve; });

  await page.route('**/api/v1/admin/historical_imports?**', async (route) => {
    await fulfillJson(route, {
      data: [withoutCutoverEvidence(verificationComplete ? verifiedBatch : pendingBatch)],
      meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 50, archive },
    });
  });
  await page.route('**/api/v1/admin/historical_imports/1?**', async (route) => {
    detailRequestCount += 1;
    if (failNextDetailRequest) {
      failNextDetailRequest = false;
      await fulfillJson(route, { error: 'Temporary status refresh failed.' }, 503);
      pollFailureCount += 1;
      markPollFailed?.();
      return;
    }
    if (pollFailureCount > 0) verificationComplete = true;
    await fulfillJson(route, {
      data: verificationComplete ? verifiedBatch : pendingBatch,
      meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
    });
    fulfilledDetailResponseCount += 1;
  });

  await page.goto('/historical-payroll');
  await expect(page.getByText('Comparing the retained source with the archive')).toBeVisible();
  await expect.poll(() => fulfilledDetailResponseCount).toBeGreaterThanOrEqual(1);
  failNextDetailRequest = true;
  await pollFailed;
  await expect(page.getByRole('alert')).toContainText('Temporary status refresh failed. Retrying automatically.');

  await expect(page.getByText('Checklist needed')).toBeVisible({ timeout: 10_000 });
  await expect(page.getByText('2/2', { exact: true })).toBeVisible();
  await expect(page.getByRole('alert')).toHaveCount(0);
  expect(detailRequestCount).toBeGreaterThanOrEqual(3);
});

test('shows a completed verification even when the batch-list refresh fails', async ({ page }) => {
  await mockApplicationShell(page);
  const pendingBatch: HistoricalImportDetail = {
    ...detail(1),
    status: 'applied',
    cutover_review: pendingCutoverReview(),
  };
  const verifiedBatch: HistoricalImportDetail = {
    ...pendingBatch,
    cutover_review: cutoverReview('verified', false),
  };
  let listRequestCount = 0;
  let detailRequestCount = 0;
  let terminalDetailReturned = false;

  await page.route('**/api/v1/admin/historical_imports?**', async (route) => {
    listRequestCount += 1;
    if (terminalDetailReturned) {
      await fulfillJson(route, { error: 'Temporary batch-list refresh failed.' }, 503);
      return;
    }
    await fulfillJson(route, {
      data: [withoutCutoverEvidence(pendingBatch)],
      meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 50, archive },
    });
  });
  await page.route('**/api/v1/admin/historical_imports/1?**', async (route) => {
    detailRequestCount += 1;
    terminalDetailReturned = detailRequestCount > 1;
    await fulfillJson(route, {
      data: terminalDetailReturned ? verifiedBatch : pendingBatch,
      meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
    });
  });

  await page.goto('/historical-payroll');
  await expect(page.getByText('Checklist needed')).toBeVisible({ timeout: 10_000 });
  await expect(page.getByText('2/2', { exact: true })).toBeVisible();
  expect(listRequestCount).toBeGreaterThanOrEqual(2);
});

test('makes retained source verification and exact download clear to an administrator', async ({ page }) => {
  await mockApplicationShell(page);
  const retainedDetail = detailWithVerifiedSource(1);

  await page.route('**/api/v1/admin/historical_imports?**', (route) => fulfillJson(route, {
    data: [retainedDetail],
    meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 50, archive },
  }));
  await page.route('**/api/v1/admin/historical_imports/1?**', (route) => fulfillJson(route, {
    data: retainedDetail,
    meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
  }));
  await page.route('**/api/v1/admin/historical_imports/1/verify_source_files', (route) => fulfillJson(route, {
    data: retainedDetail,
    meta: { all_verified: true },
  }));
  await page.route('**/api/v1/admin/historical_imports/1/source_files/700/download', (route) => route.fulfill({
    status: 200,
    contentType: 'application/vnd.ms-excel',
    headers: { 'Content-Disposition': 'attachment; filename="Payroll Details.xls"' },
    body: 'exact-source-bytes',
  }));
  await page.route('**/api/v1/admin/historical_imports/1/download_evidence_manifest', (route) => route.fulfill({
    status: 200,
    contentType: 'text/csv',
    headers: { 'Content-Disposition': 'attachment; filename="quickbooks_evidence_manifest.csv"' },
    body: 'Position,Source file,Report classification\n1,Source file 1,Payroll Details',
  }));

  await page.goto('/historical-payroll');
  await expect(page.locator('#migration-setup').getByText('1/1')).toBeVisible();
  await expect(page.locator('#migration-evidence table').getByText('Verified', { exact: true })).toBeVisible();
  await expect(page.getByRole('heading', { name: 'Evidence inventory' })).toBeVisible();
  await expect(page.locator('#migration-evidence table').getByText('Authoritative paycheck values')).toBeVisible();

  await page.getByRole('button', { name: 'Verify all files' }).click();
  await expect(page.getByText('Every retained QuickBooks source file matches its original SHA-256 fingerprint.')).toBeVisible();

  const download = page.waitForEvent('download');
  await page.locator('#migration-evidence table').getByRole('button', { name: 'Download original' }).click();
  await expect((await download).suggestedFilename()).toBe('Payroll Details.xls');
  await expect(page.getByText('Payroll Details.xls passed integrity verification and was downloaded.')).toBeVisible();

  const manifestDownload = page.waitForEvent('download');
  await page.getByRole('button', { name: 'Download evidence manifest' }).click();
  await expect((await manifestDownload).suggestedFilename()).toBe('quickbooks_evidence_manifest_batch_1.csv');
  await expect(page.getByText('The non-PII QuickBooks evidence manifest was downloaded.')).toBeVisible();
});

test('previews and creates a clean current-payroll roster after history is applied without running payroll', async ({ page }): Promise<void> => {
  await mockApplicationShell(page);
  let current: HistoricalImportDetail = { ...detailWithVerifiedSource(1), status: 'applied' };
  let rosterApplied = false;
  let employeeListRequests = 0;
  let bootstrapPolls = 0;
  let submittedAcknowledgement: unknown;

  await page.unroute('**/api/v1/companies');
  await page.unroute('**/api/v1/admin/employees**');
  await page.route('**/api/v1/companies', (route) => fulfillJson(route, {
    companies: [
      {
        id: 1,
        organization_id: 1,
        organization_name: 'Cornerstone Accounting',
        name: 'Historical Payroll Company',
        active: true,
        active_employees: rosterApplied ? 57 : 0,
        total_employees: rosterApplied ? 114 : 0,
        pay_frequency: 'biweekly',
        historical_payroll_enabled: true,
        client_capabilities: ['manage_client_configuration', 'manage_employee_status', 'manage_client_check_settings', 'manage_client_administration'],
      },
      {
        id: 2,
        organization_id: 1,
        organization_name: 'Cornerstone Accounting',
        name: 'Another Client',
        active: true,
        active_employees: 1,
        total_employees: 1,
        pay_frequency: 'biweekly',
        historical_payroll_enabled: false,
        client_capabilities: ['manage_client_configuration', 'manage_employee_status', 'manage_client_check_settings', 'manage_client_administration'],
      },
    ],
    can_manage_clients: true,
    can_view_client_management: true,
    can_switch_company: true,
    current_company_id: 1,
  }));
  await page.route('**/api/v1/admin/employees**', async (route) => {
    employeeListRequests += 1;
    await fulfillJson(route, {
      data: rosterApplied
        ? [{ id: 900, first_name: 'Imported', last_name: 'Employee', status: 'active' }]
        : [],
      meta: { current_page: 1, total_pages: rosterApplied ? 1 : 0, total_count: rosterApplied ? 1 : 0, per_page: 200 },
    });
  });

  await page.route('**/api/v1/admin/historical_imports/1/preview_client_bootstrap', async (route) => {
    current = { ...current, client_bootstrap: clientBootstrap() };
    await fulfillJson(route, { data: current.client_bootstrap });
  });
  await page.route('**/api/v1/admin/historical_imports/1/apply_client_bootstrap', async (route) => {
    submittedAcknowledgement = route.request().postDataJSON();
    current = { ...current, client_bootstrap: clientBootstrap('pending') };
    await fulfillJson(route, { data: withoutDetailCollections(current), meta: { enqueued: true } }, 202);
  });
  await page.route('**/api/v1/admin/historical_imports?**', (route) => fulfillJson(route, {
    data: [withoutDetailCollections(current)],
    meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 50, archive },
  }));
  await page.route('**/api/v1/admin/historical_imports/1?**', async (route) => {
    if (current.client_bootstrap?.status === 'pending') {
      bootstrapPolls += 1;
      rosterApplied = true;
      current = { ...current, client_bootstrap: clientBootstrap('applied') };
    }
    await fulfillJson(route, {
      data: current,
      meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
    });
  });

  await page.goto('/historical-payroll');
  await expect(page.getByRole('heading', { name: 'Prepare this clean client for its next payroll' })).toBeVisible();
  await expect(page.getByText('It makes no changes.')).toBeVisible();
  await expect(page.getByText(/suppresses the incorrect Nevada addresses/)).toBeVisible();

  await page.getByRole('button', { name: 'Preview current setup' }).click();
  await expect(page.getByText('Current employee and recurring-payroll setup is ready for review. No live records were created.')).toBeVisible();
  await expect(page.getByText('114', { exact: true })).toHaveCount(3);
  await expect(page.getByText(/placeholder deduction was intentionally not activated/)).toBeVisible();
  await expect(page.getByRole('button', { name: 'Create employee records' })).toBeEnabled();

  await page.getByRole('button', { name: 'Create employee records' }).click();
  const batchSelector = page.locator('#historical-batch');
  await expect(batchSelector).toBeDisabled();
  const confirm = page.getByRole('button', { name: 'Create employees' });
  await expect(confirm).toBeDisabled();
  await page.getByLabel('Type the confirmation exactly').fill('PREPARE CLEAN CLIENT EMPLOYEES');
  await expect(confirm).toBeEnabled();
  await confirm.click();

  await expect(page.getByText('Employee preparation started. This page will update automatically when every record is ready.')).toBeVisible();
  await expect(page.getByText('Every QuickBooks worker now has a live employee record. Historical payroll was not recalculated and no payroll was run.')).toBeVisible();
  await expect(page.getByText('Employees prepared')).toBeVisible();
  await expect(page.getByText(/Prepared .* by History Admin/)).toBeVisible();
  await expect(page.getByRole('button', { name: /Historical Payroll Company 57 employees/ })).toBeVisible();
  expect(bootstrapPolls).toBeGreaterThanOrEqual(1);
  expect(employeeListRequests).toBeGreaterThanOrEqual(2);
  expect(submittedAcknowledgement).toEqual({ acknowledgement: 'PREPARE CLEAN CLIENT EMPLOYEES' });
});

test('keeps a failed employee-preparation request visible above its open confirmation dialog', async ({ page }): Promise<void> => {
  await mockApplicationShell(page);
  const current: HistoricalImportDetail = {
    ...detailWithVerifiedSource(1),
    client_bootstrap: clientBootstrap(),
  };

  await page.route('**/api/v1/admin/historical_imports?**', (route) => fulfillJson(route, {
    data: [withoutDetailCollections(current)],
    meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 50, archive },
  }));
  await page.route('**/api/v1/admin/historical_imports/1?**', (route) => fulfillJson(route, {
    data: current,
    meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
  }));
  await page.route('**/api/v1/admin/historical_imports/1/apply_client_bootstrap', (route) => fulfillJson(route, {
    error: 'The clean-client preview changed. Refresh and review it again.',
    details: {},
  }, 422));

  await page.goto('/historical-payroll');
  await page.getByRole('button', { name: 'Create employee records' }).click();
  const dialog = page.getByRole('dialog', { name: 'Create this client’s employee records?' });
  await expect(dialog).toHaveAttribute('aria-labelledby', 'client-bootstrap-confirmation-title');
  await dialog.getByLabel('Type the confirmation exactly').fill('PREPARE CLEAN CLIENT EMPLOYEES');
  await dialog.getByRole('button', { name: 'Create employees' }).click();

  await expect(dialog).toBeVisible();
  await expect(page.locator('[data-feedback-portal] [role=alert]')).toContainText('The clean-client preview changed. Refresh and review it again.');
});

test('previews and activates exact historical YTD before the first live payroll', async ({ page }): Promise<void> => {
  await mockApplicationShell(page);
  let current: HistoricalImportDetail = {
    ...detailWithVerifiedSource(1),
    status: 'locked',
    client_bootstrap: clientBootstrap('applied'),
    cutover_review: cutoverReview('approved', true),
    tax_wage_reconciliation: { passed: true, report_count: 15, checks: [], errors: [] },
    ytd_bridge: null,
  };
  let submittedAcknowledgement: unknown;

  await page.route('**/api/v1/admin/historical_imports/1/preview_ytd_bridge', async (route) => {
    current = { ...current, ytd_bridge: ytdBridge() };
    await fulfillJson(route, { data: current.ytd_bridge });
  });
  await page.route('**/api/v1/admin/historical_imports/1/apply_ytd_bridge', async (route) => {
    submittedAcknowledgement = route.request().postDataJSON();
    current = { ...current, ytd_bridge: ytdBridge('applied') };
    await fulfillJson(route, { data: withoutDetailCollections(current) });
  });
  await page.route('**/api/v1/admin/historical_imports?**', (route) => fulfillJson(route, {
    data: [withoutDetailCollections(current)],
    meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 50, archive: acceptedArchive },
  }));
  await page.route('**/api/v1/admin/historical_imports/1?**', (route) => fulfillJson(route, {
    data: current,
    meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
  }));
  await page.route('**/api/v1/admin/historical_reports/**', (route) => fulfillJson(route, {
    data: historicalReport('register'),
    meta: { current_page: 1, total_pages: 1, total_count: 2, per_page: 50 },
  }));
  await page.goto('/historical-payroll');
  await expect(page.getByRole('heading', { name: 'Carry verified history into the next payroll' })).toBeVisible();
  await page.getByRole('button', { name: 'Prepare YTD preview' }).click();
  await expect(page.getByText('Historical YTD opening balances match the retained QuickBooks tax and wage reports. No live payroll was changed.')).toBeVisible();
  await expect(page.getByText('Every tax and wage total matches to the cent')).toBeVisible();
  await expect(page.getByText('This bridge carries retained QuickBooks balances into future YTD calculations.')).toBeVisible();
  await expect(page.getByText('$4,766,581.41')).toBeVisible();

  await page.getByRole('button', { name: 'Activate historical YTD' }).click();
  const dialog = page.getByRole('dialog', { name: 'Activate verified historical YTD?' });
  const confirm = dialog.getByRole('button', { name: 'Activate historical YTD' });
  await expect(confirm).toBeDisabled();
  await dialog.getByLabel('Type the confirmation exactly').fill('ACTIVATE VERIFIED HISTORICAL YTD');
  await expect(confirm).toBeEnabled();
  await confirm.click();

  await expect(page.getByText('Historical YTD is active. The next live payroll will start after the imported boundary and use the verified balances for YTD and tax caps.')).toBeVisible();
  await expect(page.getByText(/Active .* by History Admin/)).toBeVisible();
  await expect(page.getByText('Accepted source limitations in these active balances')).toBeVisible();
  expect(submittedAcknowledgement).toEqual({ acknowledgement: 'ACTIVATE VERIFIED HISTORICAL YTD' });
});

test('keeps a failed historical YTD activation reviewable and ready to retry', async ({ page }): Promise<void> => {
  await mockApplicationShell(page);
  const current: HistoricalImportDetail = {
    ...detailWithVerifiedSource(1),
    status: 'locked',
    client_bootstrap: clientBootstrap('applied'),
    cutover_review: cutoverReview('approved', true),
    tax_wage_reconciliation: { passed: true, report_count: 15, checks: [], errors: [] },
    ytd_bridge: ytdBridge(),
  };

  await page.route('**/api/v1/admin/historical_imports/1/apply_ytd_bridge', (route) => fulfillJson(route, {
    error: 'The historical YTD preview changed. Build a new preview and review it again.',
    details: {},
  }, 422));
  await page.route('**/api/v1/admin/historical_imports?**', (route) => fulfillJson(route, {
    data: [withoutDetailCollections(current)],
    meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 50, archive: acceptedArchive },
  }));
  await page.route('**/api/v1/admin/historical_imports/1?**', (route) => fulfillJson(route, {
    data: current,
    meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
  }));
  await page.route('**/api/v1/admin/historical_reports/**', (route) => fulfillJson(route, {
    data: historicalReport('register'),
    meta: { current_page: 1, total_pages: 1, total_count: 2, per_page: 50 },
  }));

  await page.goto('/historical-payroll');
  await page.getByRole('button', { name: 'Activate historical YTD' }).click();
  const dialog = page.getByRole('dialog', { name: 'Activate verified historical YTD?' });
  const acknowledgement = dialog.getByLabel('Type the confirmation exactly');
  await acknowledgement.fill('ACTIVATE VERIFIED HISTORICAL YTD');
  await dialog.getByRole('button', { name: 'Activate historical YTD' }).click();

  await expect(dialog).toBeVisible();
  await expect(page.locator('[data-feedback-portal] [role=alert]')).toContainText('The historical YTD preview changed. Build a new preview and review it again.');
  await expect(acknowledgement).toHaveValue('ACTIVATE VERIFIED HISTORICAL YTD');
});

test('shows reconciliation failures and withholds YTD activation', async ({ page }): Promise<void> => {
  await mockApplicationShell(page);
  const reconciliationError = '2026 Social Security taxable wages do not reconcile after employee allocation';
  const current: HistoricalImportDetail = {
    ...detailWithVerifiedSource(1),
    status: 'locked',
    client_bootstrap: clientBootstrap('applied'),
    cutover_review: cutoverReview('approved', true),
    tax_wage_reconciliation: { passed: true, report_count: 15, checks: [], errors: [] },
    ytd_bridge: ytdBridge('previewed', [reconciliationError]),
  };

  await page.route('**/api/v1/admin/historical_imports?**', (route) => fulfillJson(route, {
    data: [withoutDetailCollections(current)],
    meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 50, archive: acceptedArchive },
  }));
  await page.route('**/api/v1/admin/historical_imports/1?**', (route) => fulfillJson(route, {
    data: current,
    meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
  }));
  await page.route('**/api/v1/admin/historical_reports/**', (route) => fulfillJson(route, {
    data: historicalReport('register'),
    meta: { current_page: 1, total_pages: 1, total_count: 2, per_page: 50 },
  }));

  await page.goto('/historical-payroll');

  const bridgeCard = page.getByTestId('historical-ytd-bridge-card');
  await expect(bridgeCard.getByText('Blocked', { exact: true })).toBeVisible();
  await expect(page.getByText('The opening balances do not reconcile')).toBeVisible();
  await expect(bridgeCard.getByRole('alert')).toContainText(reconciliationError);
  await expect(page.getByRole('button', { name: 'Activate historical YTD' })).toHaveCount(0);
});

test('binds YTD activation to the batch reviewed in the confirmation dialog', async ({ page }): Promise<void> => {
  await mockApplicationShell(page);
  const readyDetail = (id: number): HistoricalImportDetail => ({
    ...detailWithVerifiedSource(id),
    status: 'locked',
    client_bootstrap: clientBootstrap('applied'),
    cutover_review: cutoverReview('approved', true),
    tax_wage_reconciliation: { passed: true, report_count: 15, checks: [], errors: [] },
    ytd_bridge: ytdBridge(),
  });
  const details = new Map([[1, readyDetail(1)], [2, readyDetail(2)]]);

  await page.route('**/api/v1/admin/historical_imports?**', (route) => fulfillJson(route, {
    data: [...details.values()].map(withoutDetailCollections),
    meta: { current_page: 1, total_pages: 1, total_count: 2, per_page: 50, archive: acceptedArchive },
  }));
  await page.route('**/api/v1/admin/historical_imports/*/apply_ytd_bridge', async (route) => {
    await fulfillJson(route, { data: withoutDetailCollections(details.get(1)!) });
  });
  await page.route('**/api/v1/admin/historical_imports/*?**', (route) => {
    const id = Number(new URL(route.request().url()).pathname.split('/').pop());
    return fulfillJson(route, {
      data: details.get(id),
      meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
    });
  });
  await page.route('**/api/v1/admin/historical_reports/**', (route) => fulfillJson(route, {
    data: historicalReport('register'),
    meta: { current_page: 1, total_pages: 1, total_count: 2, per_page: 50 },
  }));

  await page.goto('/historical-payroll');
  const batchSelector = page.locator('#historical-batch');
  await expect(batchSelector).toHaveValue('1');
  await page.getByRole('button', { name: 'Activate historical YTD' }).click();
  await expect(batchSelector).toBeDisabled();

  // Simulate an unexpected external context change even though the normal UI
  // keeps the selector disabled while this consequential dialog is open.
  await batchSelector.evaluate((node) => {
    const select = node as HTMLSelectElement;
    select.disabled = false;
    select.value = '2';
    select.dispatchEvent(new Event('change', { bubbles: true }));
  });
  await expect(batchSelector).toHaveValue('2');
  await expect(page.getByTestId('historical-ytd-bridge-card')).toContainText('Ready to activate');

  const dialog = page.getByRole('dialog', { name: 'Activate verified historical YTD?' });
  await dialog.getByLabel('Type the confirmation exactly').fill('ACTIVATE VERIFIED HISTORICAL YTD');
  const activationButton = dialog.getByRole('button', { name: 'Activate historical YTD' });
  await expect(activationButton).toBeDisabled();
});

test('explains that employee preparation comes before the historical YTD preview', async ({ page }): Promise<void> => {
  await mockApplicationShell(page);
  const current: HistoricalImportDetail = {
    ...detailWithVerifiedSource(1),
    status: 'locked',
    client_bootstrap: clientBootstrap('previewed'),
    cutover_review: cutoverReview('approved', true),
    tax_wage_reconciliation: { passed: true, report_count: 15, checks: [], errors: [] },
    ytd_bridge: null,
  };

  await page.route('**/api/v1/admin/historical_imports?**', (route) => fulfillJson(route, {
    data: [withoutDetailCollections(current)],
    meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 50, archive: acceptedArchive },
  }));
  await page.route('**/api/v1/admin/historical_imports/1?**', (route) => fulfillJson(route, {
    data: current,
    meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
  }));
  await page.route('**/api/v1/admin/historical_reports/**', (route) => fulfillJson(route, {
    data: historicalReport('register'),
    meta: { current_page: 1, total_pages: 1, total_count: 2, per_page: 50 },
  }));

  await page.goto('/historical-payroll');

  await expect(page.getByText('Prepare this client’s employee records before building historical YTD.')).toBeVisible();
  await expect(page.getByRole('button', { name: 'Prepare YTD preview' })).toBeDisabled();
});

test('makes accepted QuickBooks history easy to filter, understand, and export', async ({ page }): Promise<void> => {
  await mockApplicationShell(page);
  const accepted = { ...detailWithVerifiedSource(1), status: 'locked' as const };
  const reportRequests: URL[] = [];

  await page.route('**/api/v1/admin/historical_imports?**', (route) => fulfillJson(route, {
    data: [accepted],
    meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 50, archive: acceptedArchive },
  }));
  await page.route('**/api/v1/admin/historical_imports/1?**', (route) => fulfillJson(route, {
    data: accepted,
    meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
  }));
  await page.route('**/api/v1/admin/historical_reports/**', async (route): Promise<void> => {
    const url = new URL(route.request().url());
    const parts = url.pathname.split('/');
    const reportType = parts.at(-1) as HistoricalReportType;
    const extension = parts.at(-1);
    if (extension === 'csv' || extension === 'xlsx' || extension === 'pdf') {
      await route.fulfill({
        status: 200,
        contentType: extension === 'pdf' ? 'application/pdf' : extension === 'csv' ? 'text/csv' : 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
        headers: { 'Content-Disposition': `attachment; filename="historical_register.${extension}"` },
        body: extension === 'pdf' ? '%PDF-test' : extension === 'xlsx' ? 'PK-test' : 'Pay date,Employee',
      });
      return;
    }

    reportRequests.push(url);
    const report = historicalReport(reportType);
    if (reportType === 'taxes' && !url.searchParams.has('year') && !url.searchParams.has('worker_key')) {
      report.summary.row_count = 13_830;
    }
    await fulfillJson(route, {
      data: report,
      meta: { current_page: 1, total_pages: 1, total_count: 2, per_page: 50 },
    });
  });

  await page.goto('/historical-payroll');
  await expect(page.getByRole('heading', { name: 'Historical reports' })).toBeVisible();
  await expect(page.getByText('Authoritative QuickBooks snapshots — never recalculated by Cornerstone Payroll')).toBeVisible();
  await expect(page.getByRole('cell', { name: 'Opening summary' })).toBeVisible();
  await expect(page.getByText(/not an individual pay period/)).toBeVisible();
  await expect(page.getByText('Evidence: 1 accepted source batch · 5 verified original files')).toBeVisible();

  const reportType = page.locator('#historical-report-type');
  await expect(reportType.locator('option[value="checks"]')).toHaveText('Paychecks');
  if (process.env.LOST_CHECK_SCREENSHOTS) {
    await reportType.selectOption('checks');
    await expect(page.getByRole('heading', { name: 'Historical Check & Payment History' })).toBeVisible();
    for (const width of [390, 1280]) {
      await page.setViewportSize({ width, height: 844 });
      await reportType.scrollIntoViewIfNeeded();
      await page.screenshot({ path: `${process.env.LOST_CHECK_SCREENSHOTS}/historical-paychecks-report-${width}.png`, animations: 'disabled' });
    }
    await page.setViewportSize({ width: 1280, height: 844 });
  }

  await page.locator('#historical-report-type').selectOption('taxes');
  await expect(page.getByRole('heading', { name: 'Historical Tax Detail' })).toBeVisible();
  await expect(page.getByText('Excel and CSV are ready for this full report. Select a year or worker to make a readable PDF available.')).toBeVisible();
  await page.getByRole('button', { name: 'Export historical report' }).click();
  await expect(page.getByRole('menuitem', { name: /PDF/ })).toHaveCount(0);
  await page.keyboard.press('Escape');

  await page.locator('#historical-report-year').selectOption('2024');
  await page.locator('#historical-report-worker').selectOption('worker alice');
  await expect.poll(() => reportRequests.some((url) => url.searchParams.get('year') === '2024' && url.searchParams.get('worker_key') === 'worker alice')).toBe(true);
  await expect(page.getByText('Excel and CSV are ready for this full report.')).toHaveCount(0);

  await page.getByRole('button', { name: 'Export historical report' }).click();
  const download = page.waitForEvent('download');
  await page.getByRole('menuitem', { name: /Excel workbook/ }).click();
  await expect((await download).suggestedFilename()).toBe('historical-taxes.xlsx');
});

for (const width of [320, 390]) {
test(`shows historical report values and evidence actions on a ${width}px phone`, async ({ page }): Promise<void> => {
  await page.setViewportSize({ width, height: 844 });
  await mockApplicationShell(page);
  const openingPaycheck: HistoricalPaycheck = {
    id: 80, historical_pay_period_id: 10, historical_worker_id: 20,
    source_employee_name: 'Opening Summary Worker', pay_date: '2024-12-31',
    period_start: '2024-01-01', period_end: '2024-12-31', period_type: 'opening_summary',
    source_status: 'active', reconciliation_status: 'opening_summary',
    hours_total: '0', gross_pay: '2000', adjusted_gross: '2000',
    pretax_deductions: '0', employee_taxes: '400', federal_income_tax: '200',
    social_security_tax: '125', medicare_tax: '75', after_tax_deductions: '0',
    net_pay: '1600', employer_taxes: '200', employer_contributions: '0',
    total_payroll_cost: '2200', hours_breakdown: [], earnings_breakdown: [],
    pretax_deduction_breakdown: [], after_tax_deduction_breakdown: [],
    employee_tax_breakdown: [], employer_tax_breakdown: [], employer_contribution_breakdown: [],
  };
  const accepted = { ...detailWithVerifiedSource(1), status: 'locked' as const, paychecks: [openingPaycheck] };
  await page.route('**/api/v1/admin/historical_imports?**', (route) => fulfillJson(route, {
    data: [accepted],
    meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 50, archive: acceptedArchive },
  }));
  await page.route('**/api/v1/admin/historical_imports/1?**', (route) => fulfillJson(route, {
    data: accepted,
    meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
  }));
  await page.route('**/api/v1/admin/historical_reports/**', (route) => fulfillJson(route, {
    data: historicalReport('register'),
    meta: { current_page: 1, total_pages: 1, total_count: 2, per_page: 50 },
  }));

  await page.goto('/historical-payroll');

  await expect(page.getByText('All report values').first()).toBeVisible();
  await expect(page.getByText('Opening summary · Dec 31, 2024 · Check not provided')).toBeVisible();
  await expect(page.getByRole('table').filter({ hasText: 'Gross pay' })).toBeHidden();
  await expect(page.getByRole('button', { name: 'Download original' })).toBeVisible();
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
});
}

test('guides an administrator through the final no-QuickBooks cutover gate', async ({ page }): Promise<void> => {
  await mockApplicationShell(page);
  let current: HistoricalImportDetail = { ...detailWithVerifiedSource(1), status: 'applied', cutover_review: null };

  await page.route('**/api/v1/admin/historical_imports/1/verify_cutover', async (route) => {
    const pending = { ...current, cutover_review: pendingCutoverReview() };
    await fulfillJson(route, { data: withoutDetailCollections(pending), meta: { enqueued: true, status: 'pending' } }, 202);
    current = { ...current, cutover_review: cutoverReview('verified', false) };
  });
  await page.route('**/api/v1/admin/historical_imports/1/update_cutover_review', async (route) => {
    const payload = route.request().postDataJSON() as {
      exception_dispositions: Record<string, string>;
      attestations: Record<string, boolean>;
      approval_notes: string;
    };
    expect(payload.exception_dispositions['opening-summary']).toContain('Accepted');
    expect(Object.values(payload.attestations)).toEqual([true, true, true, true]);
    expect(payload.approval_notes).toBe('No remaining limitations.');
    current = { ...current, cutover_review: cutoverReview('verified', true) };
    await fulfillJson(route, { data: withoutDetailCollections(current) });
  });
  await page.route('**/api/v1/admin/historical_imports/1/download_cutover_evidence', (route) => route.fulfill({
    status: 200,
    contentType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    headers: { 'Content-Disposition': 'attachment; filename="quickbooks_cutover_evidence_batch_1.xlsx"' },
    body: 'PK-test',
  }));
  await page.route('**/api/v1/admin/historical_imports/1/approve_cutover', async (route) => {
    expect(route.request().postDataJSON()).toEqual({
      acknowledgement: 'I approve this verified QuickBooks history for lock and QuickBooks cutover.',
    });
    current = { ...current, cutover_review: cutoverReview('approved', true) };
    await fulfillJson(route, { data: withoutDetailCollections(current) });
  });
  await page.route('**/api/v1/admin/historical_imports?**', (route) => fulfillJson(route, {
    data: [withoutCutoverEvidence(current)],
    meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 50, archive: acceptedArchive },
  }));
  await page.route('**/api/v1/admin/historical_imports/1?**', (route) => fulfillJson(route, {
    data: current,
    meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
  }));

  await page.goto('/historical-payroll');
  await expect(page.getByRole('heading', { name: 'Prove the archive works without QuickBooks Online Payroll' })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Complete cutover review' })).toBeDisabled();

  await page.getByRole('button', { name: 'Run final verification' }).click();
  await expect(page.getByText('Final verification started. This page will update automatically')).toBeVisible();
  await expect(page.getByText('Comparing the retained source with the archive')).toBeVisible();
  await expect(page.getByText('2/2', { exact: true })).toBeVisible();
  await expect(page.getByText('Checklist needed')).toBeVisible();
  await expect(page.getByRole('button', { name: 'Approve cutover' })).toBeDisabled();

  await page.getByLabel('Reviewed decision').fill('Accepted; detailed coverage begins on the recorded date.');
  await page.getByRole('button', { name: 'Refresh' }).click();
  await expect(page.getByLabel('Reviewed decision')).toHaveValue('Accepted; detailed coverage begins on the recorded date.');
  for (const checkbox of await page.getByRole('checkbox').all()) await checkbox.check();
  await page.getByLabel('Final review notes').fill('No remaining limitations.');
  await page.getByRole('button', { name: 'Save review' }).click();
  await expect(page.getByText('Cutover review saved and ready for approval.')).toBeVisible();

  const download = page.waitForEvent('download');
  await page.getByRole('button', { name: 'Evidence workbook' }).click();
  await expect((await download).suggestedFilename()).toBe('quickbooks_cutover_evidence_batch_1.xlsx');

  await page.getByRole('button', { name: 'Approve cutover' }).click();
  await expect(page.getByRole('heading', { name: 'Approve QuickBooks cutover?' })).toBeVisible();
  await expect(page.getByText('It does not cancel QuickBooks or change live payroll.')).toBeVisible();
  await page.getByRole('button', { name: 'Approve verified cutover' }).click();

  await expect(page.getByText('QuickBooks cutover is approved. The historical batch can now be locked.')).toBeVisible();
  await expect(page.getByText('Approved', { exact: true })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Lock batch' })).toBeEnabled();
});

test('gives an accountant the accepted evidence without import or source-file controls', async ({ page }): Promise<void> => {
  await mockApplicationShell(page, 'accountant');
  const accepted: HistoricalImportDetail = {
    ...detailWithVerifiedSource(1),
    status: 'locked',
    cutover_review: cutoverReview('approved', true),
  };

  await page.route('**/api/v1/admin/historical_imports?**', (route) => fulfillJson(route, {
    data: [withoutCutoverEvidence(accepted)],
    meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 50, archive: acceptedArchive },
  }));
  await page.route('**/api/v1/admin/historical_imports/1?**', (route) => fulfillJson(route, {
    data: accepted,
    meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
  }));
  await page.route('**/api/v1/admin/historical_reports/**', (route) => fulfillJson(route, {
    data: historicalReport('register'),
    meta: { current_page: 1, total_pages: 1, total_count: 2, per_page: 50 },
  }));
  await page.route('**/api/v1/admin/historical_imports/1/download_evidence_manifest', (route) => route.fulfill({
    status: 200,
    contentType: 'text/csv',
    body: 'Position,Source file,Report classification\n1,Source file 1,Payroll Details',
  }));

  await page.goto('/historical-payroll');

  await expect(page.getByText('Accountants can review imported history and reconciliation.')).toBeVisible();
  await expect(page.getByRole('heading', { name: 'Prove the archive works without QuickBooks Online Payroll' })).toBeVisible();
  await expect(page.getByText('Approved', { exact: true })).toBeVisible();
  await expect(page.getByText(/by History Admin/)).toHaveCount(2);
  await expect(page.getByRole('button', { name: 'Evidence workbook' })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Download evidence manifest' })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Build preview' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Verify all files' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Download original' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Re-run verification' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Save review' })).toHaveCount(0);

  const manifestDownload = page.waitForEvent('download');
  await page.getByRole('button', { name: 'Download evidence manifest' }).click();
  await expect((await manifestDownload).suggestedFilename()).toBe('quickbooks_evidence_manifest_batch_1.csv');
});

test('withholds unapproved cutover evidence from an accountant', async ({ page }): Promise<void> => {
  await mockApplicationShell(page, 'accountant');
  const awaitingApproval: HistoricalImportDetail = {
    ...detailWithVerifiedSource(1),
    status: 'applied',
    cutover_review: cutoverReview('verified', false),
  };

  await page.route('**/api/v1/admin/historical_imports?**', (route) => fulfillJson(route, {
    data: [withoutCutoverEvidence(awaitingApproval)],
    meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 50, archive },
  }));
  await page.route('**/api/v1/admin/historical_imports/1?**', (route) => fulfillJson(route, {
    data: awaitingApproval,
    meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50 },
  }));

  await page.goto('/historical-payroll');

  await expect(page.getByText('Checklist needed')).toBeVisible();
  await expect(page.getByRole('button', { name: 'Evidence workbook' })).toHaveCount(0);
});

test('posts only reviewed QuickBooks originals', async ({ page }) => {
  await mockApplicationShell(page);
  await page.route('**/api/v1/admin/historical_imports?**', (route) => fulfillJson(route, {
    data: [],
    meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 50, archive, original_stub_upload_enabled: true,
      quickbooks_check_warnings: [{ employee_id: 1, employee_name: 'Jesse Example', row_count: 59, payday_count: 16, duplicate_groups: 1 }] },
  }));
  await page.route('**/api/v1/admin/quickbooks_stub_upload/preview', (route) => fulfillJson(route, {
    data: [
      { page: 1, status: 'matched', employee_name: 'Jesse Example', pay_date: '2026-01-20', net_pay: '900', review_token: 'first-page' },
      { page: 2, status: 'matched', employee_name: 'Sam Worker', pay_date: '2026-01-20', net_pay: '800', review_token: 'second-page' },
      { page: 3, status: 'full_ssn' },
      { page: 4, status: 'image_review', employee_name: 'Pat Worker', pay_date: '2026-01-20', net_pay: '700', review_token: 'image-page' },
    ],
  }));
  await page.route('**/api/v1/admin/quickbooks_stub_upload/view_page', (route) => route.fulfill({
    contentType: 'application/pdf',
    path: '../api/lib/assets/form500_template.pdf',
  }));
  await page.route('**/api/v1/admin/quickbooks_stub_upload/confirm', async (route) => {
    expect(route.request().headers()['x-company-id']).toBe('1');
    expect(route.request().postData()).toContain('first-page');
    expect(route.request().postData()).toContain('second-page');
    expect(route.request().postData()).toMatch(/name="image_review_tokens\[\]"[\s\S]*image-page/);
    await fulfillJson(route, { data: [{ document_id: 12, historical_paycheck_id: 10 }] });
  });

  await page.goto('/historical-payroll');
  await page.getByLabel('QuickBooks stub PDF').setInputFiles({
    name: 'quickbooks.pdf', mimeType: 'application/pdf', buffer: Buffer.from('%PDF-test'),
  });
  await page.getByRole('button', { name: 'Preview matches' }).click();
  await expect(page.getByText('Page 3 · Re-export without the full SSN.')).toBeVisible();
  await expect(page.getByText(/Jesse Example has 59 checks on 16 paydays/)).toBeVisible();
  const post = page.getByRole('button', { name: /Post selected stubs/ });
  await expect(post).toBeDisabled();
  await expect(page.getByRole('checkbox', { name: /^Select page [123]$/ })).toHaveCount(2);
  const imageReview = page.getByRole('checkbox', { name: /I checked this page/ });
  await page.getByRole('button', { name: 'Select all matched' }).click();
  await expect(page.getByRole('checkbox', { name: 'Select page 1' })).toBeChecked();
  await expect(imageReview).toBeDisabled();
  await expect(page.getByRole('checkbox', { name: 'Select page 4' })).toBeDisabled();
  await page.getByRole('button', { name: 'View page 4' }).click();
  await expect(page.getByRole('dialog', { name: 'QuickBooks page 4' })).toBeVisible();
  await expect(page.getByRole('dialog').locator('canvas[aria-hidden="false"]')).toBeVisible();
  await page.getByRole('button', { name: 'Back to matches' }).click();
  await imageReview.check();
  await page.getByRole('checkbox', { name: 'Select page 4' }).check();
  await post.click();
  await expect(page.getByText('1 original stub posted.')).toBeVisible();
  await expect(page.getByRole('checkbox', { name: 'Select page 1' })).toHaveCount(0);
  await expect(imageReview).toHaveCount(0);
});
