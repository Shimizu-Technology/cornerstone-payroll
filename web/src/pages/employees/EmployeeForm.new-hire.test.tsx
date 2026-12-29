// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { EmployeeForm } from './EmployeeForm';

const mocks = vi.hoisted(() => ({ get: vi.fn(), create: vi.fn(), departments: vi.fn(), fields: vi.fn(), assignments: vi.fn(),
  intake: { settings: { enabled: false } as { enabled: boolean } | null, loading: false } }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { company_id: 1 }, isClient: false, isSuperAdmin: true, isManager: true }) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ refreshCompanies: async () => {}, activeCompanyId: 1 }) }));
vi.mock('@/hooks/useEmployeeIntakeSettings', () => ({ useEmployeeIntakeSettings: () => mocks.intake }));
vi.mock('@/components/layout/Header', () => ({ Header: () => null }));
vi.mock('@/components/employees/EmployeeDocumentsPanel', () => ({ EmployeeDocumentsPanel: () => <p>Document manager open</p> }));
vi.mock('@/components/employees/EmployeeClassificationTransitionDialog', () => ({ EmployeeClassificationTransitionDialog: () => null }));
vi.mock('@/components/employees/EmployeeStatusTransitionDialog', () => ({ EmployeeStatusTransitionDialog: () => null }));
vi.mock('@/components/employees/EmployeeWorkProfilePanel', () => ({ EmployeeWorkProfilePanel: () => null }));
vi.mock('@/services/api', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/api')>();
  return { ...actual, employeesApi: { ...actual.employeesApi, get: mocks.get, create: mocks.create },
    departmentsApi: { list: mocks.departments }, payrollFieldsApi: { list: mocks.fields }, employeePayrollFieldsApi: { list: mocks.assignments } };
});

const employee = { id: 7, company_id: 1, first_name: 'Juniper', last_name: 'Moss', employment_type: 'hourly', pay_rate: 18,
  pay_frequency: 'biweekly', filing_status: 'single', allowances: 0, additional_withholding: 0, w4_dependent_credit: 0,
  w4_step2_multiple_jobs: false, w4_step4a_other_income: 0, w4_step4b_deductions: 0, w4_form_version: 2026,
  w4_effective_on: '2026-11-01', hire_date: '2026-11-01', ssn: '900-70-1234', address_line1: '1 Example Way', city: 'Hagatna', state: 'GU',
  zip: '96910', status: 'active', default_payroll_adjustments: [], default_custom_earnings: [], wage_rates: [],
  document_readiness: { total: 2, required: 2, satisfied: 0, ready_for_payroll: false, missing: ['Identity and work authorization', 'Signed withholding election'] } };

function tree(path: string) {
  return <MemoryRouter initialEntries={[path]}><FeedbackProvider><Routes>
    <Route path="/companies/:companyId/employees/new" element={<EmployeeForm />} />
    <Route path="/companies/:companyId/employees/:id/edit" element={<EmployeeForm />} />
    <Route path="/companies/:companyId/employees/:id/overview" element={<p>Employee overview</p>} />
  </Routes></FeedbackProvider></MemoryRouter>;
}
function view(path: string) { return render(tree(path)); }
function w4EffectiveDate() { return document.querySelector<HTMLInputElement>('[name="w4_effective_on"]')!; }
function w4SignedDate() { return screen.getByLabelText(/Signed date on source W-4/) as HTMLInputElement; }
function hireDate() { return document.querySelector<HTMLInputElement>('[name="hire_date"]')!; }

beforeEach(() => {
  vi.clearAllMocks(); mocks.get.mockResolvedValue({ data: employee }); mocks.intake = { settings: { enabled: false }, loading: false };
  mocks.departments.mockResolvedValue({ data: [] }); mocks.fields.mockResolvedValue({ payroll_fields: [] }); mocks.assignments.mockResolvedValue({ employee_payroll_fields: [] });
  HTMLElement.prototype.scrollIntoView = vi.fn();
});
afterEach(cleanup);

