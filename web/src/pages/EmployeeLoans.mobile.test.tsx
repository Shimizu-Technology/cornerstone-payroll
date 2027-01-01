// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import type { EmployeeLoan } from '@/types';
import EmployeeLoans from './EmployeeLoans';

const apiMocks = vi.hoisted(() => ({ listLoans: vi.fn(), getLoan: vi.fn(), listEmployees: vi.fn(), stop: vi.fn() }));

vi.mock('@/services/api', () => ({
  employeeLoansApi: { list: apiMocks.listLoans, get: apiMocks.getLoan, stop: apiMocks.stop },
  employeesApi: { list: apiMocks.listEmployees },
}));

afterEach(() => { cleanup(); vi.restoreAllMocks(); });

it('shows the full loan transaction record in a phone card', async () => {
  vi.clearAllMocks();
  const loan = {
    id: 8,
    employee_id: 23,
    employee_name: 'Ana Cruz',
    name: 'Equipment loan',
    status: 'active',
    tracking_mode: 'balance_tracked',
    original_amount: 200,
    opening_balance: 200,
    current_balance: 150,
    scheduled: false,
    transactions: [{
      id: 5,
      transaction_date: '2026-09-24',
      transaction_type: 'payment',
      amount: 50,
      balance_before: 200,
      balance_after: 150,
      notes: 'Payroll deduction',
      source: 'payroll',
      recorded_by_name: 'Payroll Admin',
    }],
  } as unknown as EmployeeLoan;
  apiMocks.listLoans.mockResolvedValue({ loans: [loan], loan_schedules: [], setup_gaps: [] });
  apiMocks.getLoan.mockResolvedValue({ loan });
  apiMocks.listEmployees.mockResolvedValue({ data: [], meta: { total_pages: 1 } });

  render(<EmployeeLoans />);
  fireEvent.click(await screen.findByRole('button', { name: /Ana Cruz/ }));

  const history = await screen.findByLabelText('Loan transaction history');
  const transaction = within(history).getByRole('region', { name: 'payment on 2026-09-24' });
  expect(within(transaction).getByText('Payroll deduction')).toBeTruthy();
  expect(within(transaction).getByText('$200.00')).toBeTruthy();
  expect(within(transaction).getByText('$150.00')).toBeTruthy();
  expect(within(transaction).getByText('-$50.00')).toBeTruthy();
  await waitFor(() => expect(apiMocks.getLoan).toHaveBeenCalledWith(8));
});

it('puts Stop at the top of a recurring deduction and still asks for confirmation', async () => {
  const loan = {
    id: 19, employee_id: 20, employee_name: 'Casey Sample', name: 'Sample deduction',
    status: 'active', tracking_mode: 'recurring_no_balance', scheduled: true,
  } as unknown as EmployeeLoan;
  apiMocks.listLoans.mockResolvedValue({ loans: [loan], loan_schedules: [], setup_gaps: [] });
  apiMocks.getLoan.mockResolvedValue({ loan });
  apiMocks.listEmployees.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);

  render(<EmployeeLoans />);
  fireEvent.click(await screen.findByRole('button', { name: /Casey Sample/ }));
  fireEvent.click(await screen.findByText('Stop this deduction'));
  const reason = await screen.findByRole('textbox', { name: 'Reason to stop permanently' });
  const details = screen.getByText('Recurring deduction without a known balance');
  expect(reason.compareDocumentPosition(details) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  const stop = screen.getByRole('button', { name: 'Stop Permanently' });
  expect(stop).toHaveProperty('disabled', true);
  fireEvent.change(reason, { target: { value: 'Client confirmed the last deduction' } });
  fireEvent.click(stop);
  expect(confirm).toHaveBeenCalledWith("Stop Casey Sample's Sample deduction permanently? This keeps the full deduction history and cannot be resumed.");
  expect(apiMocks.stop).not.toHaveBeenCalled();
});
