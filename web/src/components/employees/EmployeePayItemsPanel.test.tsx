// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { EmployeePayItemsPanel } from './EmployeePayItemsPanel';
import type { EmployeePayrollField, PayrollFieldDefinition } from '@/types';

const mocks = vi.hoisted(() => ({ fields: vi.fn(), list: vi.fn(), archive: vi.fn(), update: vi.fn() }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { id: 1 }, hasCapability: () => true }) }));
vi.mock('@/services/api', () => ({
  payrollFieldsApi: { list: mocks.fields },
  employeePayrollFieldsApi: { list: mocks.list, archive: mocks.archive, updatePayItem: mocks.update },
}));

const field = { id: 7, name: 'Uniform deduction', kind: 'deduction', active: true, amount_type: 'fixed', default_amount: 25, tax_treatment: 'post_tax', category: 'other', owner_employee_id: 31 } as unknown as PayrollFieldDefinition;
const row = { id: 70, employee_id: 31, payroll_field_definition_id: 7, active: true, amount: 25, percentage: null, start_date: null, end_date: null, notes: null, employee_loan_id: null, payroll_field: field } as unknown as EmployeePayrollField;
const next = 'If an unfinished payroll was already calculated, recalculate it to include this change.';

beforeEach(() => {
  vi.clearAllMocks();
  sessionStorage.clear();
  mocks.fields.mockResolvedValue({ payroll_fields: [field] });
  mocks.list.mockResolvedValue({ employee_payroll_fields: [row] });
  mocks.archive.mockResolvedValue({ employee_payroll_field: { ...row, active: false } });
  mocks.update.mockResolvedValue({ employee_payroll_field: row, payroll_field: field });
});
afterEach(cleanup);

it('says a changed item is saved first, and only asks to recalculate a payroll that was already calculated', async () => {
  const user = userEvent.setup();
  render(<MemoryRouter><EmployeePayItemsPanel employeeId={31} companyId={1} employeeName="Ana Example" companyName="Harbor Finch Kitchen" onPendingChange={vi.fn()} /></MemoryRouter>);

  await user.click(await screen.findByRole('button', { name: 'Stop' }));
  expect(await screen.findByText(`Saved. Uniform deduction was stopped for Ana Example. ${next}`)).toBeTruthy();
  await user.click(screen.getByRole('button', { name: 'Reactivate' }));
  expect(await screen.findByText(`Saved. Uniform deduction was reactivated for Ana Example. ${next}`)).toBeTruthy();

  await user.click(screen.getByRole('button', { name: 'Edit' }));
  await user.click(await screen.findByRole('button', { name: /^Save/ }));
  expect(await screen.findByText(`Saved. Uniform deduction was updated for Ana Example. ${next}`)).toBeTruthy();
});

it('says only what changed when a paused item is edited or an ended one is reactivated', async () => {
  const user = userEvent.setup();
  const paused = { ...row, active: false, end_date: '2020-01-31' };
  mocks.list.mockResolvedValue({ employee_payroll_fields: [paused] });
  mocks.update.mockResolvedValueOnce({ employee_payroll_field: paused, payroll_field: field }).mockResolvedValueOnce({ employee_payroll_field: { ...paused, active: true }, payroll_field: field });
  render(<MemoryRouter><EmployeePayItemsPanel employeeId={31} companyId={1} employeeName="Ana Example" companyName="Harbor Finch Kitchen" onPendingChange={vi.fn()} /></MemoryRouter>);
  await user.click(await screen.findByLabelText('Show stopped items (1)'));
  await user.click(screen.getByRole('button', { name: 'Edit' }));
  await user.click(await screen.findByRole('button', { name: /^Save/ }));
  expect(await screen.findByText(`Saved. Uniform deduction was updated for Ana Example. ${next}`)).toBeTruthy();
  await user.click(screen.getByRole('button', { name: 'Reactivate' }));
  expect(await screen.findByText(`Saved. Uniform deduction was reactivated for Ana Example. ${next}`)).toBeTruthy();
  expect(screen.getByText(/^Ended /)).toBeTruthy();
});
