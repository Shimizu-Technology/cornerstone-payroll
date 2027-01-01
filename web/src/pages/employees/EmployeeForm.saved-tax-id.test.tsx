// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { Employee } from '@/types';
import { EmployeeForm } from './EmployeeForm';

const mocks = vi.hoisted(() => ({ get: vi.fn(), update: vi.fn(), revealTaxId: vi.fn(), notify: vi.fn() }));
vi.mock('@/components/ui/action-feedback', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/components/ui/action-feedback')>()),
  useFeedback: () => ({ notify: mocks.notify }),
}));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { company_id: 1 }, isClient: false, isSuperAdmin: true, isManager: true }) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ refreshCompanies: async () => {}, activeCompanyId: 1, activeCompany: { id: 1, pay_frequency: 'biweekly', client_capabilities: ['manage_client_configuration'] } }) }));
vi.mock('@/hooks/useEmployeeIntakeSettings', () => ({ useEmployeeIntakeSettings: () => ({ settings: { enabled: false }, loading: false }) }));
vi.mock('@/components/layout/Header', () => ({ Header: () => null }));
vi.mock('@/components/employees/EmployeePayItemsPanel', () => ({ EmployeePayItemsPanel: () => null }));
vi.mock('@/components/employees/EmployeeDocumentsPanel', () => ({ EmployeeDocumentsPanel: () => null }));
vi.mock('@/components/employees/EmployeeClassificationTransitionDialog', () => ({ EmployeeClassificationTransitionDialog: () => null }));
vi.mock('@/components/employees/EmployeeStatusTransitionDialog', () => ({ EmployeeStatusTransitionDialog: () => null }));
vi.mock('@/components/employees/EmployeeWorkProfilePanel', () => ({ EmployeeWorkProfilePanel: () => null }));
vi.mock('@/services/api', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/api')>();
  return { ...actual,
    employeesApi: { ...actual.employeesApi, get: mocks.get, update: mocks.update, revealTaxId: mocks.revealTaxId },
    departmentsApi: { list: vi.fn().mockResolvedValue({ data: [] }) },
    employeeWageRatesApi: { list: vi.fn().mockResolvedValue({ wage_rates: [] }) },
  };
});

const employee = {
  id: 7, company_id: 1, first_name: 'Synthetic', last_name: 'Worker', ssn_last_four: '1234', hire_date: '2024-01-01',
  employment_type: 'salary', salary_type: 'annual', pay_rate: 52000, pay_frequency: 'biweekly', filing_status: 'single',
  allowances: 0, additional_withholding: 0, w4_dependent_credit: 0, w4_step2_multiple_jobs: false, w4_step4a_other_income: 0,
  w4_step4b_deductions: 0, w4_form_version: 2026, w4_effective_on: '2026-01-01', w4_source_reference: 'Synthetic W-4',
  retirement_rate: 0, roth_retirement_rate: 0, status: 'active',
  address_line1: '100 Synthetic Lane', city: 'Hagatna', state: 'GU', zip: '96910',
  wage_rates: [], default_custom_earnings: [], default_payroll_adjustments: [],
} as unknown as Employee;
const business = { ...employee, employment_type: 'contractor', contractor_type: 'business', contractor_pay_type: 'flat_fee',
  business_name: 'Synthetic Fixture LLC', pay_rate: 650, ssn_last_four: null, contractor_ein_last_four: '4321' } as unknown as Employee;

async function open(data: Employee = employee): Promise<void> {
  mocks.get.mockResolvedValue({ data });
  mocks.update.mockResolvedValue({ data });
  render(<MemoryRouter initialEntries={['/companies/1/employees/7/edit?return_to=%2Fsaved']}><Routes>
    <Route path="/companies/:companyId/employees/:id/edit" element={<EmployeeForm />} />
    <Route path="/saved" element={<p>Saved employee profile</p>} />
  </Routes></MemoryRouter>);
  await screen.findByDisplayValue('Synthetic');
}
const ssn = (): HTMLInputElement => screen.getByLabelText(/^Social Security Number/) as HTMLInputElement;
const again = (): HTMLInputElement | null => screen.queryByLabelText(/^Re-enter Social Security Number/) as HTMLInputElement | null;
const ein = (): HTMLInputElement => screen.getByLabelText(/^EIN/) as HTMLInputElement;
const press = (name: string): void => { fireEvent.click(screen.getByRole('button', { name })); };
const save = (): void => { fireEvent.submit(document.getElementById('employee-form')!); };
// As the request carries it: a field set to undefined isn't sent.
const sent = (): Record<string, unknown> => JSON.parse(JSON.stringify(mocks.update.mock.calls[0][1]));

beforeEach(() => {
  vi.clearAllMocks();
  HTMLElement.prototype.scrollIntoView = vi.fn();
});
afterEach(cleanup);

