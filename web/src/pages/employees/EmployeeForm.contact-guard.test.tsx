// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { EmployeeForm } from './EmployeeForm';

const mocks = vi.hoisted(() => ({
  get: vi.fn(),
  update: vi.fn(),
  clientGet: vi.fn(),
  clientUpdate: vi.fn(),
  departments: vi.fn(),
  fields: vi.fn(),
  assignments: vi.fn(),
  notify: vi.fn(),
  isClient: false,
}));

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({
    user: { company_id: 1, role: mocks.isClient ? 'client' : 'admin' },
    isClient: mocks.isClient,
    isClientViewer: false,
    isSuperAdmin: !mocks.isClient,
    isManager: !mocks.isClient,
  }),
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    refreshCompanies: async () => {},
    activeCompanyId: 1,
    activeCompany: { id: 1, active: true, employee_lifecycle_mode: 'approval_first' },
  }),
}));

vi.mock('@/hooks/useEmployeeIntakeSettings', () => ({
  useEmployeeIntakeSettings: () => ({ settings: { enabled: false }, loading: false, reload: vi.fn() }),
}));

vi.mock('@/components/layout/Header', () => ({ Header: () => null }));
vi.mock('@/components/employees/EmployeeDocumentsPanel', () => ({ EmployeeDocumentsPanel: () => null }));
vi.mock('@/components/employees/EmployeeClassificationTransitionDialog', () => ({ EmployeeClassificationTransitionDialog: () => null }));
vi.mock('@/components/employees/EmployeeStatusTransitionDialog', () => ({ EmployeeStatusTransitionDialog: () => null }));
vi.mock('@/components/employees/EmployeeWorkProfilePanel', () => ({ EmployeeWorkProfilePanel: () => null }));
vi.mock('@/components/employees/EmployeeNotesPanel', () => ({ EmployeeNotesPanel: () => null, EmployeeNotesLink: () => null }));

vi.mock('@/components/ui/action-feedback', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/components/ui/action-feedback')>()),
  useFeedback: () => ({ notify: mocks.notify, dismiss: vi.fn() }),
}));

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

const baseEmployee = {
  id: 7,
  company_id: 1,
  first_name: 'Synthetic',
  last_name: 'Worker',
  job_title: 'Clerk',
  email: 'synthetic.worker@example.test',
  phone: '+16715550100',
  employment_type: 'salary',
  salary_type: 'annual',
  pay_rate: 48000,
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
  w4_source_reference: '',
  hire_date: '2025-01-01',
  ssn: '900-70-1234',
  ssn_last_four: '1234',
  address_line1: '100 Original Way',
  address_line2: '',
  city: 'Hagatna',
  state: 'GU',
  zip: '96910',
  status: 'active',
  contact_revision: 'rev-1',
  updated_at: '2026-11-24T01:00:00.000000Z',
  default_payroll_adjustments: [],
  default_custom_earnings: [],
  wage_rates: [],
};

function renderEditForm() {
  return render(
    <MemoryRouter initialEntries={['/companies/1/employees/7/edit?return_to=%2Fcompanies%2F1%2Femployees%2F7%2Foverview']}>
      <Routes>
        <Route path="/companies/:companyId/employees/:id/edit" element={<EmployeeForm />} />
        <Route path="/companies/:companyId/employees/:id/overview" element={<p>Saved employee</p>} />
      </Routes>
    </MemoryRouter>,
  );
}

const inputByName = (name: string): HTMLInputElement => {
  const node = document.querySelector<HTMLInputElement>(`[name="${name}"]`);
  if (!node) throw new Error(`Missing input [name="${name}"]`);
  return node;
};

const submitForm = () => fireEvent.submit(document.getElementById('employee-form')!);

beforeEach(() => {
  vi.clearAllMocks();
  mocks.isClient = false;
  mocks.get.mockResolvedValue({ data: baseEmployee });
  mocks.clientGet.mockResolvedValue({ data: baseEmployee });
  mocks.update.mockResolvedValue({ data: baseEmployee, contact_warnings: [] });
  mocks.clientUpdate.mockResolvedValue({ data: baseEmployee, change_request: null, contact_warnings: [], message: 'Saved' });
  mocks.departments.mockResolvedValue({ data: [] });
  mocks.fields.mockResolvedValue({ payroll_fields: [] });
  mocks.assignments.mockResolvedValue({ employee_payroll_fields: [] });
  HTMLElement.prototype.scrollIntoView = vi.fn();
});

afterEach(cleanup);

