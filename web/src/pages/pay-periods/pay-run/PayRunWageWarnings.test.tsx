// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import type { PayPeriod, PayrollWageWarning } from '@/types';
import { PayRunWageWarnings } from './PayRunWageWarnings';

afterEach(cleanup);

const limitWarning: PayrollWageWarning = {
  key: 'retirement_limit_addition:9:traditional:payroll_adjustment:0',
  code: 'retirement_limit_addition',
  message: 'Avery Example’s 401(k) was cut to $500.00 because of the yearly limit. This paycheck also has a $1,000.00 Bonus. If that Bonus is there to cover the 401(k), change it to $500.00.',
  review: null,
  employee_id: 7,
  payroll_item_id: 9,
};

function payPeriod(warnings: PayrollWageWarning[]): PayPeriod {
  return {
    id: 2, company_id: 1, status: 'calculated', wage_warnings: warnings,
    payroll_items: [{ id: 9, employee_id: 7, employee_name: 'Avery Example' }],
  } as unknown as PayPeriod;
}

it('says the yearly limit cut a contribution and links to that person’s paycheck', () => {
  render(<MemoryRouter initialEntries={['/companies/1/pay-runs/2/work']}>
    <PayRunWageWarnings payPeriod={payPeriod([limitWarning])} canReview />
  </MemoryRouter>);

  expect(screen.getByRole('heading', { name: '401(k) limit warnings' })).toBeTruthy();
  expect(screen.getByText(limitWarning.message)).toBeTruthy();
  const link = screen.getByRole('link', { name: 'Open Avery Example’s paycheck' });
  expect(link.getAttribute('href')).toMatch(/\/pay-runs\/2\/payroll-items\/9\?/);
  expect(screen.queryByRole('button', { name: /Edit Avery Example’s payroll/ })).toBeNull();
  // Advisory: it can be marked reviewed, it never blocks approval.
  expect(screen.getByRole('button', { name: 'Record review' })).toBeTruthy();
});

it('opens Edit payroll for the person when the run can still be edited', async () => {
  const user = userEvent.setup();
  const onEditPaycheck = vi.fn();
  render(<MemoryRouter><PayRunWageWarnings payPeriod={payPeriod([limitWarning])} canReview onEditPaycheck={onEditPaycheck} /></MemoryRouter>);

  await user.click(screen.getByRole('button', { name: 'Edit Avery Example’s payroll' }));
  expect(onEditPaycheck).toHaveBeenCalledWith(9);
});

it('uses a general heading when the limit warning sits with wage-law warnings', () => {
  const late: PayrollWageWarning = { key: 'late_payday', code: 'late_payday', message: 'Payday is late.', review: null };
  render(<MemoryRouter><PayRunWageWarnings payPeriod={payPeriod([late, limitWarning])} canReview={false} /></MemoryRouter>);

  expect(screen.getByRole('heading', { name: 'Payroll warnings' })).toBeTruthy();
  expect(screen.getAllByRole('link')).toHaveLength(1);
});
