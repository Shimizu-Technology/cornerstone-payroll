// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { NamedLoanInputs } from './NamedLoanInputs';
import { refreshDefaultNamedLoanDrafts } from '@/lib/loan-schedules';
import type { NamedLoanOption } from '@/types';

afterEach(cleanup);
const option: NamedLoanOption = { employee_id: 1, loan_id: 2, name: 'Employee Loan', tracking_mode: 'balance_tracked', current_balance: 3259.97, scheduled_amount: 300, current_amount: 0, eligible: true, mode: 'default' };

it('offers the saved loan on a special run without enabling unrelated recurring setup', () => {
  const onChange = vi.fn();
  render(<NamedLoanInputs options={[option]} drafts={{}} includesRecurring={false} onChange={onChange} />);
  expect(screen.getByText(/Balance \$3,259.97/)).toBeTruthy();
  expect(screen.getByRole('option', { name: 'No repayment — recurring setup excluded' })).toBeTruthy();
  fireEvent.change(screen.getByLabelText('Employee Loan repayment choice'), { target: { value: 'override' } });
  expect(onChange).toHaveBeenCalledWith(2, { mode: 'override', amount: 300 });
});

it('supports an explicit zero without pausing the future loan schedule', () => {
  const onChange = vi.fn();
  render(<NamedLoanInputs options={[option]} drafts={{ '2': { mode: 'override', amount: 300 } }} includesRecurring onChange={onChange} />);
  const input = screen.getByLabelText('Employee Loan repayment amount');
  fireEvent.change(input, { target: { value: '0' } });
  fireEvent.blur(input);
  expect(onChange).toHaveBeenCalledWith(2, { mode: 'override', amount: 0 });
});

it('shows why an unavailable loan only permits skipping the repayment', () => {
  render(<NamedLoanInputs options={[{ ...option, eligible: false, unavailable_reason: 'First repayment is after this payday.' }]} drafts={{}} includesRecurring onChange={vi.fn()} />);
  expect(screen.getByText('First repayment is after this payday.')).toBeTruthy();
  expect((screen.getByLabelText('Employee Loan repayment choice') as HTMLSelectElement).disabled).toBe(false);
  expect(screen.getByRole('option', { name: 'Skip repayment for this payroll ($0)' })).toBeTruthy();
});

it('requires an intentional amount when a per-run repayment input is cleared', () => {
  const onChange = vi.fn();
  render(<NamedLoanInputs options={[option]} drafts={{ '2': { mode: 'override', amount: 300 } }} includesRecurring onChange={onChange} />);
  fireEvent.change(screen.getByLabelText('Employee Loan repayment amount'), { target: { value: '' } });
  expect(onChange).toHaveBeenCalledWith(2, { mode: 'override', amount: null });
});


it('allows clearing a saved override after the loan schedule becomes unavailable', () => {
  const onChange = vi.fn();
  const stopped = { ...option, eligible: false, mode: 'override' as const, requested_amount: 300, unavailable_reason: 'Loan schedule was stopped.' };
  render(<NamedLoanInputs options={[stopped]} drafts={{ '2': { mode: 'override', amount: 300 } }} includesRecurring onChange={onChange} />);
  expect(screen.getByText(/This saved repayment is no longer available/)).toBeTruthy();
  fireEvent.change(screen.getByLabelText('Employee Loan repayment choice'), { target: { value: 'default' } });
  expect(onChange).toHaveBeenCalledWith(2, { mode: 'default', amount: 0 });
  fireEvent.change(screen.getByLabelText('Employee Loan repayment amount'), { target: { value: '0' } });
  expect(onChange).toHaveBeenCalledWith(2, { mode: 'override', amount: 0 });
  onChange.mockClear();
  fireEvent.change(screen.getByLabelText('Employee Loan repayment amount'), { target: { value: '200' } });
  expect(onChange).toHaveBeenCalledWith(2, { mode: 'override', amount: 0 });
});

const scheduledBase: NamedLoanOption = {
  employee_id: 1,
  loan_id: 9,
  name: 'Truck loan',
  tracking_mode: 'balance_tracked',
  current_balance: 1000,
  scheduled_amount: 100,
  line_scheduled_amount: 100,
  current_amount: 0,
  eligible: true,
  mode: 'default',
  deduction_schedule: 'second_payday_of_month',
  slot_status: 'scheduled',
  blocked_reason: null,
  carried_amount: 0,
  carried_from: [],
  missed: [],
  missed_amount: 0,
  target: 100,
  taken: null,
  short: null,
  next_scheduled_payday: '2026-12-31',
};

it('shows normal, carried, and short states for a scheduled loan using line_scheduled_amount (PR 2 contract)', () => {
  const { rerender } = render(
    <NamedLoanInputs options={[scheduledBase]} drafts={{}} includesRecurring onChange={vi.fn()} />
  );
  expect(screen.getByText('Truck loan · second payday')).toBeTruthy();
  expect(screen.getByText('Balance $1,000.00 · $100.00')).toBeTruthy();
  expect(screen.queryByText(/Not deducted this payday/)).toBeNull();

  // PR 2 sets scheduled_amount = target (150) while line_scheduled_amount holds the installment (100)
  rerender(
    <NamedLoanInputs
      options={[{
        ...scheduledBase,
        scheduled_amount: 150,
        line_scheduled_amount: 100,
        carried_amount: 50,
        carried_from: [{ pay_date: '2026-11-25', amount: '50.00' }],
        target: 150,
        taken: 90,
        short: 60,
      }]}
      drafts={{}}
      includesRecurring
      onChange={vi.fn()}
    />
  );
  expect(screen.getByText('Balance $1,000.00 · $100.00 + carried $50.00 (Nov 25) = up to $150.00')).toBeTruthy();
  expect(screen.getByText('Taken $90.00 · Short $60.00 → carries to Dec 31, 2026')).toBeTruthy();
});

