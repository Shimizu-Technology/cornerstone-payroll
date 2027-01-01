// @vitest-environment jsdom
import { afterEach, expect, it, vi } from 'vitest';
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { companiesApi, employeesApi } from '@/services/api';
import type { ActiveYearEndStep, YearEndChecklist } from '@/lib/year-end';
import { EmployerStep } from './EmployerStep';
import { PeopleStep } from './PeopleStep';
import { SsaAddressForm } from './SsaFilingAddress';

vi.mock('@/services/api', () => ({
  companiesApi: { get: vi.fn(async () => ({ company: { editable_fields: [] } })), update: vi.fn() },
  employeesApi: { update: vi.fn() },
}));
afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

const checklist = {
  company: { id: 42, name: 'Island Bakery', demo: false, active: true, test_workspace: false },
  tax_year: 2026,
  files_w2: true,
  files_1099: false,
} as unknown as YearEndChecklist;

function peopleStep(overrides: Partial<ActiveYearEndStep<'people'>['data']> = {}, issues: ActiveYearEndStep<'people'>['issues'] = []) {
  return {
    key: 'people', number: 3, title: 'Employees and payees', status: issues.length ? 'action_needed' : 'done', summary: '', issues,
    data: { employees: [], contractors: [], one_off_payees: [], w2_employee_count: 2, contractor_count: 0, contractor_error: null, ...overrides },
  } as ActiveYearEndStep<'people'>;
}

function employerStep(overrides: Partial<ActiveYearEndStep<'employer'>['data']> = {}, issues: ActiveYearEndStep<'employer'>['issues'] = []) {
  return {
    key: 'employer', number: 2, title: 'Employer details', status: issues.length ? 'action_needed' : 'done', summary: '', issues,
    data: {
      name: 'Island Bakery', ein: '66-1234567', address_line1: '1270 North Marine Corps Drive', address_line2: null,
      city: 'Tamuning', state: 'GU', zip: '96913', phone: '6715551234', email: 'a@example.com', ...overrides,
    },
  } as ActiveYearEndStep<'employer'>;
}

const abbreviated = {
  employee_id: 7, name: 'Ben Santos', ssa_address_line1: null, ssa_address_line2: null, edit_path: '/companies/42/employees/7/edit',
  changes: [{ field: 'address_line1' as const, before: '1234 Marine Corps Drive', after: '1234 MARINE CORPS DR', source: 'abbreviated' as const }],
};
const tooLong = {
  employee_id: 9, name: 'Ana Cruz', ssa_address_line1: null, ssa_address_line2: null, edit_path: '/companies/42/employees/9/edit',
  changes: [{ field: 'address_line1' as const, before: '777 Pale San Vitores Road #305', after: '777 PALE SAN VITORES RD #305', source: 'abbreviated' as const }],
};

it('lists each abbreviated employee address before and after, even when nothing else is open', () => {
  render(<MemoryRouter><PeopleStep checklist={checklist} step={peopleStep({ efile_address_changes: [abbreviated] })} onSaved={vi.fn()} onRefresh={vi.fn()} /></MemoryRouter>);

  const row = screen.getByText('Ben Santos').closest('li') as HTMLElement;
  expect(screen.getByRole('heading', { name: 'Address lines for the SSA e-file (1)' })).toBeTruthy();
  expect(within(row).getByText('1234 Marine Corps Drive')).toBeTruthy();
  expect(within(row).getByText('1234 MARINE CORPS DR')).toBeTruthy();
  expect(within(row).getByText('USPS abbreviation')).toBeTruthy();
});

