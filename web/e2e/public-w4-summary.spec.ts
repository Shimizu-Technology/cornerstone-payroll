import { expect, test } from '@playwright/test';
import type { EmployeeW4Summary } from '../src/services/w4-summary';

const companyId = 1;
const employeeId = 2;

const summaryByDate: Record<string, EmployeeW4Summary> = {
  '2026-06-15': {
    applicable: true,
    audience: 'staff',
    as_of_pay_date: '2026-06-15',
    guam_today: '2026-06-15',
    default_pay_date: '2026-06-15',
    default_pay_date_source: 'next_open_pay_period',
    default_pay_date_label: 'Next open pay period',
    company: { id: companyId, name: 'Harbor Example Co' },
    employee: {
      id: employeeId,
      full_name: 'Taylor Sample',
      status: 'active',
      employment_type: 'hourly',
      hire_date: '2025-01-10',
      department_name: 'Operations',
      ssn_last_four: '3456',
      ssn_masked: '***-**-3456',
    },
    effective_election: {
      id: 102,
      effective_on: '2026-01-15',
      in_effect_for_pay_date: true,
      used_by_payroll: true,
      status_for_pay_date: 'used_by_payroll',
      filing_status: 'single',
      w4_form_version: 2026,
      w4_signed_on: '2026-01-10',
      signed_by_label: 'Employee (on paper)',
      w4_step2_multiple_jobs: false,
      w4_dependent_credit: 2200,
      w4_step4a_other_income: 0,
      w4_step4b_deductions: 0,
      additional_withholding: 25,
      allowances: 0,
      source: 'client_approved',
      source_label: 'Client request (approved)',
      w4_source_reference: 'Paper W-4 2026 Exempt (***-**-3456)',
      reason: '2026 exempt election on paper',
      created_at: '2026-01-11T02:00:00Z',
      entered_by_name: 'Pat Manager',
      approved_by_name: 'Dana Staff',
      approved_at: '2026-01-11T03:00:00Z',
      approval_status: 'approved',
      approval_status_label: 'Approved by Cornerstone',
      exempt_claim: {
        claimed: true,
        exempt_year: 2026,
        renewal_year: 2027,
        renewal_due_on: '2027-02-15',
        renewal_status: 'renewal_required',
        notice: '2026 exempt election requires a new signed paper Form W-4 by Feb 15, 2027. Confirm Feb 15 vs Feb 16 holiday rule with DRT. 2027 exempt renewals stay on paper.',
      },
      completeness_hints: [
        {
          code: 'exempt_renewal_required',
          severity: 'warning',
          message: '2026 exempt election requires a new signed paper Form W-4 by Feb 15, 2027. Confirm Feb 15 vs Feb 16 holiday rule with DRT. 2027 exempt renewals stay on paper.',
        },
      ],
    },
    upcoming_election: {
      id: 103,
      effective_on: '2026-09-01',
      in_effect_for_pay_date: false,
      used_by_payroll: false,
      status_for_pay_date: 'upcoming',
      filing_status: 'married',
      w4_form_version: 2026,
      w4_signed_on: '2026-06-10',
      signed_by_label: 'Employee (on paper)',
      w4_step2_multiple_jobs: true,
      w4_dependent_credit: 2200,
      w4_step4a_other_income: 400,
      w4_step4b_deductions: 0,
      additional_withholding: 50,
      allowances: 0,
      source: 'staff',
      source_label: 'Staff entry',
      w4_source_reference: 'Signed 2026 W-4 update',
      reason: 'Updated marital status',
      created_at: '2026-06-10T05:00:00Z',
      entered_by_name: 'Dana Staff',
      approved_by_name: 'Dana Staff',
      approved_at: '2026-06-10T05:00:00Z',
      approval_status: 'staff_recorded',
      approval_status_label: 'Entered by Cornerstone staff',
      exempt_claim: {
        claimed: false,
        exempt_year: null,
        renewal_year: null,
        renewal_due_on: null,
        renewal_status: 'none',
        notice: null,
      },
      completeness_hints: [],
    },
    elections: [],
    payroll_usage: {
      has_payroll_item: true,
      pay_period_id: 55,
      pay_period_status: 'committed',
      payroll_item_id: 88,
      used_election_id: 102,
      current_history_election_id: 102,
      differs_from_current_history: false,
      summary_label: 'Payroll used election #102 for this pay date',
      warning: null,
    },
    exempt_renewal: {
      flagged: true,
      possible_exempt: false,
      election_id: 102,
      exempt_year: 2026,
      renewal_year: 2027,
      renewal_due_on: '2027-02-15',
      status: 'renewal_required',
      paper_only: true,
      notice: '2026 exempt election requires a new signed paper Form W-4 by Feb 15, 2027. Confirm Feb 15 vs Feb 16 holiday rule with DRT. 2027 exempt renewals stay on paper.',
    },
    completeness_hints: [
      {
        code: 'exempt_renewal_required',
        severity: 'warning',
        message: '2026 exempt election requires a new signed paper Form W-4 by Feb 15, 2027. Confirm Feb 15 vs Feb 16 holiday rule with DRT. 2027 exempt renewals stay on paper.',
      },
    ],
    linked_documents: [
      {
        id: 77,
        title: 'Signed 2026 Paper W-4',
        file_name: 'w4-2026.pdf',
        category: 'employee_onboarding',
        created_at: '2026-01-10T04:00:00Z',
        uploaded_by_name: 'Pat Manager',
        visible_to_client: true,
        archived: false,
        preview_available: true,
        linked_to_requirement: true,
      },
    ],
    withholding_requirement: {
      id: 9,
      status: 'verified',
      label: 'Signed withholding election',
      reviewed_at: '2026-01-11T04:00:00Z',
      reviewed_by_name: 'Dana Staff',
      client_document_id: 77,
      document_title: 'Signed 2026 Paper W-4',
    },
  },
};

