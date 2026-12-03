// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, expect, it } from 'vitest';
import { PayrollRateDetails } from './PayrollRateDetails';

afterEach(cleanup);

it('shows the saved check and the later raise with hourly units', () => {
  render(<PayrollRateDetails rate={{
    period_end: '2026-11-29', applied_rate: 9.25, rate_unit: 'per hour', basis: 'period_end',
    recalculation_required: false,
    next_change: { old_rate: 9.25, old_rate_unit: 'per hour', rate: 10.25, rate_unit: 'per hour', effective_on: '2026-11-30' },
  }} />);
  expect(screen.getByText(/\$9\.25 per hour/)).toBeTruthy();
  expect(screen.getByText(/A raise to \$10\.25 per hour starts Nov 30/)).toBeTruthy();
});

it.each([
  [18, 'per hour', 52000, 'annual salary', '$18.00 per hour', '$52,000.00 annual salary'],
  [52000, 'annual salary', 18, 'per hour', '$52,000.00 annual salary', '$18.00 per hour'],
] as const)('labels a transition from %s %s to %s %s', (oldRate, oldUnit, newRate, newUnit, savedText, updatedText) => {
  render(<PayrollRateDetails rate={{
    period_end: '2026-11-29', applied_rate: oldRate, rate_unit: oldUnit, basis: 'saved',
    recalculation_required: true, updated_rate: newRate, updated_rate_unit: newUnit,
    next_change: { old_rate: oldRate, old_rate_unit: oldUnit, rate: newRate, rate_unit: newUnit, effective_on: '2026-11-30' },
  }} />);
  expect(screen.getByText(`Saved payroll rate: ${savedText}`)).toBeTruthy();
  expect(screen.getByText(`Pay changed. Recalculate this payroll to apply ${updatedText}.`)).toBeTruthy();
  expect(screen.getByText(`A new rate of ${updatedText} starts Nov 30 (after this payroll).`)).toBeTruthy();
});

it('does not display a rate for variable salary when payroll returns no explanation', () => {
  const { container } = render(<PayrollRateDetails rate={null} />);
  expect(container.textContent).toBe('');
});

it('explains a switch to variable salary without treating it as a zero-dollar rate', () => {
  render(<PayrollRateDetails rate={{
    period_end: '2026-11-29', applied_rate: 52000, rate_unit: 'annual salary', basis: 'saved',
    recalculation_required: true, updated_variable_salary: true,
  }} />);
  expect(screen.getByText('Saved payroll rate: $52,000.00 annual salary')).toBeTruthy();
  expect(screen.getByText("Pay changed to a variable salary. Enter this period's salary, then recalculate.")).toBeTruthy();
  expect(screen.queryByText(/\$0\.00/)).toBeNull();
});

it('falls back to the saved unit when an older API only sends the updated amount', () => {
  render(<PayrollRateDetails rate={{
    period_end: '2026-11-29', applied_rate: 18, rate_unit: 'per hour', basis: 'saved',
    recalculation_required: true, updated_rate: 20,
  }} />);
  expect(screen.getByText('Pay changed. Recalculate this payroll to apply $20.00 per hour.')).toBeTruthy();
});