it('shows Not deducted this payday only when target is 0, and shows covered missed months even on a not_scheduled payday', () => {
  const { rerender } = render(
    <NamedLoanInputs
      options={[{
        ...scheduledBase,
        slot_status: 'not_scheduled',
        scheduled_amount: 0,
        line_scheduled_amount: 0,
        target: 0,
      }]}
      drafts={{}}
      includesRecurring
      onChange={vi.fn()}
    />
  );
  expect(screen.getByText('Not deducted this payday · Next: Dec 31, 2026')).toBeTruthy();
  expect(screen.queryByLabelText('Truck loan repayment choice')).toBeNull();

  // R3-S4: not_scheduled payday with a covered missed month has target = scheduled_amount = 100, line_scheduled_amount = 0
  rerender(
    <NamedLoanInputs
      options={[{
        ...scheduledBase,
        slot_status: 'not_scheduled',
        scheduled_amount: 100,
        line_scheduled_amount: 0,
        missed_amount: 100,
        missed: [{ month: '2026-11-01', slot_pay_date: '2026-11-15', amount: '100.00', covered: true, decision_id: 5 }],
        target: 100,
      }]}
      drafts={{}}
      includesRecurring
      onChange={vi.fn()}
    />
  );
  expect(screen.queryByText(/Not deducted this payday/)).toBeNull();
  expect(screen.getByText('Balance $1,000.00 · November $100.00 (not taken Nov 15) = up to $100.00')).toBeTruthy();
});

it('shows Collect carried amount as the default on an off-cycle collect run', () => {
  render(
    <NamedLoanInputs
      options={[{
        ...scheduledBase,
        slot_status: 'collect_only',
        scheduled_amount: 30,
        line_scheduled_amount: 0,
        carried_amount: 30,
        carried_from: [{ pay_date: '2027-02-28', amount: '30.00' }],
        target: 30,
      }]}
      drafts={{}}
      includesRecurring={false}
      onChange={vi.fn()}
    />
  );
  expect(screen.getByRole('option', { name: 'Collect carried amount ($30.00)' })).toBeTruthy();
  expect(screen.queryByRole('option', { name: 'No repayment — recurring setup excluded' })).toBeNull();
});

it('says a needs-review or blocked payday is waiting for a decision instead of not deducted', () => {
  const { rerender } = render(
    <NamedLoanInputs options={[{ ...scheduledBase, slot_status: 'needs_review', target: 0, line_scheduled_amount: 0 }]} drafts={{}} includesRecurring onChange={vi.fn()} />
  );
  expect(screen.getByText(/Waiting for a decision on this payroll/)).toBeTruthy();
  expect(screen.queryByText(/Not deducted this payday/)).toBeNull();

  rerender(<NamedLoanInputs options={[{ ...scheduledBase, slot_status: 'blocked', blocked_reason: 'missed_month', target: 0, line_scheduled_amount: 0 }]} drafts={{}} includesRecurring onChange={vi.fn()} />);
  expect(screen.getByText(/Waiting for a decision on this payroll/)).toBeTruthy();
});

it('explains a saved positive repayment that is waiting for a decision, not a non-scheduled payday', () => {
  const { rerender } = render(
    <NamedLoanInputs options={[{ ...scheduledBase, slot_status: 'needs_review', target: 0, line_scheduled_amount: 0, mode: 'override', requested_amount: 60 }]} drafts={{}} includesRecurring onChange={vi.fn()} />
  );
  expect(screen.getByRole('alert').textContent).toMatch(/waiting for a decision on this payroll, so this saved repayment can't be taken yet/);
  expect(screen.queryByText(/this payroll isn't one/)).toBeNull();

  rerender(<NamedLoanInputs options={[{ ...scheduledBase, slot_status: 'not_scheduled', target: 0, line_scheduled_amount: 0, mode: 'override', requested_amount: 60 }]} drafts={{}} includesRecurring onChange={vi.fn()} />);
  expect(screen.getByRole('alert').textContent).toMatch(/this payroll isn't one/);
});

it('starts an override at the current target, not an older default amount', () => {
  const onChange = vi.fn();
  render(
    <NamedLoanInputs options={[{ ...scheduledBase, target: 160, scheduled_amount: 160 }]} drafts={{ '9': { mode: 'default', amount: 100 } }} includesRecurring onChange={onChange} />
  );
  fireEvent.change(screen.getByLabelText('Truck loan repayment choice'), { target: { value: 'override' } });
  expect(onChange).toHaveBeenCalledWith(9, { mode: 'override', amount: 160 });
});

it('moves default drafts to the new target after a reload and keeps staged overrides', () => {
  const previous = {
    '1': { '9': { mode: 'default' as const, amount: 100 }, '10': { mode: 'override' as const, amount: 40 } },
  };
  const options = [
    { ...scheduledBase, target: 160 },
    { ...scheduledBase, loan_id: 10, target: 200 },
  ];
  const next = refreshDefaultNamedLoanDrafts(previous, options);
  expect(next['1']['9']).toEqual({ mode: 'default', amount: 160 });
  expect(next['1']['10']).toEqual({ mode: 'override', amount: 40 });
  expect(refreshDefaultNamedLoanDrafts(next, options)).toBe(next);
});
