import { expect, test } from '@playwright/test';

const companyId = 1;
const employeeId = 42;

const timingPayload = {
  data: {
    first_w4: false,
    fixed_effective_on: false,
    predictable: true,
    received_on: '2026-06-12',
    signed_on: '2026-06-10',
    due_on: '2026-07-12',
    apply_by: {
      pay_date: '2026-07-17',
      effective_on: '2026-07-04',
      recalculation_needed: false,
      all_open_drafts: true,
      runs: [
        {
          id: null,
          start_date: '2026-06-29',
          end_date: '2026-07-12',
          pay_date: '2026-07-17',
          status: 'predicted',
          run_purpose: 'regular',
          predicted: true,
        },
      ],
    },
    default_effective_on: '2026-06-20',
    targets: [
      {
        pay_date: '2026-06-19',
        effective_on: '2026-06-12',
        recalculation_needed: true,
        all_open_drafts: false,
        runs: [
          {
            id: 101,
            start_date: '2026-06-01',
            end_date: '2026-06-14',
            pay_date: '2026-06-19',
            status: 'calculated',
            run_purpose: 'regular',
            predicted: false,
          },
        ],
      },
      {
        pay_date: '2026-07-03',
        effective_on: '2026-06-20',
        recalculation_needed: false,
        all_open_drafts: true,
        runs: [
          {
            id: 102,
            start_date: '2026-06-15',
            end_date: '2026-06-28',
            pay_date: '2026-07-03',
            status: 'draft',
            run_purpose: 'regular',
            predicted: false,
          },
        ],
      },
    ],
    conflict: null,
    editions: [
      {
        year: 2026,
        available_on: '2026-01-01',
        exempt_renewal_deadline: '2027-02-16',
        step3_child_amount: 2200,
        source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf',
      },
    ],
    original_holders: [
      { value: 'client_office', label: 'Client office' },
      { value: 'cornerstone_file', label: 'Cornerstone file' },
    ],
  },
};

const employeePayload = {
  data: {
    id: employeeId,
    company_id: companyId,
    first_name: 'Taylor',
    last_name: 'Synthetic',
    employment_type: 'salary',
    salary_type: 'annual',
    pay_rate: 52000,
    pay_frequency: 'biweekly',
    filing_status: 'single',
    allowances: 0,
    additional_withholding: 0,
    w4_dependent_credit: 0,
    w4_step2_multiple_jobs: false,
    w4_step4a_other_income: 0,
    w4_step4b_deductions: 0,
    w4_form_version: 2026,
    w4_effective_on: '2026-01-01',
    w4_signed_on: '2025-12-28',
    w4_source_reference: 'Client office: HR binder B',
    hire_date: '2025-01-01',
    ssn: '900-70-1234',
    address_line1: '100 Synthetic Lane',
    city: 'Hagatna',
    state: 'GU',
    zip: '96910',
    status: 'active',
    w4_digital_enabled: true,
    w4_editions: timingPayload.data.editions,
    current_w4_election: {
      id: 90,
      source: 'paper',
      effective_on: '2026-01-01',
      w4_form_version: 2026,
      filing_status: 'single',
      withholding_exempt: false,
      exempt_tax_year: null,
      nonresident_alien: false,
      w4_step2_multiple_jobs: false,
      w4_dependent_credit: 0,
      w4_step4a_other_income: 0,
      w4_step4b_deductions: 0,
      additional_withholding: 0,
      w4_signed_on: '2025-12-28',
      received_on: '2025-12-29',
      w4_source_reference: 'Client office: HR binder B',
    },
    w4_elections: [
      {
        id: 90,
        source: 'paper',
        effective_on: '2026-01-01',
        w4_form_version: 2026,
        filing_status: 'single',
        withholding_exempt: false,
        exempt_tax_year: null,
        nonresident_alien: false,
        w4_step2_multiple_jobs: false,
        w4_dependent_credit: 0,
        w4_step4a_other_income: 0,
        w4_step4b_deductions: 0,
        additional_withholding: 0,
        w4_signed_on: '2025-12-28',
        received_on: '2025-12-29',
        w4_source_reference: 'Client office: HR binder B',
      },
    ],
    intake_readiness: { profile_incomplete: false, missing_fields: [], exception: null },
    default_payroll_adjustments: [],
    default_custom_earnings: [],
    wage_rates: [],
  },
};

