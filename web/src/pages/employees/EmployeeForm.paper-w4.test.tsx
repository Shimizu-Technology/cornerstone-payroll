// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { W4TimingResponse } from '@/services/w4-paper-entry';
import { EmployeeForm } from './EmployeeForm';

const mocks = vi.hoisted(() => ({
  auth: { user: { company_id: 1, role: 'manager' }, isClient: false, isSuperAdmin: true, isManager: true },
  activeCompanyId: 1,
  activeCompany: { employee_lifecycle_mode: undefined as string | undefined, id: 1, name: 'Synthetic Co', w4_digital_enabled: true, client_capabilities: ['manage_client_configuration'], w4_editions: undefined as unknown[] | undefined },
  get: vi.fn(),
  clientGet: vi.fn(),
  update: vi.fn(),
  departments: vi.fn(),
  fields: vi.fn(),
  assignments: vi.fn(),
  timing: vi.fn(),
  verifyGet: vi.fn(),
  employeeForFix: vi.fn(),
  notify: vi.fn(),
  clientUpdate: vi.fn(),
  uploadW4: vi.fn(),
}));

vi.mock('@/components/ui/action-feedback', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/components/ui/action-feedback')>()),
  useFeedback: () => ({ notify: mocks.notify, dismiss: vi.fn() }),
}));

vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => mocks.auth }));
vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    refreshCompanies: async () => {},
    activeCompanyId: mocks.activeCompanyId,
    activeCompany: mocks.activeCompany,
  }),
}));
vi.mock('@/hooks/useEmployeeIntakeSettings', () => ({
  useEmployeeIntakeSettings: () => ({ settings: { enabled: false }, loading: false }),
}));
vi.mock('@/components/layout/Header', () => ({ Header: () => null }));
vi.mock('@/components/employees/EmployeeDocumentsPanel', () => ({ EmployeeDocumentsPanel: () => null }));
vi.mock('@/components/employees/EmployeeClassificationTransitionDialog', () => ({
  EmployeeClassificationTransitionDialog: () => null,
}));
vi.mock('@/components/employees/EmployeeStatusTransitionDialog', () => ({
  EmployeeStatusTransitionDialog: () => null,
}));
vi.mock('@/components/employees/EmployeeWorkProfilePanel', () => ({ EmployeeWorkProfilePanel: () => null }));
vi.mock('@/services/staff-employee-lifecycle', () => ({
  staffEmployeeLifecycleApi: {
    get: mocks.verifyGet,
    employeeForFix: mocks.employeeForFix,
  },
}));
vi.mock('@/services/w4-paper-entry', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/w4-paper-entry')>();
  return {
    ...actual,
    w4PaperEntryApi: {
      ...actual.w4PaperEntryApi,
      timing: mocks.timing,
    },
  };
});
vi.mock('@/services/signed-form-uploads', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/signed-form-uploads')>();
  return { ...actual, signedFormUploadsApi: { ...actual.signedFormUploadsApi, uploadW4: mocks.uploadW4 } };
});
vi.mock('@/services/api', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/api')>();
  return {
    ...actual,
    employeesApi: { ...actual.employeesApi, get: mocks.get, update: mocks.update },
    clientEmployeesApi: { ...actual.clientEmployeesApi, get: mocks.clientGet, update: mocks.clientUpdate },
    departmentsApi: { list: mocks.departments },
    clientDepartmentsApi: { list: mocks.departments },
    payrollFieldsApi: { list: mocks.fields },
    employeePayrollFieldsApi: { list: mocks.assignments },
  };
});

const timingFixture: W4TimingResponse = {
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
};

