// @vitest-environment jsdom
import { cleanup, fireEvent, render as rtlRender, screen, waitFor, type RenderOptions } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { LoanScheduleRunBoard, PayPeriod } from '@/types';
import { PayRunLoanScheduleCards } from './PayRunLoanScheduleCards';
import { FeedbackProvider } from '@/components/ui/action-feedback';
const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) => rtlRender(ui, { wrapper: FeedbackProvider, ...options });

const apiMocks = vi.hoisted(() => ({
  createPayPeriod: vi.fn(),
  createLoanScheduleDecision: vi.fn(),
  revokeLoanScheduleDecision: vi.fn(),
}));

vi.mock('@/services/api', () => ({
  payPeriodsApi: {
    create: apiMocks.createPayPeriod,
    createLoanScheduleDecision: apiMocks.createLoanScheduleDecision,
    revokeLoanScheduleDecision: apiMocks.revokeLoanScheduleDecision,
  },
}));

function makePayPeriod(): PayPeriod {
  return {
    id: 42,
    company_id: 7,
    start_date: '2027-12-01',
    end_date: '2027-12-15',
    pay_date: '2027-12-15',
    status: 'calculated',
    run_purpose: 'regular',
    includes_base_salary: true,
    includes_recurring_items: true,
  } as unknown as PayPeriod;
}

function makeBoard(overrides: Partial<LoanScheduleRunBoard> = {}): LoanScheduleRunBoard {
  return {
    enabled: true,
    pay_period_id: 42,
    month: '2027-12-01',
    payday_run: true,
    editable: true,
    can_manage: true,
    slot: {
      status: 'scheduled',
      basis: 'schedule',
      decision_id: null,
      blocked_reason: null,
      calendar_status: 'scheduled',
      payday_position: 2,
      reason: null,
      detail: {},
      rows: [],
    },
    cards: [],
    collect: {
      available: false,
      active_decision_id: null,
      applied: false,
      carried: [],
    },
    correction_notice: null,
    decisions: [],
    lines: [],
    ...overrides,
  };
}

beforeEach(() => {
  vi.clearAllMocks();
});

afterEach(cleanup);