describe('EmployeeForm contact stale-edit guard and warnings', () => {
  it('sends row_revision and baseline_values only for changed address fields and omits untouched ones so unrelated stale edits merge', async () => {
    mocks.update.mockResolvedValueOnce({
      data: { ...baseEmployee, address_line1: '200 Updated Way', phone: '+16715550199', contact_revision: 'rev-3' },
      contact_warnings: [],
    });

    renderEditForm();
    await waitFor(() => expect(inputByName('address_line1').value).toBe('100 Original Way'));

    fireEvent.change(inputByName('address_line1'), { target: { value: '200 Updated Way' } });
    submitForm();

    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    const payload = mocks.update.mock.calls[0][1];
    expect(Object.fromEntries(Object.entries(payload).filter(([, value]) => value !== undefined))).toEqual({
      address_line1: '200 Updated Way',
      row_revision: 'rev-1',
      baseline_values: { address_line1: '100 Original Way' },
    });
    expect(payload.address_line2).toBeUndefined();
    expect(payload.city).toBeUndefined();
    expect(payload.state).toBeUndefined();
    expect(payload.zip).toBeUndefined();
    await screen.findByText('Saved employee');
  });

  it.each([false, true])('includes a changed job title with its baseline (client: %s)', async (client) => {
    mocks.isClient = client;
    renderEditForm();
    await waitFor(() => expect(inputByName('address_line1').value).toBe('100 Original Way'));

    fireEvent.change(inputByName('job_title'), { target: { value: 'Shift Lead' } });
    fireEvent.change(inputByName('address_line1'), { target: { value: '200 Updated Way' } });
    submitForm();

    const update = client ? mocks.clientUpdate : mocks.update;
    await waitFor(() => expect(update).toHaveBeenCalledTimes(1));
    expect(Object.fromEntries(Object.entries(update.mock.calls[0][1]).filter(([, value]) => value !== undefined))).toEqual({
      job_title: 'Shift Lead',
      address_line1: '200 Updated Way',
      row_revision: 'rev-1',
      baseline_values: { address_line1: '100 Original Way', job_title: baseEmployee.job_title ?? '' },
    });
    await screen.findByText('Saved employee');
  });

  it('omits row_revision, baseline_values, and all address fields when no address field was changed', async () => {
    renderEditForm();
    await waitFor(() => expect(inputByName('address_line1').value).toBe('100 Original Way'));

    // Edit and revert an address field back to its loaded value.
    fireEvent.change(inputByName('address_line1'), { target: { value: '200 Temporary Way' } });
    fireEvent.change(inputByName('address_line1'), { target: { value: '100 Original Way' } });
    submitForm();

    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    const payload = mocks.update.mock.calls[0][1];
    expect(payload.row_revision).toBeUndefined();
    expect(payload.baseline_values).toBeUndefined();
    expect(payload.address_line1).toBeUndefined();
    expect(payload.address_line2).toBeUndefined();
    expect(payload.city).toBeUndefined();
    expect(payload.state).toBeUndefined();
    expect(payload.zip).toBeUndefined();
    await screen.findByText('Saved employee');
  });

  it('shows the Keep yours / Use theirs choice on 409 contact_revision_conflict and rebases on Keep yours', async () => {
    const serverEmployee = {
      ...baseEmployee,
      address_line1: '300 Coworker Way',
      city: 'Tamuning',
      contact_revision: 'rev-2',
    };
    mocks.update
      .mockRejectedValueOnce(new ApiError('Someone else updated this employee while you were editing.', 409, undefined, {
        error: 'Someone else updated this employee while you were editing.',
        code: 'contact_revision_conflict',
        conflicting_fields: ['address_line1'],
        contact_revision: 'rev-2',
        current_values: { address_line1: '300 Coworker Way' },
        data: serverEmployee,
      }))
      .mockResolvedValueOnce({
        data: { ...serverEmployee, address_line1: '200 My Way', contact_revision: 'rev-3' },
        contact_warnings: [],
      });

    renderEditForm();
    await waitFor(() => expect(inputByName('address_line1').value).toBe('100 Original Way'));

    fireEvent.change(inputByName('address_line1'), { target: { value: '200 My Way' } });
    submitForm();

    expect(await screen.findByText('Someone else updated this employee while you were editing.')).toBeTruthy();
    expect(screen.getByText('300 Coworker Way')).toBeTruthy();
    expect(screen.getByText('200 My Way')).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Keep yours' }));

    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(2));
    const retryPayload = mocks.update.mock.calls[1][1];
    expect(retryPayload).toMatchObject({
      address_line1: '200 My Way',
      row_revision: 'rev-2',
      baseline_values: { address_line1: '300 Coworker Way' },
    });
    // Coworker's non-conflicting city update is not overwritten.
    expect(retryPayload.city).toBeUndefined();
    await screen.findByText('Saved employee');
  });

  it('adopts server values for conflicting fields on Use theirs while preserving non-conflicting edits', async () => {
    const serverEmployee = {
      ...baseEmployee,
      address_line1: '300 Coworker Way',
      contact_revision: 'rev-2',
    };
    mocks.update
      .mockRejectedValueOnce(new ApiError('Someone else updated this employee while you were editing.', 409, undefined, {
        error: 'Someone else updated this employee while you were editing.',
        code: 'contact_revision_conflict',
        conflicting_fields: ['address_line1'],
        contact_revision: 'rev-2',
        current_values: { address_line1: '300 Coworker Way' },
        data: serverEmployee,
      }))
      .mockResolvedValueOnce({
        data: { ...serverEmployee, city: 'Dededo', contact_revision: 'rev-3' },
        contact_warnings: [],
      });

    renderEditForm();
    await waitFor(() => expect(inputByName('address_line1').value).toBe('100 Original Way'));

    fireEvent.change(inputByName('address_line1'), { target: { value: '200 My Way' } });
    fireEvent.change(inputByName('city'), { target: { value: 'Dededo' } });
    submitForm();

    fireEvent.click(await screen.findByRole('button', { name: 'Use theirs' }));

    expect(screen.queryByText('Someone else updated this employee while you were editing.')).toBeNull();
    expect(inputByName('address_line1').value).toBe('300 Coworker Way');
    expect(inputByName('city').value).toBe('Dededo');
    expect(mocks.update).toHaveBeenCalledTimes(1);

    // Saving again sends only the remaining non-conflicting city edit against its original baseline.
    submitForm();
    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(2));
    const secondPayload = mocks.update.mock.calls[1][1];
    expect(secondPayload).toMatchObject({
      city: 'Dededo',
      row_revision: 'rev-1',
      baseline_values: { city: 'Hagatna' },
    });
    expect(secondPayload.address_line1).toBeUndefined();
    await screen.findByText('Saved employee');
  });

  it.each(['Keep yours', 'Use theirs'])('preserves an address edit made during the pending save on %s', async (choice) => {
    const serverEmployee = { ...baseEmployee, address_line1: '300 Coworker Way', contact_revision: 'rev-2' };
    let rejectSave!: (error: ApiError) => void;
    mocks.update.mockReturnValueOnce(new Promise((_, reject) => { rejectSave = reject; }));

    renderEditForm();
    await waitFor(() => expect(inputByName('address_line1').value).toBe('100 Original Way'));
    fireEvent.change(inputByName('address_line1'), { target: { value: '200 My Way' } });
    submitForm();
    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(1));
    expect(mocks.update.mock.calls[0][1].city).toBeUndefined();

    fireEvent.change(inputByName('city'), { target: { value: 'Dededo' } });
    rejectSave(new ApiError('Someone else updated this employee while you were editing.', 409, undefined, {
      code: 'contact_revision_conflict',
      conflicting_fields: ['address_line1'],
      data: serverEmployee,
    }));

    fireEvent.click(await screen.findByRole('button', { name: choice }));
    expect(inputByName('city').value).toBe('Dededo');
    if (choice === 'Use theirs') {
      expect(inputByName('address_line1').value).toBe('300 Coworker Way');
      submitForm();
    }
    await waitFor(() => expect(mocks.update).toHaveBeenCalledTimes(2));
    const secondPayload = mocks.update.mock.calls[1][1];
    expect(secondPayload.city).toBe('Dededo');
    expect(secondPayload.baseline_values.city).toBe('Hagatna');
    expect(secondPayload.address_line1).toBe(choice === 'Keep yours' ? '200 My Way' : undefined);
    await screen.findByText('Saved employee');
  });

  it('shows contact_warnings returned from admin and client saves', async () => {
    mocks.update.mockResolvedValueOnce({
      data: { ...baseEmployee, city: 'Tamuning', contact_revision: 'rev-2' },
      contact_warnings: [
        {
          code: 'shared_company_email',
          field: 'email',
          message: 'Another employee at this company already uses this email address.',
        },
      ],
    });

    renderEditForm();
    await waitFor(() => expect(inputByName('city').value).toBe('Hagatna'));
    fireEvent.change(inputByName('city'), { target: { value: 'Tamuning' } });
    submitForm();

    await screen.findByText('Saved employee');
    expect(mocks.notify).toHaveBeenCalledWith({
      tone: 'info',
      message: 'Another employee at this company already uses this email address.',
    });

    cleanup();
    vi.clearAllMocks();
    mocks.isClient = true;
    mocks.clientGet.mockResolvedValue({ data: baseEmployee });
    mocks.departments.mockResolvedValue({ data: [] });
    mocks.clientUpdate.mockResolvedValueOnce({
      data: { ...baseEmployee, city: 'Dededo', contact_revision: 'rev-2' },
      change_request: null,
      contact_warnings: [
        {
          code: 'placeholder_email_pattern',
          field: 'email',
          message: 'This looks like a placeholder or generic email address.',
        },
      ],
      message: 'Employee profile updated successfully.',
    });

    renderEditForm();
    await waitFor(() => expect(inputByName('city').value).toBe('Hagatna'));
    fireEvent.change(inputByName('city'), { target: { value: 'Dededo' } });
    submitForm();

    await screen.findByText('Saved employee');
    expect(mocks.notify).toHaveBeenCalledWith({
      tone: 'info',
      message: 'This looks like a placeholder or generic email address.',
    });
  });
});
