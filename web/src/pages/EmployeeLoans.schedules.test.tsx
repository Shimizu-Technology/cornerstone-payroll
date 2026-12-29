// @vitest-environment jsdom
import { cleanup, fireEvent, render as rtlRender, screen, waitFor, within, type RenderOptions } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { EmployeeLoan, EmployeeLoanScheduleDetail, LoanRecalculationPayroll } from '@/types';
import { ApiError } from '@/services/api';
import EmployeeLoans from './EmployeeLoans';
import { FeedbackProvider } from '@/components/ui/action-feedback';
const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) =>
  rtlRender(<MemoryRouter><FeedbackProvider>{ui}</FeedbackProvider></MemoryRouter>, options);

const approvedPayroll: LoanRecalculationPayroll = {
  id: 92, company_id: 17, status: 'approved', start_date: '2026-11-16', end_date: '2026-11-30',
};

const apiMocks = vi.hoisted(() => ({
  listLoans: vi.fn(),
  getLoan: vi.fn(),
  getLoanSchedule: vi.fn(),
  createLoan: vi.fn(),
  updateLoan: vi.fn(),
  recordPayment: vi.fn(),
  recordAddition: vi.fn(),
  waiveScheduledCarry: vi.fn(),
  reactivate: vi.fn(),
  undoPaidOff: vi.fn(),
  suspend: vi.fn(),
  listEmployees: vi.fn(),
}));