describe('Adding a new hire', () => {
  it('marks the W-4 effective date required and follows the hire date until it is changed by hand', async () => {
    view('/companies/1/employees/new');
    await screen.findByText('W-4 Tax Withholding');
    expect(w4EffectiveDate().required).toBe(true);
    expect(screen.getByText('Effective date', { selector: 'label' }).textContent).toContain('*');
    expect(screen.queryByRole('button', { name: /Use hire date/ })).toBeNull();

    fireEvent.change(hireDate(), { target: { value: '2026-11-02' } });
    expect(w4EffectiveDate().value).toBe('2026-11-02');
    fireEvent.change(hireDate(), { target: { value: '2026-11-03' } });
    expect(w4EffectiveDate().value).toBe('2026-11-03');
    expect(screen.queryByRole('button', { name: /Use hire date/ })).toBeNull();

    // Once changed by hand, a later hire date change never moves it.
    fireEvent.change(w4EffectiveDate(), { target: { value: '2026-11-09' } });
    fireEvent.change(hireDate(), { target: { value: '2026-11-04' } });
    expect(w4EffectiveDate().value).toBe('2026-11-09');
    // Use hire date puts it back on the hire date, and it follows again.
    fireEvent.click(screen.getByRole('button', { name: 'Use hire date (2026-11-04)' }));
    expect(w4EffectiveDate().value).toBe('2026-11-04');
    fireEvent.change(hireDate(), { target: { value: '2026-11-05' } });
    expect(w4EffectiveDate().value).toBe('2026-11-05');
  });

  it('with incomplete entry on, leaves the W-4 date blank until staff enter it, and saves it blank', async () => {
    mocks.intake = { settings: { enabled: true }, loading: false };
    mocks.create.mockResolvedValue({ data: { ...employee, id: 32, w4_effective_on: null } });
    view('/companies/1/employees/new');
    await screen.findByText('W-4 Tax Withholding');
    expect(w4EffectiveDate().required).toBe(false);
    expect(screen.getByText('Effective date', { selector: 'label' }).textContent).not.toContain('*');
    fireEvent.change(hireDate(), { target: { value: '2026-11-02' } });
    expect(w4EffectiveDate().value).toBe('');
    // Use hire date is still there for staff who have the form.
    fireEvent.click(screen.getByRole('button', { name: 'Use hire date (2026-11-02)' }));
    expect(w4EffectiveDate().value).toBe('2026-11-02');
    fireEvent.change(w4EffectiveDate(), { target: { value: '' } });
    fireEvent.change(hireDate(), { target: { value: '2026-11-03' } });
    expect(w4EffectiveDate().value).toBe('');

    fireEvent.change(screen.getByLabelText(/First Name/), { target: { value: 'Juniper' } });
    fireEvent.change(screen.getByLabelText(/Last Name/), { target: { value: 'Moss' } });
    fireEvent.change(screen.getByLabelText(/Hourly Rate/), { target: { value: '18' } });
    fireEvent.submit(document.getElementById('employee-form')!);
    await waitFor(() => expect(mocks.create).toHaveBeenCalled());
    expect(mocks.create.mock.calls[0][0].hire_date).toBe('2026-11-03');
    expect(mocks.create.mock.calls[0][0].w4_effective_on || null).toBeNull();
  });

  it('takes out a date it filled itself when the date may be left blank after all, but never one staff typed', async () => {
    // The intake setting is still loading when the hire date is typed.
    mocks.intake = { settings: null, loading: true };
    const page = view('/companies/1/employees/new');
    await screen.findByText('W-4 Tax Withholding');
    fireEvent.change(hireDate(), { target: { value: '2026-11-02' } });
    expect(w4EffectiveDate().value).toBe('2026-11-02');
    mocks.intake = { settings: { enabled: true }, loading: false };
    page.rerender(tree('/companies/1/employees/new'));
    await waitFor(() => expect(w4EffectiveDate().value).toBe(''));
    // Back to required: it follows the hire date again.
    mocks.intake = { settings: { enabled: false }, loading: false };
    page.rerender(tree('/companies/1/employees/new'));
    await waitFor(() => expect(w4EffectiveDate().value).toBe('2026-11-02'));

    fireEvent.change(w4EffectiveDate(), { target: { value: '2026-11-09' } });
    mocks.intake = { settings: { enabled: true }, loading: false };
    page.rerender(tree('/companies/1/employees/new'));
    fireEvent.change(hireDate(), { target: { value: '2026-11-04' } });
    expect(w4EffectiveDate().value).toBe('2026-11-09');
  });

  it('asks for an effective date on or after the signed date before saving', async () => {
    view('/companies/1/employees/new');
    await screen.findByText('W-4 Tax Withholding');
    fireEvent.change(hireDate(), { target: { value: '2026-11-02' } });
    expect(screen.queryByText(/when this W-4 was signed/)).toBeNull();

    fireEvent.change(w4SignedDate(), { target: { value: '2026-11-09' } });
    expect(screen.getByRole('alert').textContent).toBe("Set the effective date on or after 2026-11-09, when this W-4 was signed. Payroll doesn't use a W-4 for paychecks dated before it was signed.");
    expect(screen.queryByText(/would use an election the employee had not made yet/)).toBeNull();
    expect(w4EffectiveDate().value).toBe('2026-11-02');

    fireEvent.change(w4EffectiveDate(), { target: { value: '2026-11-09' } });
    expect(screen.queryByText(/when this W-4 was signed/)).toBeNull();
  });

  it('links the created-employee confirmation to the new hire\'s document manager', async () => {
    // Compensation history in the response means the initial rates were saved with the profile.
    mocks.create.mockResolvedValue({ data: { ...employee, id: 31, compensation_history: { revision: 1 } } });
    view('/companies/1/employees/new');
    await screen.findByText('W-4 Tax Withholding');
    fireEvent.change(screen.getByLabelText(/First Name/), { target: { value: 'Juniper' } });
    fireEvent.change(screen.getByLabelText(/Last Name/), { target: { value: 'Moss' } });
    fireEvent.change(screen.getByLabelText(/Hourly Rate/), { target: { value: '18' } });
    const fields = { ssn: '900-70-1234', ssn_confirmation: '900-70-1234', address_line1: '1 Example Way', city: 'Hagatna', state: 'GU', zip: '96910' };
    for (const [name, value] of Object.entries(fields)) fireEvent.change(document.querySelector(`[name="${name}"]`)!, { target: { value } });
    fireEvent.change(hireDate(), { target: { value: '2026-11-02' } });
    fireEvent.submit(document.getElementById('employee-form')!);

    await waitFor(() => expect(mocks.create).toHaveBeenCalled());
    expect(mocks.create.mock.calls[0][0].w4_effective_on).toBe('2026-11-02');
    const link = await screen.findByRole('link', { name: 'Open documents' });
    expect(link.getAttribute('href')).toBe('/companies/1/employees/31/documents?return_to=%2Fcompanies%2F1%2Femployees');
    expect(link.parentElement?.textContent).toContain('upload and verify: Identity and work authorization, Signed withholding election.');
  });

  it('keeps the hire date year to 4 digits and refuses a half-typed date in words beside the box', async () => {
    view('/companies/1/employees/new');
    await screen.findByText('W-4 Tax Withholding');
    expect(hireDate().max).toBe('9999-12-31');
    expect(hireDate().min).toBe('1900-01-01');

    // The browser reports a half-typed or impossible date as blank with badInput set.
    let badInput = true;
    Object.defineProperty(hireDate(), 'validity', { configurable: true, get: () => ({ badInput, valid: !badInput }) });
    fireEvent.blur(hireDate());
    const message = 'This isn’t a full, real date. Enter the month, day and a 4-digit year.';
    expect(screen.getByText(message).id).toBe(hireDate().getAttribute('aria-describedby'));
    expect(hireDate().getAttribute('aria-invalid')).toBe('true');

    fireEvent.submit(document.getElementById('employee-form')!);
    await waitFor(() => expect(screen.getAllByText(message).length).toBeGreaterThan(0));
    expect(mocks.create).not.toHaveBeenCalled();

    // Emptying the box clears the message on leaving it; finishing the date clears it too.
    badInput = false;
    fireEvent.blur(hireDate());
    expect(screen.queryByText(message)).toBeNull();
    badInput = true;
    fireEvent.blur(hireDate());
    badInput = false;
    fireEvent.change(hireDate(), { target: { value: '2026-11-02' } });
    expect(screen.queryByText(message)).toBeNull();
  });

  it('explains why date of birth matters without requiring it', async () => {
    view('/companies/1/employees/new');
    const dob = await screen.findByLabelText('Date of Birth');
    expect((dob as HTMLInputElement).required).toBe(false);
    expect(dob.getAttribute('aria-describedby')).toBe('employee-dob-hint');
    expect(document.getElementById('employee-dob-hint')?.textContent).toBe('Optional for payroll. Needed for the employee app sign-up.');
  });
});