it('saves an Address for SSA filing from a too-long address issue without touching the stored address', async () => {
  vi.mocked(employeesApi.update).mockResolvedValue({} as Awaited<ReturnType<typeof employeesApi.update>>);
  const onSaved = vi.fn().mockResolvedValue(undefined);
  const issue = {
    code: 'EMPLOYEE_EFILE_INVALID', employee_id: 9, field: 'ssa_address', address_line: 'address_line1' as const,
    message: 'Ana Cruz: the street address "777 PALE SAN VITORES RD #305" is 28 characters even after USPS abbreviation; the SSA e-file allows 22. Enter a shorter street address under Address for SSA filing',
  };
  render(<MemoryRouter><PeopleStep checklist={checklist} step={peopleStep({ efile_address_changes: [tooLong] }, [issue])} onSaved={onSaved} onRefresh={vi.fn()} /></MemoryRouter>);

  expect(screen.getByText('Too long: 28 of 22')).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Add address for SSA filing (street address) for Ana Cruz' }));
  const street = screen.getByLabelText('Street address for SSA filing') as HTMLInputElement;
  expect(street.maxLength).toBe(22);
  fireEvent.change(street, { target: { value: ' 777  PSV Rd #305 ' } });
  expect(screen.getByText('15 of 22 characters')).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Save address for SSA filing' }));

  await waitFor(() => expect(employeesApi.update).toHaveBeenCalledWith(9, { ssa_address_line1: '777 PSV Rd #305', mask_tax_ids: true }, 42));
  expect(onSaved).toHaveBeenCalledWith("Saved Ana Cruz's address for SSA filing.");
  expect(screen.queryByLabelText('Street address for SSA filing')).toBeNull();
});

it('shows a save error next to the form', async () => {
  vi.mocked(employeesApi.update).mockRejectedValue(new Error('Address for SSA filing street address must be 22 characters or fewer for the SSA e-file'));
  render(<MemoryRouter><PeopleStep checklist={checklist} step={peopleStep({ efile_address_changes: [abbreviated] })} onSaved={vi.fn()} onRefresh={vi.fn()} /></MemoryRouter>);

  fireEvent.click(screen.getByRole('button', { name: 'Add address for SSA filing for Ben Santos' }));
  fireEvent.click(screen.getByRole('button', { name: 'Save address for SSA filing' }));
  expect((await screen.findByRole('alert')).textContent).toContain('22 characters or fewer');
});