const renewalsPayload = {
  data: {
    as_of: '2027-01-15',
    tax_year: null,
    company: { id: companyId, name: 'Harbor Synthetic Co' },
    editions: [
      {
        year: 2026,
        exempt_renewal_deadline: '2027-02-16',
        lapse_effective_on: '2027-02-17',
      },
    ],
    counts: { total: 2, overdue: 0, renewal_required: 1, lapsed: 1, renewed: 0 },
    employees: [
      {
        employee_id: employeeId,
        employee_name: 'Taylor Synthetic',
        employee_status: 'active',
        department_name: 'Operations',
        exempt_election_id: 91,
        exempt_tax_year: 2026,
        w4_form_version: 2026,
        effective_on: '2026-06-20',
        w4_signed_on: '2026-06-10',
        received_on: '2026-06-12',
        w4_source_reference: 'Client office: HR binder B',
        renewal_due_on: '2027-02-16',
        lapse_effective_on: '2027-02-17',
        days_until_deadline: 32,
        renewal_status: 'renewal_required',
        replacement_election_id: null,
        replacement_effective_on: null,
        upcoming_replacement_effective_on: null,
      },
      {
        employee_id: 43,
        employee_name: 'Morgan Synthetic',
        employee_status: 'active',
        department_name: 'Finance',
        exempt_election_id: 88,
        exempt_tax_year: 2025,
        w4_form_version: 2025,
        effective_on: '2025-03-01',
        w4_signed_on: '2025-02-20',
        received_on: '2025-02-21',
        w4_source_reference: 'Cornerstone file: Folder 12',
        renewal_due_on: '2026-02-17',
        lapse_effective_on: '2026-02-18',
        days_until_deadline: -332,
        renewal_status: 'lapsed',
        replacement_election_id: 99,
        replacement_effective_on: '2026-02-18',
        upcoming_replacement_effective_on: null,
      },
    ],
  },
};

for (const width of [390, 1280]) {
  test(`staff paper W-4 entry and exempt renewal list work cleanly at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });

    await page.route('**/api/v1/**', async (route) => {
      const request = route.request();
      const path = new URL(request.url()).pathname;

      if (path.endsWith('/auth/me')) {
        await route.fulfill({
          json: {
            user: {
              id: 2,
              email: 'staff@example.test',
              name: 'Example Staff',
              role: 'manager',
              organization_id: 1,
              company_id: companyId,
              capabilities: ['payroll_operations'],
              company_capabilities: { [companyId]: ['payroll_operations'] },
            },
          },
        });
        return;
      }

      if (path.endsWith('/companies')) {
        await route.fulfill({
          json: {
            companies: [
              {
                id: companyId,
                name: 'Harbor Synthetic Co',
                pay_frequency: 'biweekly',
                active: true,
                payroll_environment: 'live',
                w4_digital_enabled: true,
              },
            ],
            current_company_id: companyId,
            can_switch_company: false,
          },
        });
        return;
      }

      if (path.endsWith(`/admin/employees/${employeeId}/w4_paper_entry/timing`)) {
        await route.fulfill({ json: timingPayload });
        return;
      }

      if (path.endsWith(`/admin/employees/${employeeId}`)) {
        await route.fulfill({ json: employeePayload });
        return;
      }

      if (path.endsWith('/admin/w4_exempt_renewals')) {
        await route.fulfill({ json: renewalsPayload });
        return;
      }

      if (path.endsWith('/admin/employee_intake_settings')) {
        await route.fulfill({ json: { data: { enabled: false } } });
        return;
      }

      if (path.endsWith('/admin/payroll_fields')) {
        await route.fulfill({ json: { payroll_fields: [] } });
        return;
      }

      if (path.endsWith('/payroll_fields')) {
        await route.fulfill({ json: { employee_payroll_fields: [] } });
        return;
      }

      if (path.endsWith('/document_requirements')) {
        await route.fulfill({
          json: { data: [], readiness: { total: 0, required: 0, satisfied: 0, ready_for_payroll: true } },
        });
        return;
      }

      if (path.endsWith('/employee_pay_history')) {
        await route.fulfill({ json: { report: { history: [], summary: {} } } });
        return;
      }

      await route.fulfill({ json: { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } } });
    });

    // 1. Staff paper W-4 entry inside EmployeeForm
    await page.goto(`/companies/${companyId}/employees/${employeeId}/edit`);
    await expect(page.getByTestId('staff-paper-w4-section')).toBeVisible();
    await page.getByRole('checkbox', { name: /Record a new paper Form W-4/i }).check();

    await expect(page.getByText(/Pay date Jun 19, 2026/i)).toBeVisible();
    await expect(page.getByText(/Pay date Jul 3, 2026/i)).toBeVisible();
    await expect(page.getByText('Recalculation needed', { exact: true })).toBeVisible();
    await expect(page.locator('input[type="date"][name="w4_effective_on"]')).toHaveCount(0);

    await page.getByRole('checkbox', { name: /Exempt from income tax withholding/i }).check();
    await expect(page.getByText(/Expires Feb 16, 2027/i)).toBeVisible();
    await expect(page.getByLabel(/Step 1\(c\) Filing status/i)).toBeDisabled();

    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);

    // 2. Exempt W-4 Renewals list
    await page.goto(`/companies/${companyId}/employees/w4-exempt-renewals`);
    await expect(page.getByRole('heading', { name: 'Exempt W-4 Renewals' })).toBeVisible();
    if (width < 768) {
      await expect(page.getByText('Taylor Synthetic').first()).toBeVisible();
    } else {
      await expect(page.getByRole('cell', { name: /Taylor Synthetic/ })).toBeVisible();
    }
    await expect(page.getByText(/renewal due Feb 16, 2027/i)).toBeVisible();

    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
  });
}