vi.mock('@/services/api', async (importOriginal) => ({
  ApiError: (await importOriginal<typeof import('@/services/api')>()).ApiError,
  employeeLoansApi: {
    list: apiMocks.listLoans,
    get: apiMocks.getLoan,
    getLoanSchedule: apiMocks.getLoanSchedule,
    create: apiMocks.createLoan,
    update: apiMocks.updateLoan,
    recordPayment: apiMocks.recordPayment,
    recordAddition: apiMocks.recordAddition,
    waiveScheduledCarry: apiMocks.waiveScheduledCarry,
    reactivate: apiMocks.reactivate,
    undoPaidOff: apiMocks.undoPaidOff,
    suspend: apiMocks.suspend,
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
      carried_amount: '0.00',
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
    apiMocks.getLoan.mockResolvedValue({ loan: practiceLoan });

    render(<EmployeeLoans />);
    fireEvent.click(await screen.findByRole('button', { name: /Set up deduction/ }));
    expect(screen.queryByText('When to deduct')).toBeNull();
    expect(screen.getByText('Payment per payroll')).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: /Alex Rivera/ }));
    const notesBox = await screen.findByLabelText('Loan notes');
    expect(within(notesBox).getByText(/Practice copy: in the live client this loan deducts on the second payday/)).toBeTruthy();
    expect(apiMocks.getLoanSchedule).not.toHaveBeenCalled();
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
    // The toast names the loan, but its Dismiss button doesn't, so a lookup of the
    // loan's row button by name (as the release lane does) can't hit the toast.
    expect((await screen.findByRole('status')).textContent).toContain('Truck loan added.');
    expect(screen.queryAllByRole('button', { name: /Truck loan/ })).toHaveLength(0);
    expect(screen.getByRole('button', { name: 'Dismiss notification', description: 'Truck loan added.' })).toBeTruthy();
  });

  it('loads GET /loan_schedule, validates waive_scheduled_carry, and posts apply_to_carried_amount on record_payment', async () => {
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
      carried_amount: '50.00',
      transactions: [],
    } as unknown as EmployeeLoan;

    const initialSchedule: EmployeeLoanScheduleDetail = {
      deduction_schedule: 'second_payday_of_month',
      switch_on: true,
      can_manage: true,
      carried_amount: '50.00',
      carried_from: [{ pay_date: '2026-11-25', amount: '50.00' }],
      next_scheduled_payday: '2026-12-31',
      warnings: [],
      months: [{
        month: '2026-11-01',
        slot_pay_date: '2026-11-25',
        pay_period_id: 12,
        scheduled: '100.00',
        paid: '50.00',
        waived: '0.00',
        open: '50.00',
      }],
      entries: [],
    };

    const waivedSchedule: EmployeeLoanScheduleDetail = {
      ...initialSchedule,
      carried_amount: '20.00',
      carried_from: [{ pay_date: '2026-11-25', amount: '20.00' }],
      months: [{
        ...initialSchedule.months[0],
        waived: '30.00',
        open: '20.00',
      }],
    };

    apiMocks.listLoans.mockResolvedValue({
      loans: [carriedLoan],
      loan_schedules: [],
      setup_gaps: [],
      loan_schedules_enabled: true,
      can_manage_loan_schedule_exceptions: true,
    });
    apiMocks.getLoan.mockResolvedValue({ loan: carriedLoan });
    apiMocks.getLoanSchedule.mockResolvedValue({ loan_schedule: initialSchedule });
    apiMocks.waiveScheduledCarry.mockResolvedValue({
      waiver: { id: 8, amount: '30.00', reason: 'Approved hardship waiver by admin' },
      loan: { ...carriedLoan, carried_amount: '20.00' },
      loan_schedule: waivedSchedule,
    });
    apiMocks.recordPayment.mockResolvedValue({
      loan: { ...carriedLoan, carried_amount: '0.00', current_balance: 850 },
      amount_applied: 50,
    });

    render(<EmployeeLoans />);
    fireEvent.click(await screen.findByRole('button', { name: /Alex Rivera/ }));

    const panel = await screen.findByRole('region', { name: 'Scheduled deductions' });
    await waitFor(() => expect(apiMocks.getLoanSchedule).toHaveBeenCalledWith(4));
    expect(within(panel).getByText('Dec 31, 2026')).toBeTruthy();
    expect(within(panel).getByText('$50.00 from Nov 25, 2026')).toBeTruthy();
    expect(within(panel).getByText('November 2026')).toBeTruthy();

    // Waiver dialog validation & balance-tracked explanation
    fireEvent.click(within(panel).getByRole('button', { name: 'Waive carried amount' }));
    expect(within(panel).getByText(/does not reduce the loan balance/)).toBeTruthy();

    fireEvent.change(within(panel).getByLabelText('Amount to waive'), { target: { value: '30.00' } });
    fireEvent.change(within(panel).getByLabelText(/Reason/), { target: { value: 'no' } });
    fireEvent.click(within(panel).getByRole('button', { name: 'Confirm waiver' }));
    // The waiver form's problem is an error toast over the page.
    expect(await screen.findByText(/at least 5 characters/)).toBeTruthy();
    expect(apiMocks.waiveScheduledCarry).not.toHaveBeenCalled();

    fireEvent.change(within(panel).getByLabelText(/Reason/), { target: { value: 'Approved hardship waiver by admin' } });
    fireEvent.click(within(panel).getByRole('button', { name: 'Confirm waiver' }));
    await waitFor(() => expect(apiMocks.waiveScheduledCarry).toHaveBeenCalledWith(4, 30, 'Approved hardship waiver by admin'));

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

  it('allows waiving a carried amount on an every-payday loan left by a void and renders server warnings', async () => {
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
      carried_amount: '100.00',
      transactions: [],
    } as unknown as EmployeeLoan;

    const scheduleDetail: EmployeeLoanScheduleDetail = {
      deduction_schedule: 'every_payday',
      switch_on: true,
      can_manage: true,
      carried_amount: '100.00',
      carried_from: [{ pay_date: '2026-11-30', amount: '100.00' }],
      next_scheduled_payday: null,
      warnings: [
        {
          code: 'carried_on_every_payday',
          message: "Uniform deduction has $100.00 carried from a voided payroll, but it now deducts every payday, so the carried amount isn't collected. Waive it, or switch the loan back to the second payday to collect it.",
        },
        {
          code: 'carried_not_eligible',
          message: 'Uniform deduction has $100.00 carried. It is collected from the first deduction date, Dec 31, 2026.',
        },
      ],
      months: [],
      entries: [],
    };

    apiMocks.listLoans.mockResolvedValue({
      loans: [everyPaydayCarry],
      loan_schedules: [],
      setup_gaps: [],
      loan_schedules_enabled: true,
      can_manage_loan_schedule_exceptions: true,
    });
    apiMocks.getLoan.mockResolvedValue({ loan: everyPaydayCarry });
    apiMocks.getLoanSchedule.mockResolvedValue({ loan_schedule: scheduleDetail });

    render(<EmployeeLoans />);
    fireEvent.click(await screen.findByRole('button', { name: /Alex Rivera/ }));

    const panel = await screen.findByRole('region', { name: 'Scheduled deductions' });
    expect(await within(panel).findByText(/carried from a voided payroll, but it now deducts every payday/)).toBeTruthy();
    expect(within(panel).getByText(/collected from the first deduction date, Dec 31, 2026/)).toBeTruthy();

    fireEvent.click(within(panel).getByRole('button', { name: 'Waive carried amount' }));
    expect(within(panel).getByText('The waived amount will not be collected on future payrolls.')).toBeTruthy();
  });
  it('with the switch off, records a manual payment on a loan with a carried amount without the carry choice', async () => {
    const carriedLoan = {
      id: 5,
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
      carried_amount: '60.00',
      transactions: [],
    } as unknown as EmployeeLoan;

    apiMocks.listLoans.mockResolvedValue({
      loans: [carriedLoan],
      loan_schedules: [],
      setup_gaps: [],
      loan_schedules_enabled: false,
      can_manage_loan_schedule_exceptions: true,
    });
    apiMocks.getLoan.mockResolvedValue({ loan: carriedLoan });
    apiMocks.getLoanSchedule.mockResolvedValue({
      loan_schedule: {
        deduction_schedule: 'every_payday', switch_on: false, can_manage: true, carried_amount: '60.00',
        carried_from: [], next_scheduled_payday: null, warnings: [], months: [], entries: [],
      } satisfies EmployeeLoanScheduleDetail,
    });
    apiMocks.recordPayment.mockResolvedValue({ loan: { ...carriedLoan, current_balance: 850 }, amount_applied: 50 });

    render(<EmployeeLoans />);
    fireEvent.click(await screen.findByRole('button', { name: /Alex Rivera/ }));
    fireEvent.change(await screen.findByLabelText('Payment amount'), { target: { value: '50' } });
    expect(screen.queryByLabelText(/Apply to carried amount/)).toBeNull();

    fireEvent.click(screen.getByRole('button', { name: 'Record Payment' }));
    await waitFor(() => expect(apiMocks.recordPayment).toHaveBeenCalledWith(5, 50, undefined, undefined, undefined));
  });

  it('resets the schedule to every payday and sends no schedule when the loan only tracks a balance', async () => {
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
    fireEvent.change(screen.getByLabelText(/Employee/), { target: { value: '10' } });
    fireEvent.click(screen.getByLabelText('Second payday of each month'));

    fireEvent.change(screen.getByLabelText('Payroll deduction schedule'), { target: { value: '' } });
    expect(screen.queryByText('When to deduct')).toBeNull();
    fireEvent.change(screen.getByLabelText('Payroll deduction schedule'), { target: { value: 'new' } });
    expect((screen.getByLabelText('Every payday') as HTMLInputElement).checked).toBe(true);
    fireEvent.change(screen.getByLabelText('Payroll deduction schedule'), { target: { value: '' } });

    fireEvent.change(screen.getByLabelText(/Deduction name/), { target: { value: 'Truck loan' } });
    fireEvent.change(screen.getByLabelText(/Confirmed opening balance/), { target: { value: '1000' } });
    fireEvent.click(screen.getByRole('button', { name: 'Create Loan' }));

    await waitFor(() => expect(apiMocks.createLoan).toHaveBeenCalled());
    expect(apiMocks.createLoan.mock.calls[0][0]).not.toHaveProperty('deduction_schedule');
  });

  it('names the visible fields when the payment or first payday is missing', async () => {
    apiMocks.listLoans.mockResolvedValue({
      loans: [], loan_schedules: [], setup_gaps: [], loan_schedules_enabled: true, can_manage_loan_schedule_exceptions: true,
    });

    render(<EmployeeLoans />);
    fireEvent.click(await screen.findByRole('button', { name: /Set up deduction/ }));
    fireEvent.change(screen.getByLabelText(/Employee/), { target: { value: '10' } });
    fireEvent.change(screen.getByLabelText(/Deduction name/), { target: { value: 'Truck loan' } });
    fireEvent.change(screen.getByLabelText(/Confirmed opening balance/), { target: { value: '1000' } });
    fireEvent.click(screen.getByRole('button', { name: 'Create Loan' }));

    expect(await screen.findByText('Enter the Amount taken each time and the First deduction on or after date.')).toBeTruthy();
    expect(apiMocks.createLoan).not.toHaveBeenCalled();
  });

  it('shows the carried amount when resuming a paused loan', async () => {
    const pausedLoan = {
      id: 6,
      employee_id: 10,
      employee_name: 'Alex Rivera',
      name: 'Truck loan',
      tracking_mode: 'balance_tracked',
      status: 'suspended',
      opening_balance: 1000,
      current_balance: 900,
      payment_amount: 100,
      scheduled: true,
      schedule_active: false,
      deduction_schedule: 'second_payday_of_month',
      carried_amount: '60.00',
      transactions: [],
    } as unknown as EmployeeLoan;

    apiMocks.listLoans.mockResolvedValue({
      loans: [pausedLoan], loan_schedules: [], setup_gaps: [], loan_schedules_enabled: true, can_manage_loan_schedule_exceptions: true,
    });
    apiMocks.getLoan.mockResolvedValue({ loan: pausedLoan });
    apiMocks.getLoanSchedule.mockRejectedValue(new Error('not needed'));

    render(<EmployeeLoans />);
    fireEvent.click(await screen.findByRole('button', { name: /Alex Rivera/ }));
    fireEvent.click(await screen.findByRole('button', { name: 'Resume' }));

    const dialog = screen.getByRole('dialog', { name: 'Resume?' });
    expect(dialog.textContent).toContain('Truck loan has $60.00 carried from earlier paydays. It can be collected on an eligible scheduled payday.');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
    expect(apiMocks.reactivate).not.toHaveBeenCalled();
  });

  it('confirms pausing and resuming a deduction', async () => {
    const activeLoan = { id: 6, employee_id: 10, employee_name: 'Alex Rivera', name: 'Truck loan', tracking_mode: 'balance_tracked', status: 'active',
      opening_balance: 1000, current_balance: 900, payment_amount: 100, scheduled: false, carried_amount: '0', transactions: [] } as unknown as EmployeeLoan;
    const pausedLoan = { ...activeLoan, status: 'suspended' } as unknown as EmployeeLoan;
    apiMocks.listLoans.mockResolvedValue({ loans: [activeLoan], loan_schedules: [], setup_gaps: [], loan_schedules_enabled: false, can_manage_loan_schedule_exceptions: true });
    apiMocks.getLoan.mockResolvedValue({ loan: activeLoan });
    apiMocks.suspend.mockResolvedValue({ loan: pausedLoan });
    apiMocks.reactivate.mockResolvedValue({ loan: activeLoan, affected_payrolls: [approvedPayroll] });

    render(<EmployeeLoans />);
    fireEvent.click(await screen.findByRole('button', { name: /Alex Rivera/ }));
    await screen.findByRole('button', { name: 'Pause' });
    apiMocks.getLoan.mockResolvedValue({ loan: pausedLoan });
    apiMocks.listLoans.mockResolvedValue({ loans: [pausedLoan], loan_schedules: [], setup_gaps: [], loan_schedules_enabled: false, can_manage_loan_schedule_exceptions: true });
    fireEvent.click(screen.getByRole('button', { name: 'Pause' }));
    fireEvent.click(within(screen.getByRole('dialog', { name: 'Pause?' })).getByRole('button', { name: 'Pause' }));
    expect(await screen.findByText("Truck loan paused. It won't be taken from paychecks until you resume it.")).toBeTruthy();

    apiMocks.getLoan.mockResolvedValue({ loan: activeLoan });
    apiMocks.listLoans.mockResolvedValue({ loans: [activeLoan], loan_schedules: [], setup_gaps: [], loan_schedules_enabled: false, can_manage_loan_schedule_exceptions: true });
    fireEvent.click(await screen.findByRole('button', { name: 'Resume' }));
    fireEvent.click(within(screen.getByRole('dialog', { name: 'Resume?' })).getByRole('button', { name: 'Resume' }));
    expect(await screen.findByText('Deductions restarted for Alex Rivera · Truck loan.')).toBeTruthy();
    expect(screen.queryByText('Failed to resume deduction')).toBeNull();
    expect((await screen.findByRole('link', { name: 'Nov 16 – 30, 2026' })).getAttribute('href')).toBe('/companies/17/pay-runs/92/work');
    expect(screen.getByText(/was approved without this deduction/)).toBeTruthy();

    // Pausing again makes "recalculate to include it" untrue, so the notice goes.
    apiMocks.getLoan.mockResolvedValue({ loan: pausedLoan });
    apiMocks.listLoans.mockResolvedValue({ loans: [pausedLoan], loan_schedules: [], setup_gaps: [], loan_schedules_enabled: false, can_manage_loan_schedule_exceptions: true });
    fireEvent.click(await screen.findByRole('button', { name: 'Pause' }));
    fireEvent.click(within(screen.getByRole('dialog', { name: 'Pause?' })).getByRole('button', { name: 'Pause' }));
    await waitFor(() => expect(screen.queryByRole('status', { name: 'Payrolls to recalculate' })).toBeNull());
    expect(await screen.findByRole('button', { name: 'Resume' })).toBeTruthy();
  });

  it('says the payrolls could not be checked when the deduction restarted but the check failed', async () => {
    const pausedLoan = { id: 6, employee_id: 10, employee_name: 'Alex Rivera', name: 'Truck loan', tracking_mode: 'balance_tracked', status: 'suspended',
      opening_balance: 1000, current_balance: 900, payment_amount: 100, scheduled: false, carried_amount: '0', transactions: [] } as unknown as EmployeeLoan;
    const activeLoan = { ...pausedLoan, status: 'active' } as unknown as EmployeeLoan;
    apiMocks.listLoans.mockResolvedValue({ loans: [pausedLoan], loan_schedules: [], setup_gaps: [], loan_schedules_enabled: false, can_manage_loan_schedule_exceptions: true });
    apiMocks.getLoan.mockResolvedValue({ loan: pausedLoan });
    apiMocks.reactivate.mockResolvedValue({ loan: activeLoan, affected_payrolls: null });

    render(<EmployeeLoans />);
    fireEvent.click(await screen.findByRole('button', { name: /Alex Rivera/ }));
    fireEvent.click(await screen.findByRole('button', { name: 'Resume' }));
    fireEvent.click(within(screen.getByRole('dialog', { name: 'Resume?' })).getByRole('button', { name: 'Resume' }));

    const notice = within(await screen.findByRole('status', { name: 'Payrolls to recalculate' }));
    expect(notice.getByText('Deductions restarted for Alex Rivera · Truck loan.')).toBeTruthy();
    expect(notice.getByText(/couldn’t check this client’s open payrolls/)).toBeTruthy();
    expect(screen.queryByText('Failed to resume deduction')).toBeNull();
  });

  it('holds the status buttons while a payment is being recorded', async () => {
    const activeLoan = { id: 6, employee_id: 10, employee_name: 'Alex Rivera', name: 'Truck loan', tracking_mode: 'balance_tracked', status: 'active',
      opening_balance: 1000, current_balance: 900, payment_amount: 100, scheduled: false, carried_amount: '0', transactions: [] } as unknown as EmployeeLoan;
    apiMocks.listLoans.mockResolvedValue({ loans: [activeLoan], loan_schedules: [], setup_gaps: [], loan_schedules_enabled: false, can_manage_loan_schedule_exceptions: true });
    apiMocks.getLoan.mockResolvedValue({ loan: activeLoan });
    let finish: (value: unknown) => void = () => {};
    apiMocks.recordPayment.mockReturnValue(new Promise(resolve => { finish = resolve; }));
    render(<EmployeeLoans />);
    fireEvent.click(await screen.findByRole('button', { name: /Alex Rivera/ }));
    fireEvent.change(await screen.findByLabelText('Payment amount'), { target: { value: '50' } });
    fireEvent.click(screen.getByRole('button', { name: 'Record Payment' }));
    const held = (name: string): boolean => (screen.getByRole('button', { name }) as HTMLButtonElement).disabled;
    await waitFor(() => expect(held('Mark Paid Off')).toBe(true));
    expect(held('Pause')).toBe(true);
    finish({ loan: { ...activeLoan, current_balance: 850 }, amount_applied: 50 });
    await waitFor(() => expect(held('Mark Paid Off')).toBe(false));
  });

  it('warns once when a pause is saved but the loan list does not reload', async () => {
    const activeLoan = { id: 6, employee_id: 10, employee_name: 'Alex Rivera', name: 'Truck loan', tracking_mode: 'balance_tracked', status: 'active',
      opening_balance: 1000, current_balance: 900, payment_amount: 100, scheduled: false, carried_amount: '0', transactions: [] } as unknown as EmployeeLoan;
    apiMocks.listLoans.mockResolvedValue({ loans: [activeLoan], loan_schedules: [], setup_gaps: [], loan_schedules_enabled: false, can_manage_loan_schedule_exceptions: true });
    apiMocks.getLoan.mockResolvedValue({ loan: activeLoan });
    apiMocks.suspend.mockResolvedValue({ loan: { ...activeLoan, status: 'suspended' } });

    render(<EmployeeLoans />);
    fireEvent.click(await screen.findByRole('button', { name: /Alex Rivera/ }));
    await screen.findByRole('button', { name: 'Pause' });
    apiMocks.listLoans.mockRejectedValueOnce(new Error('Could not load employee loans'));
    fireEvent.click(screen.getByRole('button', { name: 'Pause' }));
    fireEvent.click(within(screen.getByRole('dialog', { name: 'Pause?' })).getByRole('button', { name: 'Pause' }));

    expect(await screen.findByText("Truck loan paused. It won't be taken from paychecks until you resume it. The page couldn't refresh; reload to see the latest.")).toBeTruthy();
    expect(screen.queryByText('Could not load employee loans')).toBeNull();
    expect(screen.queryByRole('alert')).toBeNull();
  });
});