describe('PayRunLoanScheduleCards', () => {
  it('renders nothing when the company switch is off and there are no blocking cards', () => {
    const { container } = render(
      <PayRunLoanScheduleCards
        payPeriod={makePayPeriod()}
        loanSchedule={makeBoard({ enabled: false, cards: [] })}
      />
    );
    expect(container.firstChild).toBeNull();
  });

  it('renders the Dec 31 holiday year-end card with one-click draft creation and yes/no fallback', async () => {
    const onChanged = vi.fn();
    apiMocks.createPayPeriod.mockResolvedValue({ pay_period: { id: 99 } });
    apiMocks.createLoanScheduleDecision.mockResolvedValue({ decision: { id: 1 }, loan_schedule: makeBoard() });

    render(
      <PayRunLoanScheduleCards
        payPeriod={makePayPeriod()}
        loanSchedule={makeBoard({
          slot: {
            status: 'needs_review',
            basis: 'schedule',
            decision_id: null,
            blocked_reason: null,
            calendar_status: 'needs_review',
            payday_position: null,
            reason: 'possible_paydays_disagree',
            detail: {},
            rows: [],
          },
          cards: [{
            type: 'needs_review',
            blocking: true,
            answered_by_decision_id: null,
            reason: 'possible_paydays_disagree',
            rows: [],
            question: "Is this payroll December's scheduled loan payday (the second payday of December, or the only one)?",
            message: "December's scheduled loan payday needs review on this payroll. Answer it on the run board.",
            actions: ['create_draft_payroll', 'scheduled_payday', 'not_scheduled_payday'],
            uncreated_period_ends: ['2027-12-31'],
            create_first: 'Create the payroll for the period ending Dec 31 with its pay date, and this question goes away.',
            year_end: {
              period_start: '2027-12-16',
              period_end: '2027-12-31',
              scheduled_on: '2027-12-31',
              proposed_on: '2028-01-03',
              closure: "New Year's Day",
              question: 'Dec 31, 2027 is a bank holiday. Will the Dec 16–31 payroll be paid on Fri Dec 31, 2027 (2027 W-2) or Mon Jan 3, 2028 (2028 W-2)?',
            },
          }],
        })}
        onChanged={onChanged}
      />
    );

    expect(screen.getByText(/Dec 31, 2027 is a bank holiday\. Will the Dec 16–31 payroll be paid on/)).toBeTruthy();
    expect(screen.getByLabelText('Fri Dec 31, 2027 (2027 W-2)')).toBeTruthy();
    expect(screen.getByLabelText('Mon Jan 3, 2028 (2028 W-2)')).toBeTruthy();

    fireEvent.click(screen.getByLabelText('Mon Jan 3, 2028 (2028 W-2)'));
    fireEvent.click(screen.getByRole('button', { name: 'Create the Dec 16–31 draft payroll with this pay date' }));

    await waitFor(() => expect(apiMocks.createPayPeriod).toHaveBeenCalledWith(
      {
        start_date: '2027-12-16',
        end_date: '2027-12-31',
        pay_date: '2028-01-03',
        run_purpose: 'regular',
      },
      true,
      7
    ));
    expect(onChanged).toHaveBeenCalled();
    expect(await screen.findByText(/Created the .* draft payroll paid on/)).toBeTruthy();

    // Yes/No fallback still works once the draft save has finished.
    await waitFor(() => expect(screen.getByRole('button', { name: 'Yes' })).toHaveProperty('disabled', false));
    fireEvent.click(screen.getByRole('button', { name: 'Yes' }));
    fireEvent.change(screen.getByLabelText(/Reason/), { target: { value: 'Client confirmed Dec 15 is the only 2027 December payday' } });
    fireEvent.click(screen.getByRole('button', { name: 'Confirm Yes (scheduled payday)' }));

    await waitFor(() => expect(apiMocks.createLoanScheduleDecision).toHaveBeenCalledWith(
      42,
      { decision: 'scheduled_payday', reason: 'Client confirmed Dec 15 is the only 2027 December payday' },
      7
    ));
  });

  it('lists only affected loans on the missed-month card and submits their exact covers pairs', async () => {
    apiMocks.createLoanScheduleDecision.mockResolvedValue({ decision: { id: 8 }, loan_schedule: makeBoard() });

    render(
      <PayRunLoanScheduleCards
        payPeriod={makePayPeriod()}
        loanSchedule={makeBoard({
          month: '2026-12-01',
          cards: [{
            type: 'missed_month',
            blocking: true,
            month: '2026-11-01',
            slot_pay_date: '2026-11-15',
            message: "November's scheduled payday was Nov 15, and November's loan installment wasn't taken for this employee: Employee A (Truck loan $100.00).",
            action_label: "Take November's installment on this payroll",
            loans: [{
              employee_id: 1,
              employee_name: 'Employee A',
              employee_loan_id: 101,
              loan_name: 'Truck loan',
              amount: '100.00',
              covered: false,
              decision_id: null,
            }],
            covers: [{ employee_loan_id: 101, month: '2026-11-01' }],
            actions: ['take_missed_month'],
          }],
        })}
      />
    );

    expect(screen.getByText(/November's scheduled payday was Nov 15/)).toBeTruthy();
    expect(screen.getAllByText(/Employee A/).length).toBeGreaterThan(0);
    expect(screen.getAllByText(/Truck loan \$100\.00/).length).toBeGreaterThan(0);

    fireEvent.click(screen.getByRole('button', { name: "Take November's installment on this payroll" }));
    fireEvent.change(screen.getByLabelText(/Reason/), { target: { value: 'Take missed November installment on Dec 1' } });
    fireEvent.click(screen.getAllByRole('button', { name: "Take November's installment on this payroll" })[0]);

    await waitFor(() => expect(apiMocks.createLoanScheduleDecision).toHaveBeenCalledWith(
      42,
      {
        decision: 'take_missed_month',
        reason: 'Take missed November installment on Dec 1',
        covers: [{ employee_loan_id: 101, month: '2026-11-01' }],
      },
      7
    ));
  });

  it('renders already_recorded, later_month_recorded, duplicate_period, off-cycle collect, correction notice, and revoke', async () => {
    apiMocks.createLoanScheduleDecision.mockResolvedValue({ decision: { id: 12 }, loan_schedule: makeBoard() });
    apiMocks.revokeLoanScheduleDecision.mockResolvedValue({ decision: { id: 5 }, loan_schedule: makeBoard() });

    render(
      <PayRunLoanScheduleCards
        payPeriod={makePayPeriod()}
        loanSchedule={makeBoard({
          correction_notice: 'The payroll this corrects took scheduled loan deductions. They will carry to Dec 31, 2026 unless you collect them on this run.',
          collect: {
            available: true,
            active_decision_id: null,
            applied: false,
            carried: [{ employee_loan_id: 101, employee_name: 'Employee A', loan_name: 'Truck loan', amount: '30.00' }],
          },
          cards: [
            {
              type: 'already_recorded',
              blocking: true,
              loans: [{ employee_loan_id: 101, employee_id: 1, employee_name: 'Employee A', loan_name: 'Truck loan' }],
              recorded_pay_period_id: 801,
              recorded_pay_date: '2026-11-15',
              message: "November's scheduled loan deduction was already recorded on the Nov 15 payroll.",
              actions: ['change_pay_date', 'void_and_redo', 'not_scheduled_payday'],
            },
            {
              type: 'later_month_recorded',
              blocking: true,
              loans: [{ employee_loan_id: 101, employee_id: 1, employee_name: 'Employee A', loan_name: 'Truck loan' }],
              recorded_pay_period_id: 815,
              recorded_pay_date: '2026-12-15',
              message: "December's scheduled loan deduction was already recorded on the Dec 15 payroll.",
              actions: ['void_and_redo', 'change_pay_date'],
            },
            {
              type: 'duplicate_period',
              blocking: true,
              message: 'Two regular payrolls cover the period ending Nov 30 (#812 and #815). Delete or void one.',
              duplicates: [{ period_end: '2026-11-30', pay_period_ids: [812, 815] }],
            },
          ],
          decisions: [{
            id: 5,
            decision: 'scheduled_payday',
            covers: [],
            reason: 'Confirmed by payroll admin',
            decided_by: 'Payroll Admin',
            created_at: '2026-12-01T10:00:00Z',
            revoked_at: null,
            revoked_by: null,
            revoke_reason: null,
            applied: true,
          }],
        })}
      />
    );

    expect(screen.getByText(/The payroll this corrects took scheduled loan deductions\. They will carry to Dec 31, 2026 unless you collect them on this run\./)).toBeTruthy();
    expect(screen.getByRole('button', { name: 'This payroll takes no scheduled installment' })).toBeTruthy();
    expect(screen.getByText(/Two regular payrolls cover the period ending Nov 30/)).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Collect carried loan amounts on this run' }));
    fireEvent.change(screen.getByLabelText(/Reason/), { target: { value: 'Collect carried loan on bonus run' } });
    fireEvent.click(screen.getByRole('button', { name: 'Collect carried loan amounts' }));

    await waitFor(() => expect(apiMocks.createLoanScheduleDecision).toHaveBeenCalledWith(
      42,
      { decision: 'collect_carried_on_run', reason: 'Collect carried loan on bonus run' },
      7
    ));

    fireEvent.click(screen.getByRole('button', { name: 'Revoke' }));
    fireEvent.change(screen.getByLabelText(/Reason to revoke/), { target: { value: 'Dec 31 run created instead' } });
    fireEvent.click(screen.getByRole('button', { name: 'Confirm revoke' }));

    await waitFor(() => expect(apiMocks.revokeLoanScheduleDecision).toHaveBeenCalledWith(
      42,
      5,
      'Dec 31 run created instead',
      7
    ));
  });
  it('asks for a recalculation when a saved loan line is stale', () => {
    const staleLine = {
      payroll_item_id: 1, employee_id: 1, employee_name: 'Employee A', employee_loan_id: 101, loan_name: 'Truck loan',
      slot_status: 'scheduled' as const, blocked_reason: null, scheduled_amount: '100.00', missed: [], missed_amount: '0.00',
      carried_in: '0.00', carried_from: [], target: '100.00', taken: '100.00', calculated: true, stale: true,
    };
    const { rerender } = render(
      <PayRunLoanScheduleCards payPeriod={makePayPeriod()} loanSchedule={makeBoard({ lines: [staleLine] })} />
    );
    expect(screen.getByText(/Recalculate this payroll before approving\./)).toBeTruthy();

    rerender(<PayRunLoanScheduleCards payPeriod={makePayPeriod()} loanSchedule={makeBoard({ editable: false, lines: [staleLine] })} />);
    expect(screen.queryByText(/Recalculate this payroll before approving\./)).toBeNull();
  });

  it('tells staff who cannot decide to ask an administrator or accountant on every blocking card', () => {
    render(
      <PayRunLoanScheduleCards
        payPeriod={makePayPeriod()}
        loanSchedule={makeBoard({
          can_manage: false,
          cards: [
            {
              type: 'missed_month',
              blocking: true,
              month: '2026-11-01',
              slot_pay_date: '2026-11-15',
              message: "November's loan installment wasn't taken.",
              action_label: "Take November's installment on this payroll",
              loans: [],
              covers: [{ employee_loan_id: 101, month: '2026-11-01' }],
              actions: ['take_missed_month'],
            },
            {
              type: 'already_recorded',
              blocking: true,
              message: "December's installment was already recorded.",
              actions: ['not_scheduled_payday'],
            },
            {
              type: 'needs_review',
              blocking: true,
              answered_by_decision_id: null,
              reason: 'possible_paydays_disagree',
              rows: [],
              question: "Is this payroll December's scheduled loan payday?",
              message: 'Needs review.',
              actions: ['create_draft_payroll', 'scheduled_payday', 'not_scheduled_payday'],
              uncreated_period_ends: ['2027-12-31'],
              create_first: null,
              year_end: {
                period_start: '2027-12-16',
                period_end: '2027-12-31',
                scheduled_on: '2027-12-31',
                proposed_on: '2028-01-03',
                closure: "New Year's Day",
                question: 'Dec 31, 2027 is a bank holiday.',
              },
            },
          ],
        } as unknown as Partial<LoanScheduleRunBoard>)}
      />
    );

    expect(screen.queryByRole('button', { name: "Take November's installment on this payroll" })).toBeNull();
    expect(screen.getByText(/Ask an administrator or accountant to decide whether to take the missed installment/)).toBeTruthy();
    expect(screen.getByText(/Ask an administrator or accountant to confirm this payroll takes no scheduled installment/)).toBeTruthy();
    expect(screen.getByText(/Ask an administrator or accountant to answer the loan question for this payday/)).toBeTruthy();
  });
});
