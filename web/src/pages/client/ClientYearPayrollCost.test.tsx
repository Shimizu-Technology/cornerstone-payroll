// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, expect, it } from 'vitest';
import type { AnnualPayrollSummaryRow } from '@/services/api';
import { ClientYearPayrollCost } from './ClientYearPayrollCost';

afterEach(cleanup);

const row = (year: number, extra: Partial<AnnualPayrollSummaryRow> = {}): AnnualPayrollSummaryRow =>
  ({ year, payroll_count: 3, quickbooks_record_count: 0, adjustment_count: 0, excluded_unlinked_paycheck_count: 0, net_pay: 900,
    total_payroll_cost: 1572.1, ...extra }) as AnnualPayrollSummaryRow;

it("shows this year's row from the annual summary, not net pay or another year", () => {
  render(<ClientYearPayrollCost years={[row(2027, { total_payroll_cost: 10 }), row(2026)]} currentYear={2026} failed={false} />);
  expect(screen.getByRole('heading', { name: "This year's payroll cost" })).toBeTruthy();
  expect(screen.getByText('$1,572.10')).toBeTruthy();
  expect(screen.getByText('2026 · 3 paydays')).toBeTruthy();
  expect(screen.getByText(/pay before taxes, untaxed pay like reimbursements, the business's share of Social Security and Medicare/)).toBeTruthy();
  expect(screen.queryByText(/earlier payroll records/)).toBeNull();
  expect(screen.queryByText(/leaves out/)).toBeNull();
  expect(screen.queryByText(/couldn't confirm/)).toBeNull();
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

it('says "From earlier payroll records" for a year that has only those, not "0 paydays"', () => {
  render(<ClientYearPayrollCost years={[row(2026, { payroll_count: 0, quickbooks_record_count: 1, adjustment_count: 1 })]} currentYear={2026} failed={false} />);
  expect(screen.getByText('2026 · From earlier payroll records')).toBeTruthy();
  expect(screen.queryByText(/0 paydays/)).toBeNull();
});

it('says when earlier paychecks not matched to a person are left out, and where to see them', () => {
  render(<ClientYearPayrollCost years={[row(2026, { quickbooks_record_count: 5, excluded_unlinked_paycheck_count: 2 })]} currentYear={2026} failed={false} />);
  expect(screen.getByText('It leaves out 2 earlier paychecks not matched to a person. See every year for them.')).toBeTruthy();
  expect(screen.getByRole('link', { name: 'See every year' }).getAttribute('href')).toBe('#annual-payroll-totals');
});

it("says how many older paychecks have employer amounts that couldn't be confirmed, and who to ask", () => {
  render(<ClientYearPayrollCost years={[row(2026, { unconfirmed_employer_paycheck_count: 2 })]} currentYear={2026} failed={false} />);
  expect(screen.getByText("2 older paychecks have employer amounts we couldn't confirm. Ask your payroll firm before using this number.")).toBeTruthy();
});