describe('undoing a paid-off loan', () => {
  const paidLoan: EmployeeLoan = {
    id: 51, employee_id: 10, employee_name: 'Alex Rivera', name: 'Tool loan',
    tracking_mode: 'balance_tracked', status: 'paid_off', original_amount: 400,
    current_balance: 0, principal_amount_known: true, carried_amount: '0.00',
    created_at: '2026-11-01', updated_at: '2026-11-20',
    transactions: [{
      id: 301, transaction_type: 'payment', source: 'manual', amount: 287.10,
      transaction_date: '2026-11-20', created_at: '2026-11-20',
    }],
    payoff_undo: {
      allowed: true, kind: 'recorded_payment', payoff_date: '2026-11-20',
      balance_to_restore: '287.10', carry_to_restore: '45.25', version: 'payoff-version',
    },
  };

  const openLoan = async (loan = paidLoan) => {
    apiMocks.listLoans.mockResolvedValue({ loans: [loan] });
    apiMocks.getLoan.mockResolvedValue({ loan });
    render(<EmployeeLoans />);
    fireEvent.change(screen.getByRole('combobox', { name: 'Filter loans by status' }), { target: { value: 'paid_off' } });
    fireEvent.click(await screen.findByRole('button', { name: /Alex Rivera.*Tool loan/ }));
  };

  const openDialog = async () => {
    await openLoan();
    fireEvent.click(await screen.findByRole('button', { name: 'Undo paid off' }));
    return within(await screen.findByRole('dialog', { name: 'Undo paid off?' }));
  };

  it('shows the worker, loan, exact balance and carry, and requires a choice and reason', async () => {
    const dialog = await openDialog();
    expect(dialog.getByText(/Alex Rivera · Tool loan.*takes back the \$287\.10 payment recorded for Nov 20, 2026/)).toBeTruthy();
    expect(dialog.getByText(/The balance goes back to \$287\.10.*\$45\.25 carried/)).toBeTruthy();
    expect(dialog.getByText(/Every-payday payrolls take only the regular deduction, not the carried amount/)).toBeTruthy();
    expect(dialog.queryByText(/Mark Paid Off action/)).toBeNull();
    const start = dialog.getByRole('radio', { name: /Start taking deductions again/ }) as HTMLInputElement;
    const pause = dialog.getByRole('radio', { name: /Keep deductions paused/ }) as HTMLInputElement;
    expect([start.checked, pause.checked]).toEqual([false, false]);

    fireEvent.click(dialog.getByRole('button', { name: 'Undo paid off' }));
    expect(dialog.getByRole('alert').textContent).toBe('Choose what happens to deductions.');
    fireEvent.click(start);
    fireEvent.click(dialog.getByRole('button', { name: 'Undo paid off' }));
    expect(dialog.getByRole('alert').textContent).toBe('Enter a reason.');
    expect(apiMocks.undoPaidOff).not.toHaveBeenCalled();
  });

  it('names Mark Paid Off when the server identified that action', async () => {
    await openLoan({
      ...paidLoan,
      payoff_undo: { allowed: true, kind: 'marked_paid_off', payoff_date: '2026-11-20',
        balance_to_restore: '287.10', carry_to_restore: '0.00', version: 'payoff-version' },
    });
    fireEvent.click(await screen.findByRole('button', { name: 'Undo paid off' }));
    expect(screen.getByText(/This undoes the Mark Paid Off action from Nov 20, 2026/)).toBeTruthy();
  });

  it.each([
    ['active', /Start taking deductions again/, /Deductions restarted for Alex Rivera · Tool loan/],
    ['suspended', /Keep deductions paused/, /Deductions are paused/],
  ] as const)('submits the explicit %s choice and refreshes the visible loan', async (status, choice, message) => {
    apiMocks.getLoanSchedule.mockResolvedValue({ loan_schedule: {} });
    const dialog = await openDialog();
    const reopened: EmployeeLoan = { ...paidLoan, status, current_balance: 287.10, payoff_undo: undefined };
    const affected_payrolls = status === 'active' ? [approvedPayroll, {
      ...approvedPayroll, id: 91, status: 'calculated', start_date: '2026-11-01', end_date: '2026-11-15',
    }] : [];
    apiMocks.undoPaidOff.mockResolvedValue({ loan: reopened, affected_payrolls });
    apiMocks.listLoans.mockResolvedValue({ loans: [reopened] });

    fireEvent.click(dialog.getByRole('radio', { name: choice }));
    fireEvent.change(dialog.getByLabelText('Reason (required)'), { target: { value: ' Wrong worker ' } });
    fireEvent.click(dialog.getByRole('button', { name: 'Undo paid off' }));

    expect(await screen.findByText(message)).toBeTruthy();
    expect(apiMocks.undoPaidOff).toHaveBeenCalledExactlyOnceWith(51, status, 'Wrong worker', 'payoff-version');
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect((screen.getByRole('combobox', { name: 'Filter loans by status' }) as HTMLSelectElement).value).toBe(status);
    expect(await screen.findByRole('button', { name: /Alex Rivera.*Tool loan/ })).toBeTruthy();
    if (status === 'active') {
      const notice = within(screen.getByRole('status', { name: 'Payrolls to recalculate' }));
      expect(notice.getByRole('link', { name: 'Nov 16 – 30, 2026' }).getAttribute('href')).toBe('/companies/17/pay-runs/92/work');
      expect(notice.getByText(/was approved without this deduction.*Unapprove and recalculate/)).toBeTruthy();
      expect(notice.getByText(/was calculated without this deduction.*Recalculate/)).toBeTruthy();
      fireEvent.click(notice.getByRole('button', { name: 'Dismiss' }));
    }
    expect(screen.queryByRole('status', { name: 'Payrolls to recalculate' })).toBeNull();
  });

  it('refreshes the loan detail and list when another staff member already undid the payoff', async () => {
    const dialog = await openDialog();
    const reopened: EmployeeLoan = { ...paidLoan, status: 'active', current_balance: 287.10, payoff_undo: undefined };
    apiMocks.undoPaidOff.mockRejectedValue(new ApiError('This loan is no longer paid off.', 422, undefined, {
      code: 'loan_no_longer_paid_off',
    }));
    apiMocks.getLoan.mockResolvedValue({ loan: reopened });
    apiMocks.listLoans.mockResolvedValue({ loans: [reopened] });

    fireEvent.click(dialog.getByRole('radio', { name: /Start taking deductions again/ }));
    fireEvent.change(dialog.getByLabelText('Reason (required)'), { target: { value: 'Wrong worker' } });
    fireEvent.click(dialog.getByRole('button', { name: 'Undo paid off' }));

    expect(await screen.findByText('This loan is no longer paid off.')).toBeTruthy();
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(apiMocks.getLoan).toHaveBeenCalledTimes(2);
    expect(apiMocks.listLoans).toHaveBeenLastCalledWith({ status: 'active' });
    expect((await screen.findByRole('button', { name: /Alex Rivera.*Tool loan/ })).textContent).toContain('Balance: $287.10');
    expect(screen.queryByRole('button', { name: 'Undo paid off' })).toBeNull();
  });

  it.each([
    ['Payment amount', 'Record Payment', 'recordPayment'],
    ['Addition amount', 'Add to Loan', 'recordAddition'],
  ] as const)('disables Undo while %s is being saved', async (inputLabel, buttonLabel, method) => {
    const active: EmployeeLoan = { ...paidLoan, id: 52, name: 'Active loan', status: 'active', payoff_undo: undefined, current_balance: 100 };
    apiMocks.listLoans.mockResolvedValue({ loans: [active, paidLoan] });
    apiMocks.getLoan.mockImplementation(async (id: number) => ({ loan: id === paidLoan.id ? paidLoan : active }));
    let finish: (value: unknown) => void = () => {};
    apiMocks[method].mockReturnValue(new Promise(resolve => { finish = resolve; }));
    render(<EmployeeLoans />);
    fireEvent.change(screen.getByRole('combobox', { name: 'Filter loans by status' }), { target: { value: '' } });
    fireEvent.click(await screen.findByRole('button', { name: /Alex Rivera.*Active loan/ }));
    fireEvent.change(await screen.findByLabelText(inputLabel), { target: { value: '50' } });
    fireEvent.click(screen.getByRole('button', { name: buttonLabel }));

    fireEvent.click(screen.getByRole('button', { name: /Alex Rivera.*Tool loan/ }));
    const undo = await screen.findByRole('button', { name: 'Undo paid off' }) as HTMLButtonElement;
    expect(undo.disabled).toBe(true);
    finish({ loan: active, amount_applied: 50 });
    await waitFor(() => expect(apiMocks.listLoans).toHaveBeenCalledTimes(3));
  });

  it('sends one request on a double click and keeps the reason and choice after an error', async () => {
    let rejectRequest: (error: Error) => void = () => {};
    apiMocks.undoPaidOff.mockReturnValue(new Promise((_resolve, reject) => { rejectRequest = reject; }));
    const dialog = await openDialog();
    const reason = dialog.getByLabelText('Reason (required)') as HTMLTextAreaElement;
    const choice = dialog.getByRole('radio', { name: /Keep deductions paused/ }) as HTMLInputElement;
    fireEvent.click(choice);
    fireEvent.change(reason, { target: { value: 'Wrong worker' } });

    const button = dialog.getByRole('button', { name: 'Undo paid off' });
    fireEvent.click(button);
    fireEvent.click(button);
    expect(apiMocks.undoPaidOff).toHaveBeenCalledTimes(1);
    rejectRequest(new Error('This loan changed after the payoff.'));

    expect((await dialog.findByRole('alert')).textContent).toBe('This loan changed after the payoff.');
    expect(reason.value).toBe('Wrong worker');
    expect(choice.checked).toBe(true);
  });

  it('shows the server explanation in place of the Undo button when payroll paid it off', async () => {
    const explanation = 'Payroll paid off this loan. Void or correct that payroll to restore the balance.';
    await openLoan({ ...paidLoan, payoff_undo: { allowed: false, reason: explanation } });
    expect(await screen.findByText(explanation)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Undo paid off' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Delete Accidental Loan' })).toBeNull();
  });
});
