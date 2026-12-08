// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { EmployeeLoan } from '@/types';
import EmployeeLoans from './EmployeeLoans';

const apiMocks = vi.hoisted(() => ({
  listLoans: vi.fn(),
  getLoan: vi.fn(),
  createLoan: vi.fn(),
  updateLoan: vi.fn(),
  recordPayment: vi.fn(),
  waiveCarry: vi.fn(),
  listEmployees: vi.fn(),
}));

vi.mock('@/services/api', () => ({
  employeeLoansApi: {
    list: apiMocks.listLoans,
    get: apiMocks.getLoan,
    create: apiMocks.createLoan,
    update: apiMocks.updateLoan,
    recordPayment: apiMocks.recordPayment,
    waiveCarry: apiMocks.waiveCarry,
  },
  employeesApi: { list: apiMocks.listEmployees },
}));

const sampleEmployees = [
  { id: 10, first_name: 'Alex', last_name: 'Rivera', status: 'active' },
];

beforeEach(() => {
  vi.clearAllMocks();
  apiMocks.listEmployees.mockResolvedValue({ data: sampleEmployees, meta: { total_pages: 1 } });
});

afterEach(cleanup);

describe('EmployeeLoans scheduled deductions UI', () => {
  it('hides the schedule choice when the company switch is off and still shows loan Notes in a practice copy', async () => {
    const practiceLoan = {
      id: 1,
      employee_id: 10,
      employee_name: 'Alex Rivera',
      name: 'Truck loan',
      tracking_mode: 'balance_tracked',
      status: 'active',
      opening_balance: 1000,
      current_balance: 900,
      payment_amount: 100,
      scheduled: true,
      schedule_active: true,
      deduction_schedule: 'every_payday',
      notes: 'Practice copy: in the live client this loan deducts on the second payday of each month. Scheduled loan deductions don\'t run in practice copies, so here it deducts every payday.',
      transactions: [],
    } as unknown as EmployeeLoan;

    apiMocks.listLoans.mockResolvedValue({
      loans: [practiceLoan],
      loan_schedules: [],
      setup_gaps: [],
      loan_schedules_enabled: false,
      can_manage_loan_schedule_exceptions: true,
    });
    apiMocks.getLoan.mockResolvedValue({
      loan: practiceLoan,
      loan_schedules_enabled: false,
      can_manage_loan_schedule_exceptions: true,
    });

    render(<EmployeeLoans />);
    fireEvent.click(await screen.findByRole('button', { name: /Set up deduction/ }));
    expect(screen.queryByText('When to deduct')).toBeNull();
    expect(screen.getByText('Payment per payroll')).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: /Alex Rivera/ }));
    const notesBox = await screen.findByLabelText('Loan notes');
    expect(within(notesBox).getByText(/Practice copy: in the live client this loan deducts on the second payday/)).toBeTruthy();
  });

  it('shows the schedule radio and plain helper text when the switch is on and submits deduction_schedule', async () => {
    apiMocks.listLoans.mockResolvedValue({
      loans: [],
      loan_schedules: [],
      setup_gaps: [],
      loan_schedules_enabled: true,
      can_manage_loan_schedule_exceptions: true,
    });
    apiMocks.createLoan.mockResolvedValue({ loan: { id: 99 } });

    render(<EmployeeLoans />);
    fireEvent.click(await screen.findByRole('button', { name: /Set up deduction/ }));

    expect(screen.getByText('When to deduct')).toBeTruthy();
    expect(screen.getByLabelText('Amount taken each time')).toBeTruthy();
    expect(screen.queryByText(/Taken once a month: on the second payday/)).toBeNull();

    fireEvent.click(screen.getByLabelText('Second payday of each month'));
    expect(screen.getByText('Taken once a month: on the second payday, or the only payday if a month has one.')).toBeTruthy();

    fireEvent.change(screen.getByLabelText(/Employee/), { target: { value: '10' } });
    fireEvent.change(screen.getByLabelText(/Deduction name/), { target: { value: 'Truck loan' } });
    fireEvent.change(screen.getByLabelText(/Amount taken each time/), { target: { value: '100' } });
    fireEvent.change(screen.getByLabelText(/Confirmed opening balance/), { target: { value: '1000' } });
    fireEvent.change(screen.getByLabelText(/First deduction on or after/), { target: { value: '2026-11-01' } });

    fireEvent.click(screen.getByRole('button', { name: 'Create Loan' }));

    await waitFor(() => expect(apiMocks.createLoan).toHaveBeenCalledWith(expect.objectContaining({
      employee_id: 10,
      name: 'Truck loan',
      payment_amount: 100,
      deduction_schedule: 'second_payday_of_month',
    })));
  });

  it('shows the Scheduled deductions panel, waiver dialog validation, and manual payment carry checkbox', async () => {
    const carriedLoan = {
      id: 4,
      employee_id: 10,
      employee_name: 'Alex Rivera',
      name: 'Truck loan',
      tracking_mode: 'balance_tracked',
      status: 'active',
      opening_balance: 1000,
      current_balance: 900,
      payment_amount: 100,
      scheduled: true,
      schedule_active: true,
      deduction_schedule: 'second_payday_of_month',
      carried_amount: 50,
      carried_from: [{ pay_date: '2026-11-25', amount: 50 }],
      next_scheduled_payday: '2026-12-31',
      schedule_history: [{ month: '2026-11-01', scheduled: 100, taken: 50, short: 50, waived: 0 }],
      transactions: [],
    } as unknown as EmployeeLoan;

    apiMocks.listLoans.mockResolvedValue({
      loans: [carriedLoan],
      loan_schedules: [],
      setup_gaps: [],
      loan_schedules_enabled: true,
      can_manage_loan_schedule_exceptions: true,
    });
    apiMocks.getLoan.mockResolvedValue({
      loan: carriedLoan,
      loan_schedules_enabled: true,
      can_manage_loan_schedule_exceptions: true,
    });
    apiMocks.waiveCarry.mockResolvedValue({
      loan: { ...carriedLoan, carried_amount: 20 },
    });
    apiMocks.recordPayment.mockResolvedValue({
      loan: { ...carriedLoan, carried_amount: 0, current_balance: 850 },
      amount_applied: 50,
    });

    render(<EmployeeLoans />);
    fireEvent.click(await screen.findByRole('button', { name: /Alex Rivera/ }));

    const panel = await screen.findByRole('region', { name: 'Scheduled deductions' });
    expect(within(panel).getByText('Dec 31, 2026')).toBeTruthy();
    expect(within(panel).getByText('$50.00 from Nov 25, 2026')).toBeTruthy();
    expect(within(panel).getByText('November 2026')).toBeTruthy();

    // Waiver dialog validation & balance-tracked explanation
    fireEvent.click(within(panel).getByRole('button', { name: 'Waive carried amount' }));
    expect(within(panel).getByText(/does not reduce the loan balance/)).toBeTruthy();

    fireEvent.change(within(panel).getByLabelText('Amount to waive'), { target: { value: '30.00' } });
    fireEvent.change(within(panel).getByLabelText(/Reason/), { target: { value: 'no' } });
    fireEvent.click(within(panel).getByRole('button', { name: 'Confirm waiver' }));
    expect(await within(panel).findByText(/at least 5 characters/)).toBeTruthy();
    expect(apiMocks.waiveCarry).not.toHaveBeenCalled();

    fireEvent.change(within(panel).getByLabelText(/Reason/), { target: { value: 'Approved hardship waiver by admin' } });
    fireEvent.click(within(panel).getByRole('button', { name: 'Confirm waiver' }));
    await waitFor(() => expect(apiMocks.waiveCarry).toHaveBeenCalledWith(4, 30, 'Approved hardship waiver by admin'));

    // Record payment checkbox defaults checked
    const applyBox = screen.getByLabelText(/Apply to carried amount \(up to \$20\.00\)/) as HTMLInputElement;
    expect(applyBox.checked).toBe(true);
    fireEvent.click(applyBox);
    expect(screen.getByText(/carried never exceeds the remaining balance/)).toBeTruthy();
    fireEvent.click(applyBox);
    fireEvent.change(screen.getByLabelText('Payment amount'), { target: { value: '50' } });
    fireEvent.click(screen.getByRole('button', { name: 'Record Payment' }));
    await waitFor(() => expect(apiMocks.recordPayment).toHaveBeenCalledWith(4, 50, undefined, undefined, true));
  });

  it('allows waiving a carried amount on an every-payday loan left by a void and shows the warning', async () => {
    const everyPaydayCarry = {
      id: 7,
      employee_id: 10,
      employee_name: 'Alex Rivera',
      name: 'Uniform deduction',
      tracking_mode: 'recurring_no_balance',
      status: 'active',
      payment_amount: 50,
      scheduled: true,
      schedule_active: true,
      deduction_schedule: 'every_payday',
      carried_amount: 100,
      carried_from: [{ pay_date: '2026-11-30', amount: 100 }],
      schedule_ineligible_reason: 'Paused — carried amount waits until the deduction is resumed.',
      transactions: [],
    } as unknown as EmployeeLoan;

    apiMocks.listLoans.mockResolvedValue({
      loans: [everyPaydayCarry],
      loan_schedules: [],
      setup_gaps: [],
      loan_schedules_enabled: true,
      can_manage_loan_schedule_exceptions: true,
    });
    apiMocks.getLoan.mockResolvedValue({
      loan: everyPaydayCarry,
      loan_schedules_enabled: true,
      can_manage_loan_schedule_exceptions: true,
    });

    render(<EmployeeLoans />);
    fireEvent.click(await screen.findByRole('button', { name: /Alex Rivera/ }));

    const panel = await screen.findByRole('region', { name: 'Scheduled deductions' });
    expect(within(panel).getByText(/carried from a voided payroll, but it now deducts every payday/)).toBeTruthy();
    expect(within(panel).getByText(/Paused — carried amount waits/)).toBeTruthy();

    fireEvent.click(within(panel).getByRole('button', { name: 'Waive carried amount' }));
    expect(within(panel).getByText('The waived amount will not be collected on future payrolls.')).toBeTruthy();
  });
});