it('opens the employer Address for SSA filing form when the employer address still does not fit', async () => {
  vi.mocked(companiesApi.update).mockResolvedValue({} as Awaited<ReturnType<typeof companiesApi.update>>);
  const onSaved = vi.fn().mockResolvedValue(undefined);
  const step = employerStep({
    address_line2: 'Attention Payroll Office Suite 201',
    efile_address_changes: [
      { field: 'address_line1', before: '1270 North Marine Corps Drive', after: '1270 N MARINE CORPS DR', source: 'abbreviated' },
      { field: 'address_line2', before: 'Attention Payroll Office Suite 201', after: 'ATTENTION PAYROLL OFFICE STE 201', source: 'abbreviated' },
    ],
  }, [{ code: 'EMPLOYER_EFILE_INVALID', field: 'ssa_address', message: 'Employer: the address line 2 "ATTENTION PAYROLL OFFICE STE 201" is 32 characters even after USPS abbreviation; the SSA e-file allows 22. Enter a shorter address line 2 under Address for SSA filing' }]);
  render(<MemoryRouter><EmployerStep checklist={checklist} step={step} onSaved={onSaved} /></MemoryRouter>);

  expect(screen.getByText('1270 N MARINE CORPS DR')).toBeTruthy();
  expect(screen.getByText('Too long: 32 of 22')).toBeTruthy();
  fireEvent.change(screen.getByLabelText('Address line 2 for SSA filing'), { target: { value: 'Attn Payroll Ste 201' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save address for SSA filing' }));

  await waitFor(() => expect(companiesApi.update).toHaveBeenCalledWith(42, { ssa_address_line2: 'Attn Payroll Ste 201' }, 42));
  expect(onSaved).toHaveBeenCalledWith('Saved the employer address for SSA filing.');
  expect(screen.getByRole('button', { name: 'Add address for SSA filing' })).toBeTruthy();
});

it('hides the employer e-file address section when nothing changes', () => {
  render(<MemoryRouter><EmployerStep checklist={checklist} step={employerStep({ address_line1: '2 Palm St', efile_address_changes: [] })} onSaved={vi.fn()} /></MemoryRouter>);
  expect(screen.queryByText('Address lines for the SSA e-file')).toBeNull();
});

it('opens the employer form when an address becomes too long after the step first rendered', () => {
  const fits = employerStep({ efile_address_changes: [{ field: 'address_line1', before: '1270 North Marine Corps Drive', after: '1270 N MARINE CORPS DR', source: 'abbreviated' }] });
  const { rerender } = render(<MemoryRouter><EmployerStep checklist={checklist} step={fits} onSaved={vi.fn()} /></MemoryRouter>);
  expect(screen.queryByLabelText('Street address for SSA filing')).toBeNull();

  const tooLongStep = employerStep({ address_line2: 'Attention Payroll Office Suite 201' }, [{ code: 'EMPLOYER_EFILE_INVALID', field: 'ssa_address', address_line: 'address_line2', message: 'Employer: too long' }]);
  rerender(<MemoryRouter><EmployerStep checklist={checklist} step={tooLongStep} onSaved={vi.fn()} /></MemoryRouter>);
  expect(screen.getByLabelText('Street address for SSA filing')).toBeTruthy();

  rerender(<MemoryRouter><EmployerStep checklist={checklist} step={fits} onSaved={vi.fn()} /></MemoryRouter>);
  expect(screen.queryByLabelText('Street address for SSA filing')).toBeNull();
});

it('gives each too-long line of one employee its own button name', () => {
  const issue = (line: 'address_line1' | 'address_line2') => ({ code: 'EMPLOYEE_EFILE_INVALID', employee_id: 9, field: 'ssa_address', address_line: line, message: `Ana Cruz: ${line} too long` });
  render(<MemoryRouter><PeopleStep checklist={checklist} step={peopleStep({ efile_address_changes: [tooLong] }, [issue('address_line1'), issue('address_line2')])} onSaved={vi.fn()} onRefresh={vi.fn()} /></MemoryRouter>);
  expect(screen.getByRole('button', { name: 'Add address for SSA filing (street address) for Ana Cruz' })).toBeTruthy();
  expect(screen.getByRole('button', { name: 'Add address for SSA filing (address line 2) for Ana Cruz' })).toBeTruthy();
});

it('saves only the lines changed since the form opened, even after a refresh brings in another form\'s save', async () => {
  const onSave = vi.fn().mockResolvedValue(undefined);
  const { rerender } = render(<SsaAddressForm name="Ana Cruz" initial={{ ssa_address_line1: null, ssa_address_line2: null }} onSave={onSave} />);
  fireEvent.change(screen.getByLabelText('Street address for SSA filing'), { target: { value: '777 PSV Rd #305' } });
  rerender(<SsaAddressForm name="Ana Cruz" initial={{ ssa_address_line1: null, ssa_address_line2: 'Unit 9' }} onSave={onSave} />);
  fireEvent.click(screen.getByRole('button', { name: 'Save address for SSA filing' }));
  await waitFor(() => expect(onSave).toHaveBeenCalledWith({ ssa_address_line1: '777 PSV Rd #305' }));
});

it('still sends a line staff blanked on purpose, so it clears', async () => {
  const onSave = vi.fn().mockResolvedValue(undefined);
  render(<SsaAddressForm name="Ana Cruz" initial={{ ssa_address_line1: '777 PSV Rd #305', ssa_address_line2: 'Unit 9' }} onSave={onSave} />);
  fireEvent.change(screen.getByLabelText('Address line 2 for SSA filing'), { target: { value: '  ' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save address for SSA filing' }));
  await waitFor(() => expect(onSave).toHaveBeenCalledWith({ ssa_address_line2: '' }));
});
