// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, expect, it } from 'vitest';
import type { AnnualPayrollSummaryRow } from '@/services/api';
import { ClientYearPayrollCost } from './ClientYearPayrollCost';

afterEach(cleanup);

const row = (year: number, extra: Partial<AnnualPayrollSummaryRow> = {}): AnnualPayrollSummaryRow =>
  ({ year, payroll_count: 3, quickbooks_record_count: 0, adjustment_count: 0, net_pay: 900, total_payroll_cost: 1572.1, ...extra }) as AnnualPayrollSummaryRow;

it("shows this year's row from the annual summary, not net pay or another year", () => {
  render(<ClientYearPayrollCost years={[row(2027, { total_payroll_cost: 10 }), row(2026)]} currentYear={2026} failed={false} />);
  expect(screen.getByRole('heading', { name: "This year's payroll cost" })).toBeTruthy();
  expect(screen.getByText('$1,572.10')).toBeTruthy();
  expect(screen.getByText('2026 · 3 paydays')).toBeTruthy();
  expect(screen.getByText(/pay before taxes, untaxed pay like reimbursements, the business's share of Social Security and Medicare/)).toBeTruthy();
  expect(screen.queryByText(/earlier payroll records/)).toBeNull();
});

it('says how earlier payroll records count when the year has some', () => {
  render(<ClientYearPayrollCost years={[row(2026, { quickbooks_record_count: 4 })]} currentYear={2026} failed={false} />);
  expect(screen.getByText(/For paydays from your earlier payroll records, it uses the total cost those records show\./)).toBeTruthy();
});

it('shows zero when nothing is finished this year, and says why', () => {
  render(<ClientYearPayrollCost years={[]} currentYear={2026} failed={false} />);
  expect(screen.getByText('$0.00')).toBeTruthy();
  expect(screen.getByText('2026 · No finished paydays yet this year')).toBeTruthy();
});

it('says when the figure did not load', () => {
  render(<ClientYearPayrollCost years={null} currentYear={2026} failed />);
  expect(screen.getByRole('alert').textContent).toMatch(/didn't load/);
});
