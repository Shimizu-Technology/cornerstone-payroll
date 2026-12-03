// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { PayChangeEffectiveDate } from './PayChangeEffectiveDate';
import { emptyPayChangeEffectiveDate } from '@/lib/pay-change';
import type { PayChangeEffectiveDates, PayChangePayroll } from '@/types';

afterEach(cleanup);

const run: PayChangePayroll = {
  id: 7, status: 'calculated', rate: 9.25, start_date: '2026-11-16', end_date: '2026-11-29',
  effective_on: '2026-11-16', pay_date: '2026-12-03',
};
const dates: PayChangeEffectiveDates = {
  today: '2026-11-30', locked_through: null, next_uncommitted_period: '2026-11-16',
  open_payrolls: [run], next_payroll: run,
};
const props = { value: { ...emptyPayChangeEffectiveDate(), timing: 'today' as const }, canCorrect: false, onChange: vi.fn() };

it('does not quote the primary rate for a change to a secondary job', () => {
  render(<PayChangeEffectiveDate {...props} dates={dates} primaryRateChanged={false}
    changedRates={[{ label: 'Secondary job', from: 11, to: 12 }]} />);
  expect(screen.getByLabelText(/Today .* will still use its existing rates/)).toBeTruthy();
  expect(screen.getByRole('status').textContent).toContain('will still use its existing rates');
  expect(screen.queryByText(/\$9\.25/)).toBeNull();
});

it('summarizes multiple missed open payrolls', () => {
  const second = { ...run, id: 8, start_date: '2026-11-01', end_date: '2026-11-15', effective_on: '2026-11-01' };
  render(<PayChangeEffectiveDate {...props} dates={{ ...dates, open_payrolls: [second, run] }} />);
  expect(screen.getByLabelText(/Today .* 2 open payrolls will still use their existing rates/)).toBeTruthy();
  expect(screen.getByRole('status').textContent).toContain('Nov 1–15, Nov 16–29');
});

it('shows the saved dollar amount and unit when the updated rate has a different basis', () => {
  const stale = { ...run, saved_rate: 52000, saved_rate_unit: 'annual salary', rate_unit: 'per hour', recalculation_required: true };
  render(<PayChangeEffectiveDate {...props} dates={{ ...dates, open_payrolls: [stale] }} />);
  expect(screen.getByRole('status').textContent).toContain('will still use $52,000.00 annual salary');
});