const baseEmployee = {
  id: 7,
  first_name: 'Synthetic',
  last_name: 'Worker',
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
  w4_signed_on: null,
  w4_source_reference: null,
  hire_date: '2025-01-01',
  ssn: '900-70-1234',
  address_line1: '100 Synthetic Lane',
  city: 'Hagatna',
  state: 'GU',
  zip: '96910',
  status: 'active',
  w4_digital_enabled: true,
  w4_editions: timingFixture.editions,
  current_w4_election: { id: 41, source: 'default_withholding', effective_on: '2026-01-01', w4_form_version: 2026, filing_status: 'single' },
  w4_elections: [{ id: 41, source: 'default_withholding', effective_on: '2026-01-01', w4_form_version: 2026, filing_status: 'single' }],
  intake_readiness: { profile_incomplete: false, missing_fields: [], exception: null },
  default_payroll_adjustments: [],
  default_custom_earnings: [],
  wage_rates: [],
};

function renderEdit(initialEntry = '/companies/1/employees/7/edit') {
  return render(
    <MemoryRouter initialEntries={[initialEntry]}>
      <Routes>
        <Route path="/companies/:companyId/employees/:id/edit" element={<EmployeeForm />} />
        <Route path="/companies/:companyId/employees" element={<p>Employee list</p>} />
        <Route path="/companies/:companyId/verifications" element={<p>Verification queue</p>} />
      </Routes>
    </MemoryRouter>
  );
}