describe('the saved tax ID on the staff edit page', () => {
  it('opens with the last four and no second box, and asks for nothing more', async () => {
    await open();
    expect(ssn().value).toBe('•••-••-1234');
    expect(again()).toBeNull();
    expect(mocks.revealTaxId).not.toHaveBeenCalled();
  });

  it.each([ 'covered', 'shown' ])('leaves the number out of a save when it is %s', async (state) => {
    mocks.revealTaxId.mockResolvedValue({ data: { field: 'ssn', tax_id: '900701234' } });
    await open();
    if (state === 'shown') {
      press('Show Social Security number');
      await waitFor(() => expect(ssn().value).toBe('900-70-1234'));
    }
    fireEvent.change(screen.getByLabelText(/^First Name/), { target: { value: 'Renamed' } });
    save();
    await screen.findByText('Saved employee profile');
    expect(sent().first_name).toBe('Renamed');
    expect(sent()).not.toHaveProperty('ssn');
    expect(sent()).not.toHaveProperty('ssn_confirmation');
    expect(JSON.stringify(sent())).not.toMatch(/900-?70-?1234/);
  });

  it('leaves the number out when Change was pressed and nothing was typed', async () => {
    await open();
    press('Change Social Security number');
    expect(ssn().value).toBe('');
    save();
    await screen.findByText('Saved employee profile');
    expect(sent()).not.toHaveProperty('ssn');
  });

  it('keeps a change in view and saves it only when it is typed the same way twice', async () => {
    await open();
    press('Change Social Security number');
    for (const typed of [ '900-70', '', '900-70-0155' ]) {
      fireEvent.change(ssn(), { target: { value: typed } });
      expect(ssn().value).toBe(typed);
      expect(ssn().readOnly).toBe(false);
      expect(screen.queryByRole('button', { name: /(Show|Hide) Social Security number/ })).toBeNull();
    }
    save();
    expect(mocks.update).not.toHaveBeenCalled();
    fireEvent.change(again()!, { target: { value: '900-70-0156' } });
    save();
    expect(mocks.update).not.toHaveBeenCalled();
    fireEvent.change(again()!, { target: { value: '900-70-0155' } });
    save();
    await screen.findByText('Saved employee profile');
    expect(sent()).toMatchObject({ ssn: '900-70-0155', ssn_confirmation: '900-70-0155' });
  });

  it('goes back to the saved number without sending what was typed', async () => {
    await open();
    press('Change Social Security number');
    fireEvent.change(ssn(), { target: { value: '900-70-0155' } });
    press('Keep the saved number');
    expect(ssn().value).toBe('•••-••-1234');
    save();
    await screen.findByText('Saved employee profile');
    expect(sent()).not.toHaveProperty('ssn');
  });

  it('asks for a number when none is saved', async () => {
    await open({ ...employee, ssn_last_four: null });
    expect(ssn().value).toBe('');
    expect(ssn().readOnly).toBe(false);
    expect(screen.queryByRole('button', { name: /(Show|Change) Social Security number/ })).toBeNull();
  });

  it('treats a business contractor EIN the same way', async () => {
    mocks.revealTaxId.mockResolvedValue({ data: { field: 'contractor_ein', tax_id: '980004321' } });
    await open(business);
    expect(ein().value).toBe('••-•••4321');
    press('Show EIN');
    await waitFor(() => expect(ein().value).toBe('98-0004321'));
    expect(mocks.revealTaxId).toHaveBeenCalledWith(7, 'contractor_ein', 1, expect.any(AbortSignal));
    press('Hide EIN');
    expect(ein().value).toBe('••-•••4321');
    press('Change EIN');
    expect(ein().value).toBe('');
    press('Keep the saved number');
    save();
    await screen.findByText('Saved employee profile');
    expect(sent()).not.toHaveProperty('contractor_ein');
  });

  it.each([ false, true ])('removes the EIN of a business that is really an individual only when that is ticked (%s)', async (ticked) => {
    await open(business);
    expect(screen.queryByLabelText(/^Remove the saved EIN/)).toBeNull();
    press('Change EIN');
    fireEvent.change(ein(), { target: { value: '98-7' } });
    fireEvent.change(screen.getByLabelText(/^Contractor Type/), { target: { value: 'individual' } });
    const remove = screen.getByLabelText(/^Remove the saved EIN ending in 4321/) as HTMLInputElement;
    expect(remove.checked).toBe(false);
    if (ticked) fireEvent.click(remove);
    save();
    await screen.findByText('Saved employee profile');
    expect(sent()).toMatchObject({ contractor_type: 'individual' });
    expect(sent()).not.toHaveProperty('contractor_ein');
    expect(sent().remove_contractor_ein).toBe(ticked ? true : undefined);
  });
});