describe('Editing an existing employee', () => {
  it('never offers or applies the hire date to an existing W-4 effective date', async () => {
    mocks.get.mockResolvedValue({ data: { ...employee, w4_effective_on: '2026-11-05', w4_signed_on: '2026-11-05' } });
    view('/companies/1/employees/7/edit');
    await screen.findByDisplayValue('Juniper');
    fireEvent.change(hireDate(), { target: { value: '2026-10-20' } });
    expect(w4EffectiveDate().value).toBe('2026-11-05');
    expect(screen.queryByRole('button', { name: /Use hire date/ })).toBeNull();
  });

  it('keeps the original W-4 effective date for a rehired worker', async () => {
    mocks.get.mockResolvedValue({ data: { ...employee, hire_date: '2026-11-20', w4_effective_on: '2025-03-01', w4_signed_on: '2025-02-25' } });
    view('/companies/1/employees/7/edit');
    await screen.findByDisplayValue('Juniper');
    expect(hireDate().value).toBe('2026-11-20');
    expect(w4EffectiveDate().value).toBe('2025-03-01');
    expect(screen.queryByRole('button', { name: /Use hire date/ })).toBeNull();
    expect(screen.queryByText(/when (this W-4 was|it was) signed/)).toBeNull();
  });

  it('explains which paychecks a saved W-4 signed after its effective date applies to', async () => {
    mocks.get.mockResolvedValue({ data: { ...employee, w4_effective_on: '2026-06-01', w4_signed_on: '2026-06-10' } });
    view('/companies/1/employees/7/edit');
    await screen.findByDisplayValue('Juniper');
    expect(screen.getByTestId('w4-signed-after-effective-note').textContent).toBe("This W-4 applies to paychecks dated on or after 2026-06-10, when it was signed. Earlier paychecks use the previous W-4, or default withholding (single, no adjustments) if there isn't one.");
    expect(screen.queryByRole('alert')).toBeNull();

    // Changing the election makes the date order a save requirement again.
    fireEvent.change(screen.getByLabelText(/Source document \/ reference/), { target: { value: 'Synthetic corrected W-4' } });
    expect(screen.queryByTestId('w4-signed-after-effective-note')).toBeNull();
    expect(screen.getByRole('alert').textContent).toContain('Set the effective date on or after 2026-06-10');
  });
});

describe('New-hire documents on the employee form', () => {
  it('lists what is still needed and opens the document manager from a documents link', async () => {
    view('/companies/1/employees/7/edit#employee-documents');
    expect(await screen.findByText('Document manager open')).toBeTruthy();
    expect(screen.getByText("Before this employee's first payroll is approved, upload and verify: Identity and work authorization, Signed withholding election.")).toBeTruthy();
    expect(screen.queryByText(/tucked away/)).toBeNull();
  });

  it('keeps the document manager closed on a plain edit link', async () => {
    view('/companies/1/employees/7/edit');
    await screen.findByText(/upload and verify: Identity and work authorization/);
    expect(screen.queryByText('Document manager open')).toBeNull();
  });
});