summaryByDate['2026-06-15'].elections = [
  summaryByDate['2026-06-15'].upcoming_election!,
  summaryByDate['2026-06-15'].effective_election!,
];

summaryByDate['2026-09-15'] = {
  ...summaryByDate['2026-06-15'],
  as_of_pay_date: '2026-09-15',
  payroll_usage: {
    has_payroll_item: false,
    pay_period_id: null,
    pay_period_status: null,
    payroll_item_id: null,
    used_election_id: null,
    current_history_election_id: null,
    differs_from_current_history: false,
    summary_label: null,
    warning: null,
  },
  effective_election: {
    ...summaryByDate['2026-06-15'].upcoming_election!,
    in_effect_for_pay_date: true,
    used_by_payroll: false,
    status_for_pay_date: 'active',
  },
  upcoming_election: null,
  elections: [
    {
      ...summaryByDate['2026-06-15'].upcoming_election!,
      in_effect_for_pay_date: true,
      used_by_payroll: false,
      status_for_pay_date: 'active',
    },
    {
      ...summaryByDate['2026-06-15'].effective_election!,
      in_effect_for_pay_date: false,
      used_by_payroll: false,
      status_for_pay_date: 'superseded',
    },
  ],
};

function serializeForClient(template: EmployeeW4Summary): EmployeeW4Summary {
  const stripElection = (election: EmployeeW4Summary['elections'][number]) => {
    const { w4_source_reference: _ref, reason: _reason, ...rest } = election;
    return {
      ...rest,
      entered_by_name: election.source === 'client_approved' ? 'You' : 'Cornerstone',
      approved_by_name: 'Cornerstone',
    };
  };

  return {
    ...template,
    audience: 'client',
    effective_election: template.effective_election ? stripElection(template.effective_election) : null,
    upcoming_election: template.upcoming_election ? stripElection(template.upcoming_election) : null,
    elections: template.elections.map(stripElection),
    linked_documents: template.linked_documents.map((doc) => ({ ...doc, uploaded_by_name: 'You' })),
    withholding_requirement: template.withholding_requirement
      ? { ...template.withholding_requirement, reviewed_by_name: 'Cornerstone' }
      : null,
  };
}

const employeePayload = {
  id: employeeId,
  company_id: companyId,
  first_name: 'Taylor',
  last_name: 'Sample',
  employment_type: 'hourly',
  pay_rate: 22,
  pay_frequency: 'biweekly',
  filing_status: 'single',
  allowances: 0,
  additional_withholding: 25,
  w4_dependent_credit: 2200,
  w4_step2_multiple_jobs: false,
  w4_step4a_other_income: 0,
  w4_step4b_deductions: 0,
  w4_form_version: 2026,
  w4_effective_on: '2026-01-15',
  w4_signed_on: '2026-01-10',
  retirement_rate: 0,
  roth_retirement_rate: 0,
  status: 'active',
  ssn_last_four: '3456',
  hire_date: '2025-01-10',
  department: { id: 3, name: 'Operations' },
  payment_delivery_method: 'paper_check',
  created_at: '2025-01-10T00:00:00Z',
  updated_at: '2026-01-15T00:00:00Z',
};