describe('EmployeeForm staff paper W-4 flow (W4-2b)', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.auth = { user: { company_id: 1, role: 'manager' }, isClient: false, isSuperAdmin: true, isManager: true };
    mocks.activeCompanyId = 1;
    mocks.activeCompany = { employee_lifecycle_mode: undefined, id: 1, name: 'Synthetic Co', w4_digital_enabled: true, client_capabilities: ['manage_client_configuration'], w4_editions: undefined };
    mocks.get.mockResolvedValue({ data: baseEmployee });
    mocks.clientGet.mockResolvedValue({ data: baseEmployee });
    mocks.update.mockResolvedValue({ data: baseEmployee });
    mocks.departments.mockResolvedValue({ data: [] });
    mocks.fields.mockResolvedValue({ payroll_fields: [] });
    mocks.assignments.mockResolvedValue({ employee_payroll_fields: [] });
    mocks.timing.mockResolvedValue({ data: timingFixture });
    mocks.verifyGet.mockResolvedValue({
      data: {
        id: 55,
        company_id: 1,
        employee_id: 7,
        can_review: true,
        event_kind: 'new_hire',
        status: 'pending_verification',
        warnings: { approved_pay_period_ids: [] },
      },
    });
    mocks.employeeForFix.mockResolvedValue({
      data: {
        ...baseEmployee,
        ssn: null,
        ssn_last_four: '1234',
        readiness_gate_enforced: true,
        w4_effective_on: '',
        w4_signed_on: null,
        current_w4_election: null,
        w4_elections: [],
      },
    });
    HTMLElement.prototype.scrollIntoView = vi.fn();
  });

  afterEach(cleanup);

  it('uses StaffPaperW4Section without a raw effective_on date picker when hr.w4_digital is on and submits w4_paper_entry payload', async () => {
    renderEdit();
    await screen.findByTestId('staff-paper-w4-section');

    fireEvent.click(screen.getByRole('checkbox', { name: /Record a new paper Form W-4/i }));

    fireEvent.change(screen.getByLabelText(/Date signed/i), { target: { value: '2026-06-10' } });
    fireEvent.change(screen.getByLabelText(/Date received/i), { target: { value: '2026-06-12' } });

    await waitFor(() => {
      expect(mocks.timing).toHaveBeenCalled();
      expect(screen.getByText(/Pay date Jul 3, 2026/i)).toBeTruthy();
    });

    expect(document.querySelector('input[type="date"][name="w4_effective_on"]')).toBeNull();

    fireEvent.click(screen.getByRole('checkbox', { name: /Exempt from income tax withholding/i }));
    fireEvent.change(screen.getByLabelText(/Who keeps the signed paper/i), {
      target: { value: 'client_office' },
    });
    fireEvent.change(screen.getByLabelText(/Where it.s kept/i), {
      target: { value: 'HR binder B' },
    });
    fireEvent.change(document.querySelector('[name="w4_change_reason"]')!, {
      target: { value: 'Signed 2026 paper exempt W-4' },
    });

    fireEvent.submit(document.getElementById('employee-form')!);

    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    expect(mocks.update.mock.calls[0][1]).toMatchObject({
      w4_paper_entry: true,
      w4_signed_on: '2026-06-10',
      received_on: '2026-06-12',
      w4_effective_on: '2026-06-20',
      withholding_exempt: true,
      exempt_tax_year: 2026,
      w4_original_holder: 'client_office',
      w4_original_location: 'HR binder B',
      w4_change_reason: 'Signed 2026 paper exempt W-4',
      filing_status: 'single',
    });
  });

  it('says only that a rejected paper W-4 was kept as invalid, never that the save succeeded', async () => {
    mocks.update.mockResolvedValue({ data: baseEmployee, w4_paper_status: 'rejected' });
    renderEdit();
    await screen.findByTestId('staff-paper-w4-section');
    fireEvent.click(screen.getByRole('checkbox', { name: /Record a new paper Form W-4/i }));
    fireEvent.change(screen.getByLabelText(/Date signed/i), { target: { value: '2026-06-10' } });
    fireEvent.change(screen.getByLabelText(/Date received/i), { target: { value: '2026-06-12' } });
    await waitFor(() => expect(screen.getByText(/Pay date Jul 3, 2026/i)).toBeTruthy());
    fireEvent.change(screen.getByLabelText(/Who keeps the signed paper/i), { target: { value: 'client_office' } });
    fireEvent.change(screen.getByLabelText(/Where it.s kept/i), { target: { value: 'HR binder B' } });
    fireEvent.change(document.querySelector('[name="w4_change_reason"]')!, { target: { value: 'Signed paper W-4' } });
    fireEvent.submit(document.getElementById('employee-form')!);

    await waitFor(() => expect(mocks.notify).toHaveBeenCalledWith({ tone: 'info', message: 'Paper W-4 kept as invalid. Ask the employee for a new W-4.' }));
    expect(mocks.notify.mock.calls.filter(([notice]) => notice.tone === 'success')).toEqual([]);
  });

  it.each([
    ['approval', undefined],
    ['client-managed', 'client_managed'],
  ])('sends no scan for a client paper W-4 kept as invalid (%s), and never says it was submitted', async (_label, mode) => {
    mocks.auth = { user: { company_id: 1, role: 'client_admin' }, isClient: true, isSuperAdmin: false, isManager: false };
    mocks.activeCompany = { ...mocks.activeCompany, employee_lifecycle_mode: mode, w4_signed_form_uploads_enabled: true } as typeof mocks.activeCompany;
    const kept = 'Paper W-4 kept as invalid. Ask the employee for a new W-4.';
    // A client sees only the last four digits of the SSN.
    const clientEmployee = { ...baseEmployee, ssn: null, ssn_last_four: '1234' };
    mocks.clientGet.mockResolvedValue({ data: clientEmployee });
    mocks.clientUpdate.mockResolvedValue({ data: clientEmployee, w4_request: { id: 91, status: 'rejected', request_kind: 'w4' }, message: kept });
    renderEdit();
    await screen.findByTestId('staff-paper-w4-section');
    fireEvent.click(screen.getByRole('checkbox', { name: /Record a new paper Form W-4/i }));
    fireEvent.change(screen.getByLabelText(/Date signed/i), { target: { value: '2026-06-10' } });
    fireEvent.change(screen.getByLabelText(/Date received/i), { target: { value: '2026-06-12' } });
    if (mode) await waitFor(() => expect(screen.getByText(/Pay date Jul 3, 2026/i)).toBeTruthy());
    fireEvent.change(screen.getByLabelText(/Who keeps the signed paper/i), { target: { value: 'client_office' } });
    fireEvent.change(screen.getByLabelText(/Where it.s kept/i), { target: { value: 'HR binder B' } });
    const scan = new File(['%PDF-1.4 fictional'], 'w4.pdf', { type: 'application/pdf' });
    fireEvent.change(screen.getByLabelText(/Signed W-4 scan/i), { target: { files: [scan] } });
    fireEvent.click(screen.getByRole('checkbox', { name: /complete and legible/i }));
    fireEvent.submit(document.getElementById('employee-form')!);

    await waitFor(() => expect(mocks.clientUpdate).toHaveBeenCalled());
    await waitFor(() => expect(mocks.notify).toHaveBeenCalledWith({ tone: 'info', message: kept }));
    expect(mocks.uploadW4).not.toHaveBeenCalled();
    const said = mocks.notify.mock.calls.map(([notice]) => notice.message).join(' ');
    expect(said).not.toMatch(/submitted|sent to/i);
    expect(mocks.notify.mock.calls.filter(([notice]) => notice.tone === 'success')).toEqual([]);
  });

  it('starts the paper W-4 entry and brings it into view when opened from "They gave me a paper W-4"', async () => {
    renderEdit('/companies/1/employees/7/edit?paper_w4=1#employee-tax');
    const box = await screen.findByRole('checkbox', { name: /Record a new paper Form W-4/i });
    await waitFor(() => expect((box as HTMLInputElement).checked).toBe(true));
    await waitFor(() => expect(document.activeElement).toBe(box));
    expect(HTMLElement.prototype.scrollIntoView).toHaveBeenCalled();
    expect(screen.getByLabelText(/Who keeps the signed paper/i)).toBeTruthy();
    // Only one way in: the same section, the same save.
    expect(screen.getAllByTestId('staff-paper-w4-section')).toHaveLength(1);
  });

  it('does not start a paper W-4 for a plain Edit employee', async () => {
    renderEdit();
    const box = await screen.findByRole('checkbox', { name: /Record a new paper Form W-4/i });
    expect((box as HTMLInputElement).checked).toBe(false);
  });

  describe('a 2019 or older W-4', () => {
    const FORBIDDEN = /Step 1\(c\)|Step 5|line 4\(c\)|4\(c\)|2020\+/;
    const legacyEmployee = {
      ...baseEmployee, w4_digital_enabled: false, w4_form_version: 2019,
      current_w4_election: { id: 41, source: 'legacy_profile', effective_on: '2019-01-01', w4_form_version: 2019, filing_status: 'single', allowances: 2 },
      w4_elections: [{ id: 41, source: 'legacy_profile', effective_on: '2019-01-01', w4_form_version: 2019, filing_status: 'single', allowances: 2 }],
    };
    const card = () => document.getElementById('employee-tax') as HTMLElement;
    const filingOptions = () => Array.from((screen.getByLabelText(/^Filing Status/) as HTMLSelectElement).options).map((option) => [option.value, option.textContent]);

    beforeEach(() => {
      mocks.activeCompany = { employee_lifecycle_mode: undefined, id: 1, name: 'Synthetic Co', w4_digital_enabled: false, client_capabilities: ['manage_client_configuration'], w4_editions: undefined };
    });

    it('uses that form’s own lines and choices for staff, and never mentions Steps, line 4(c) or 2020+', async () => {
      mocks.get.mockResolvedValue({ data: { ...baseEmployee, w4_digital_enabled: false } });
      renderEdit();
      await screen.findByText('Approved default withholding');
      expect(screen.getByText('4(c) Extra Withholding ($)')).toBeTruthy();
      fireEvent.change(screen.getByLabelText('Form revision year'), { target: { value: '2019' } });
      expect(card().textContent).not.toMatch(FORBIDDEN);
      expect(screen.getByLabelText('Line 6: Additional amount withheld from each paycheck ($)')).toBeTruthy();
      expect(screen.getByText('Line 3: Single or married')).toBeTruthy();
      expect(screen.queryByText(/Step [234]/)).toBeNull();
      expect(filingOptions()).toEqual([['single', 'Single, or married but withhold at the higher single rate'], ['married', 'Married']]);
      expect(screen.getByText(/A form from before 2020 is recorded, but payroll can’t calculate withholding from it/)).toBeTruthy();
    });

    it('reads the same way for a client, help lines included', async () => {
      mocks.auth = { user: { company_id: 1, role: 'client_admin' }, isClient: true, isSuperAdmin: false, isManager: false };
      mocks.activeCompany = { ...mocks.activeCompany, employee_lifecycle_mode: 'approval_first' };
      mocks.clientGet.mockResolvedValue({ data: legacyEmployee });
      renderEdit();
      await screen.findByText('Line 3: Single or married');
      expect(card().textContent).not.toMatch(FORBIDDEN);
      expect(screen.getByText('Copy the box they checked on line 3 of their W-4.')).toBeTruthy();
      expect(screen.getByText('The date next to their signature at the bottom of their W-4.')).toBeTruthy();
      expect(screen.getByText(/The amount on line 6: extra tax they want taken out of each paycheck/)).toBeTruthy();
    });

    it('keeps Head of Household only when it is already stored, and changes no stored value on open or save', async () => {
      mocks.get.mockResolvedValue({ data: { ...legacyEmployee, filing_status: 'head_of_household' } });
      mocks.update.mockResolvedValue({ data: { ...legacyEmployee, filing_status: 'head_of_household' } });
      renderEdit();
      await screen.findByText('Line 3: Single or married');
      expect(filingOptions()).toEqual([
        ['single', 'Single, or married but withhold at the higher single rate'], ['married', 'Married'], ['head_of_household', 'Head of Household'],
      ]);
      expect((screen.getByLabelText(/^Filing Status/) as HTMLSelectElement).value).toBe('head_of_household');
      expect((screen.getByLabelText('Form revision year') as HTMLInputElement).value).toBe('2019');
      fireEvent.submit(document.getElementById('employee-form')!);
      await waitFor(() => expect(mocks.update).toHaveBeenCalled());
      const payload = mocks.update.mock.calls[0][1] as Record<string, unknown>;
      expect(payload).toMatchObject({ filing_status: 'head_of_household', w4_form_version: 2019 });
    });

    it('leaves Head of Household off when it isn’t stored', async () => {
      mocks.get.mockResolvedValue({ data: legacyEmployee });
      renderEdit();
      await screen.findByText('Line 3: Single or married');
      expect(filingOptions().map(([value]) => value)).toEqual(['single', 'married']);
    });
  });

  it('tells a client-managed manager that the firm also gets the W-4 as an employee update to verify', async () => {
    mocks.auth = { user: { company_id: 1, role: 'client_admin' }, isClient: true, isSuperAdmin: false, isManager: false };
    mocks.activeCompany.employee_lifecycle_mode = 'client_managed';
    renderEdit();
    await screen.findByTestId('staff-paper-w4-section');
    fireEvent.click(screen.getByRole('checkbox', { name: /Record a new paper Form W-4/i }));
    expect(screen.getByText(/also gets it as an\s+“Employee update to verify” and checks it before finishing that payroll\. You don’t need to do anything else\./)).toBeTruthy();
  });

  it('keeps the legacy W-4 form unchanged when hr.w4_digital is off', async () => {
    mocks.activeCompany = { employee_lifecycle_mode: undefined, id: 1, name: 'Synthetic Co', w4_digital_enabled: false, client_capabilities: ['manage_client_configuration'], w4_editions: undefined };
    mocks.get.mockResolvedValue({ data: { ...baseEmployee, w4_digital_enabled: false } });
    renderEdit();

    await screen.findByText('Approved default withholding');
    expect(screen.queryByTestId('staff-paper-w4-section')).toBeNull();
    expect(document.querySelector('input[type="date"][name="w4_effective_on"]')).toBeTruthy();
  });

  it('shows paper receipt fields without letting an approval-first client choose the starting payroll', async () => {
    mocks.auth = { user: { company_id: 1, role: 'client_admin' }, isClient: true, isSuperAdmin: false, isManager: false };
    renderEdit();

    await screen.findByTestId('staff-paper-w4-section');
    fireEvent.click(screen.getByRole('checkbox', { name: /Record a new paper Form W-4/i }));
    expect(screen.getByText(/will check this W-4 and choose the first payroll it applies to/i)).toBeTruthy();
    expect(screen.queryByTestId('w4-timing-picker')).toBeNull();
    expect(screen.queryByLabelText(/Reason for this W-4 entry/i)).toBeNull();
    // Said before saving: the W-4 goes as a W-4 to check; other changes on the page go separately as an employee update.
    expect(screen.getByText(/Saving sends it to your payroll firm as a W-4 to check\. If you also change other details on this page, such as pay,\s+those go to them separately as an employee update\./)).toBeTruthy();
  });

  it('shows review timing for a client manager editing their own W-4 in client-managed mode', async () => {
    mocks.auth = { user: { company_id: 1, role: 'client_admin' }, isClient: true, isSuperAdmin: false, isManager: false };
    mocks.activeCompany.employee_lifecycle_mode = 'client_managed';
    mocks.clientGet.mockResolvedValue({ data: { ...baseEmployee, lifecycle_edit_context: {
      own_record: true,
      today: '2026-06-12',
      compensation_default_on: '2026-06-12',
      approved_runs: [],
    } } });
    renderEdit();

    await screen.findByTestId('staff-paper-w4-section');
    fireEvent.click(screen.getByRole('checkbox', { name: /Record a new paper Form W-4/i }));
    expect(screen.getByText(/will check this W-4 and choose the first payroll it applies to/i)).toBeTruthy();
    expect(screen.queryByTestId('w4-timing-picker')).toBeNull();
  });

  it('preserves first paper W-4 fields while keeping allowances cleared on the verification-queue route', async () => {
    renderEdit('/companies/1/employees/7/edit?verify_item_id=55');
    await screen.findByTestId('staff-paper-w4-section');

    fireEvent.click(screen.getByRole('checkbox', { name: /Record a new paper Form W-4/i }));
    fireEvent.change(screen.getByLabelText(/Date signed/i), { target: { value: '2026-06-10' } });
    fireEvent.change(screen.getByLabelText(/Date received/i), { target: { value: '2026-06-12' } });

    await waitFor(() => expect(screen.getByText(/Pay date Jul 3, 2026/i)).toBeTruthy());

    fireEvent.change(screen.getByLabelText(/Step 1\(c\) Filing status/i), { target: { value: 'married' } });
    fireEvent.change(screen.getByLabelText(/Step 3 Credits/i), { target: { value: '2,200.00' } });
    fireEvent.change(screen.getByLabelText(/Who keeps the signed paper/i), { target: { value: 'client_office' } });
    fireEvent.change(screen.getByLabelText(/Where it.s kept/i), { target: { value: 'HR cabinet B' } });

    fireEvent.submit(document.getElementById('employee-form')!);

    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    const submitted = mocks.update.mock.calls[0][1];
    expect(submitted).toMatchObject({
      w4_paper_entry: true,
      received_on: '2026-06-12',
      w4_signed_on: '2026-06-10',
      w4_effective_on: '2026-06-20',
      filing_status: 'married',
      w4_dependent_credit: 2200,
      w4_original_holder: 'client_office',
      w4_original_location: 'HR cabinet B',
    });
    expect(submitted.allowances).toBeUndefined();
  });

  it('rejects non-numeric W-4 currency values with a field error instead of coercing to 0', async () => {
    renderEdit();
    await screen.findByTestId('staff-paper-w4-section');

    fireEvent.click(screen.getByRole('checkbox', { name: /Record a new paper Form W-4/i }));
    fireEvent.change(screen.getByLabelText(/Date signed/i), { target: { value: '2026-06-10' } });
    fireEvent.change(screen.getByLabelText(/Date received/i), { target: { value: '2026-06-12' } });
    await waitFor(() => expect(screen.getByText(/Pay date Jul 3, 2026/i)).toBeTruthy());

    fireEvent.change(screen.getByLabelText(/Step 4\(c\) Extra withholding/i), { target: { value: 'abc' } });
    fireEvent.change(screen.getByLabelText(/Who keeps the signed paper/i), { target: { value: 'client_office' } });
    fireEvent.change(screen.getByLabelText(/Where it.s kept/i), { target: { value: 'HR binder B' } });
    fireEvent.change(document.querySelector('[name="w4_change_reason"]')!, { target: { value: 'Updated W-4' } });

    fireEvent.submit(document.getElementById('employee-form')!);

    expect(await screen.findByText(/Enter a valid non-negative dollar amount/i)).toBeTruthy();
    expect(mocks.update).not.toHaveBeenCalled();
  });

  it('resets paper W-4 draft state when switching company scope', async () => {
    const view = render(
      <MemoryRouter initialEntries={['/companies/1/employees/new']}>
        <Routes>
          <Route path="/companies/:companyId/employees/new" element={<EmployeeForm />} />
        </Routes>
      </MemoryRouter>,
    );
    await screen.findByTestId('staff-paper-w4-section');

    const toggle = screen.getByRole('checkbox', { name: /Record a paper Form W-4 with this hire/i }) as HTMLInputElement;
    fireEvent.click(toggle);
    expect(toggle.checked).toBe(true);
    fireEvent.change(screen.getByLabelText(/Where it.s kept/i), { target: { value: 'Company 1 binder' } });

    mocks.activeCompanyId = 2;
    mocks.activeCompany = { employee_lifecycle_mode: undefined, id: 2, name: 'Second Synthetic Co', w4_digital_enabled: true, client_capabilities: ['manage_client_configuration'], w4_editions: undefined };
    view.rerender(
      <MemoryRouter initialEntries={['/companies/1/employees/new']}>
        <Routes>
          <Route path="/companies/:companyId/employees/new" element={<EmployeeForm />} />
        </Routes>
      </MemoryRouter>,
    );

    await waitFor(() => {
      expect((screen.getByRole('checkbox', { name: /Record a paper Form W-4 with this hire/i }) as HTMLInputElement).checked).toBe(false);
    });
    expect(screen.queryByDisplayValue('Company 1 binder')).toBeNull();
  });

  describe('Form W-4 edition choices', () => {
    const editions2027 = [
      ...timingFixture.editions,
      { year: 2027, available_on: '2026-12-19', exempt_renewal_deadline: '2028-02-15',
        step3_child_amount: 2300, source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf' },
    ];

    function editionSelect(): HTMLSelectElement {
      return screen.getByLabelText(/Form edition year/i) as HTMLSelectElement;
    }

    function renderNewHire() {
      return render(
        <MemoryRouter initialEntries={['/companies/1/employees/new']}>
          <Routes>
            <Route path="/companies/:companyId/employees/new" element={<EmployeeForm />} />
          </Routes>
        </MemoryRouter>,
      );
    }

    beforeEach(() => {
      vi.useFakeTimers({ toFake: ['Date'] });
    });
    afterEach(() => {
      vi.useRealTimers();
    });

    it('offers Form W-4 (2027) to an approval-first client manager on December 20, 2026, defaulting to 2026', async () => {
      vi.setSystemTime(new Date('2026-12-20T02:00:00Z'));
      mocks.auth = { user: { company_id: 1, role: 'client_admin' }, isClient: true, isSuperAdmin: false, isManager: false };
      mocks.clientGet.mockResolvedValue({ data: { ...baseEmployee, w4_editions: editions2027 } });
      renderEdit();

      await screen.findByTestId('staff-paper-w4-section');
      fireEvent.click(screen.getByRole('checkbox', { name: /Record a new paper Form W-4/i }));
      expect(Array.from(editionSelect().options).map((option) => option.value)).toEqual(['2026', '2027']);
      expect(editionSelect().value).toBe('2026');
      expect(mocks.timing).not.toHaveBeenCalled();
    });

    it('defaults an approval-first client manager to Form W-4 (2027) on January 2, 2027', async () => {
      vi.setSystemTime(new Date('2027-01-02T02:00:00Z'));
      mocks.auth = { user: { company_id: 1, role: 'client_admin' }, isClient: true, isSuperAdmin: false, isManager: false };
      mocks.clientGet.mockResolvedValue({ data: { ...baseEmployee, w4_editions: editions2027 } });
      renderEdit();

      await screen.findByTestId('staff-paper-w4-section');
      fireEvent.click(screen.getByRole('checkbox', { name: /Record a new paper Form W-4/i }));
      await waitFor(() => expect(editionSelect().value).toBe('2027'));
    });

    it('starts a new hire on the company editions: 2026 on December 20, 2026 and 2027 on January 2, 2027', async () => {
      mocks.activeCompany.w4_editions = editions2027;
      mocks.timing.mockResolvedValue({ data: { ...timingFixture, editions: editions2027 } });

      vi.setSystemTime(new Date('2026-12-20T02:00:00Z'));
      const december = renderNewHire();
      await screen.findByTestId('staff-paper-w4-section');
      fireEvent.click(screen.getByRole('checkbox', { name: /Record a paper Form W-4 with this hire/i }));
      expect(Array.from(editionSelect().options).map((option) => option.value)).toEqual(['2026', '2027']);
      expect(editionSelect().value).toBe('2026');
      december.unmount();

      vi.setSystemTime(new Date('2027-01-02T02:00:00Z'));
      renderNewHire();
      await screen.findByTestId('staff-paper-w4-section');
      fireEvent.click(screen.getByRole('checkbox', { name: /Record a paper Form W-4 with this hire/i }));
      expect(editionSelect().value).toBe('2027');
      await waitFor(() => expect(mocks.timing).toHaveBeenCalled());
      expect(editionSelect().value).toBe('2027');
    });

    it('keeps a picked 2027 edition and exempt year after switching a new hire to 1099 Contractor and back', async () => {
      vi.setSystemTime(new Date('2026-12-20T02:00:00Z'));
      mocks.activeCompany.w4_editions = editions2027;
      mocks.timing.mockResolvedValue({ data: { ...timingFixture, editions: editions2027 } });
      renderNewHire();
      await screen.findByTestId('staff-paper-w4-section');
      fireEvent.click(screen.getByRole('checkbox', { name: /Record a paper Form W-4 with this hire/i }));
      expect(editionSelect().value).toBe('2026');

      fireEvent.change(editionSelect(), { target: { value: '2027' } });
      fireEvent.click(screen.getByRole('checkbox', { name: /Exempt from income tax withholding/i }));
      expect((screen.getByLabelText(/Exempt tax year/i) as HTMLInputElement).value).toBe('2027');

      const employmentType = screen.getByLabelText(/^Employment Type/i);
      fireEvent.change(employmentType, { target: { value: 'contractor' } });
      await waitFor(() => expect(screen.queryByTestId('staff-paper-w4-section')).toBeNull());
      fireEvent.change(employmentType, { target: { value: 'hourly' } });
      await screen.findByTestId('staff-paper-w4-section');

      await waitFor(() => expect(mocks.timing).toHaveBeenCalled());
      expect(editionSelect().value).toBe('2027');
      expect((screen.getByLabelText(/Exempt tax year/i) as HTMLInputElement).value).toBe('2027');
    });
  });
});
