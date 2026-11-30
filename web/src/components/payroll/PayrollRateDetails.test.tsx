// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, expect, it } from 'vitest';
import { PayrollRateDetails } from './PayrollRateDetails';

afterEach(cleanup);

it('shows the saved check and the later raise with hourly units', () => {
  render(<PayrollRateDetails rate={{
    period_end: '2026-11-29', applied_rate: 9.25, rate_unit: 'per hour', basis: 'period_end',
    recalculation_required: false, next_change: { old_rate: 9.25, rate: 10.25, effective_on: '2026-11-30' },
  }} />);
  expect(screen.getByText(/\$9\.25 per hour/)).toBeTruthy();
  expect(screen.getByText(/A raise to \$10\.25 per hour starts Nov 30/)).toBeTruthy();
});

it('does not display a rate for variable salary when payroll returns no explanation', () => {
  const { container } = render(<PayrollRateDetails rate={null} />);
  expect(container.textContent).toBe('');
});