for (const { width, role } of [
  { width: 390, role: 'manager' as const },
  { width: 1280, role: 'manager' as const },
  { width: 390, role: 'client' as const },
  { width: 1280, role: 'client' as const },
]) {
  const isClient = role === 'client';

  test(`${role} views and prints the W-4 summary at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 850 });
    await page.route('**/api/v1/**', async (route) => {
      const url = new URL(route.request().url());
      const path = url.pathname;
      let body: unknown = { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } };

      if (path.endsWith('/auth/me')) {
        body = {
          user: {
            id: isClient ? 41 : 22,
            email: isClient ? 'client@example.test' : 'staff@example.test',
            name: isClient ? 'Pat Manager' : 'Dana Staff',
            role,
            client_access_level: isClient ? 'manager' : null,
            organization_id: 1,
            company_id: companyId,
            assigned_company_ids: [companyId],
            capabilities: isClient ? [] : ['staff_workspace', 'payroll_operations', 'manage_client_configuration'],
            company_capabilities: {
              [companyId]: isClient ? [] : ['staff_workspace', 'payroll_operations', 'manage_client_configuration'],
            },
          },
          roles: { staff: !isClient, client: isClient, employee_links_count: 0 },
        };
      } else if (path.endsWith('/companies')) {
        body = {
          companies: [{
            id: companyId,
            organization_id: 1,
            name: 'Harbor Example Co',
            pay_frequency: 'biweekly',
            active: true,
            active_employees: 1,
            total_employees: 1,
            historical_payroll_enabled: false,
            payroll_environment: 'live',
            w4_summary_enabled: true,
            workspace_can_write: true,
          }],
          current_company_id: companyId,
          can_switch_company: false,
          can_manage_clients: false,
        };
      } else if (path.endsWith(`/employees/${employeeId}/w4_summary`)) {
        const payDate = url.searchParams.get('pay_date') || '2026-06-15';
        const template = summaryByDate[payDate] || summaryByDate['2026-06-15'];
        body = {
          data: isClient ? serializeForClient(template) : template,
        };
      } else if (path.endsWith(`/employees/${employeeId}`)) {
        body = { data: employeePayload };
      } else if (path.endsWith('/employee_pay_history')) {
        body = { report: { history: [], summary: {} } };
      } else if (path.endsWith('/employee_app')) {
        body = { data: { enabled: false, status: 'not_invited' } };
      } else if (path.includes('/pay_stubs/employee/')) {
        body = { pay_stubs: [] };
      } else if (path.endsWith('/retirement_elections') || path.endsWith('/retirement_year_inputs')) {
        body = { data: [] };
      } else if (path.endsWith('/readiness_override')) {
        body = { data: null };
      }

      await route.fulfill({ json: body });
    });

    const targetUrl = isClient
      ? `/companies/${companyId}/employees/${employeeId}/overview`
      : `/companies/${companyId}/employees/${employeeId}/pay-setup`;

    await page.goto(targetUrl);
    await expect(page.getByRole('heading', { name: 'Paper W-4 summary' })).toBeVisible();
    await expect(page.getByText('***-**-3456', { exact: true })).toBeVisible();
    await expect(page.getByText(/2027 exempt-status renewal required/i)).toBeVisible();
    await expect(page.getByText('Signed 2026 Paper W-4')).toBeVisible();
    await expect(page.getByText(/Payroll used election #102 for this pay date/i)).toBeVisible();
    if (isClient) {
      await expect(page.getByText('Paper source reference')).toHaveCount(0);
    }
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);

    // Switch pay date to see upcoming election take effect
    const payDateInput = page.getByLabel('Effective on pay date');
    await payDateInput.fill('2026-09-15');
    await expect(page.getByText(/Election in effect for Sep 15, 2026/i)).toBeVisible();
    await expect(page.getByRole('heading', { name: /Married/i })).toBeVisible();

    // Open printable W-4 summary sheet and verify print media layout + history status column
    await page.getByRole('button', { name: 'Print W-4 summary' }).click();
    const dialog = page.getByRole('dialog');
    await expect(dialog.getByText('Paper Form W-4 Evidence Summary · Read-only')).toBeVisible();
    await expect(dialog.getByText('***-**-3456', { exact: true })).toBeVisible();
    await expect(dialog.getByText(/2027 Exempt-Status Renewal Flag/i)).toBeVisible();
    await expect(dialog.getByRole('columnheader', { name: 'Status' })).toBeVisible();
    await expect(dialog.getByText('Superseded')).toBeVisible();
    if (isClient) {
      await expect(dialog.getByText('Source reference')).toHaveCount(0);
      await expect(dialog.getByText('Change reason')).toHaveCount(0);
    }

    await page.emulateMedia({ media: 'print' });
    await expect(dialog.getByText('Paper Form W-4 Evidence Summary · Read-only')).toBeVisible();
    await expect(dialog.getByRole('button', { name: 'Print' })).toBeHidden();
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);

    await page.emulateMedia({ media: 'screen' });
    await dialog.getByRole('button', { name: 'Close' }).click();
    await expect(dialog).toBeHidden();
  });
}
