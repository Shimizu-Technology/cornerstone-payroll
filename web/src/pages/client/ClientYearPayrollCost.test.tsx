// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import type { ReactElement } from 'react';
import { createMemoryRouter, MemoryRouter, RouterProvider, useLocation } from 'react-router';
import { afterEach, expect, it } from 'vitest';
import type { AnnualPayrollSummaryRow } from '@/services/api';
import { ClientYearPayrollCost } from './ClientYearPayrollCost';

afterEach(cleanup);

const renderCard = (ui: ReactElement) => render(ui, { wrapper: MemoryRouter });

const row = (year: number, extra: Partial<AnnualPayrollSummaryRow> = {}): AnnualPayrollSummaryRow =>
  ({ year, payroll_count: 3, quickbooks_record_count: 0, adjustment_count: 0, excluded_unlinked_paycheck_count: 0, net_pay: 900,
    total_payroll_cost: 1572.1, ...extra }) as AnnualPayrollSummaryRow;

it("shows this year's row from the annual summary, not net pay or another year", () => {
  renderCard(<ClientYearPayrollCost years={[row(2027, { total_payroll_cost: 10 }), row(2026)]} currentYear={2026} failed={false} />);
  expect(screen.getByRole('heading', { name: "This year's payroll cost" })).toBeTruthy();
  expect(screen.getByText('$1,572.10')).toBeTruthy();
  expect(screen.getByText('2026 · 3 paydays')).toBeTruthy();
  expect(screen.getByText(/pay before taxes, untaxed pay like reimbursements, the business's share of Social Security and Medicare/)).toBeTruthy();
  expect(screen.queryByText(/earlier payroll records/)).toBeNull();
  expect(screen.queryByText(/leaves out/)).toBeNull();
  expect(screen.queryByText(/couldn't confirm/)).toBeNull();
});

it('says how earlier payroll records count when the year has some', () => {
  renderCard(<ClientYearPayrollCost years={[row(2026, { quickbooks_record_count: 4 })]} currentYear={2026} failed={false} />);
  expect(screen.getByText(/For paydays from your earlier payroll records, it uses the total cost those records show\./)).toBeTruthy();
});

it('shows zero when nothing is finished this year, and says why', () => {
  renderCard(<ClientYearPayrollCost years={[]} currentYear={2026} failed={false} />);
  expect(screen.getByText('$0.00')).toBeTruthy();
  expect(screen.getByText('2026 · No finished paydays yet this year')).toBeTruthy();
});

it('says when the figure did not load', () => {
  renderCard(<ClientYearPayrollCost years={null} currentYear={2026} failed />);
  expect(screen.getByRole('alert').textContent).toMatch(/didn't load/);
});

it('says "From earlier payroll records" for a year that has only those, not "0 paydays"', () => {
  renderCard(<ClientYearPayrollCost years={[row(2026, { payroll_count: 0, quickbooks_record_count: 1, adjustment_count: 1 })]} currentYear={2026} failed={false} />);
  expect(screen.getByText('2026 · From earlier payroll records')).toBeTruthy();
  expect(screen.queryByText(/0 paydays/)).toBeNull();
});

it('says when earlier paychecks not matched to a person are left out, and where to see them', () => {
  renderCard(<ClientYearPayrollCost years={[row(2026, { quickbooks_record_count: 5, excluded_unlinked_paycheck_count: 2 })]} currentYear={2026} failed={false} />);
  expect(screen.getByText('It leaves out 2 earlier paychecks not matched to a person. See every year for them.')).toBeTruthy();
  expect(screen.getByRole('link', { name: 'See every year' }).getAttribute('href')).toMatch(/#annual-payroll-totals$/);
});

it("says how many older paychecks have employer amounts that couldn't be confirmed, and who to ask", () => {
  renderCard(<ClientYearPayrollCost years={[row(2026, { unconfirmed_employer_paycheck_count: 2 })]} currentYear={2026} failed={false} />);
  expect(screen.getByText("2 older paychecks have employer amounts we couldn't confirm. Ask your payroll firm before using this number.")).toBeTruthy();
});

// A plain <a href="#..."> leaves the router's location (and its history key) alone,
// so Back would come back to the section; the router's link makes a new entry.
it('"See every year" is a router link to the annual totals, a new history entry', () => {
  function Probe(): ReactElement {
    const location = useLocation();
    return <output data-testid="where">{`${location.pathname}${location.search}${location.hash} ${location.key}`}</output>;
  }
  const router = createMemoryRouter([{ path: '/reports', element: <><ClientYearPayrollCost years={[row(2026)]} currentYear={2026} failed={false} /><Probe /></> }],
    { initialEntries: ['/reports?tab=all'] });
  render(<RouterProvider router={router} />);
  const before = screen.getByTestId('where').textContent!;
  fireEvent.click(screen.getByRole('link', { name: 'See every year' }));
  const after = screen.getByTestId('where').textContent!;
  expect(after.split(' ')[0]).toBe('/reports?tab=all#annual-payroll-totals');
  expect(after.split(' ')[1]).not.toBe(before.split(' ')[1]);
  expect(router.state.historyAction).toBe('PUSH');
});

it('says it counts only payroll the firm ran here when the first payday counted is after the schedule’s first payday', () => {
  renderCard(<ClientYearPayrollCost years={[row(2026, { payroll_count: 7, cornerstone_payroll_count: 7, first_cornerstone_pay_date: '2026-09-17', first_scheduled_pay_date: '2026-01-09' })]} currentYear={2026} failed={false} />);
  expect(screen.getByText(/This counts only payroll .* ran here, starting with the Sep 17, 2026 payday\. Earlier 2026 paydays aren’t included\./)).toBeTruthy();
  cleanup();
  // Late in January is still missing paydays when the schedule's first one was earlier: no fixed cutoff.
  renderCard(<ClientYearPayrollCost years={[row(2026, { cornerstone_payroll_count: 3, first_cornerstone_pay_date: '2026-01-23', first_scheduled_pay_date: '2026-01-09' })]} currentYear={2026} failed={false} />);
  expect(screen.getByText(/starting with the Jan 23, 2026 payday/)).toBeTruthy();
  cleanup();
  // The first payday counted is the schedule's first: nothing missing to point out.
  renderCard(<ClientYearPayrollCost years={[row(2026, { cornerstone_payroll_count: 3, first_cornerstone_pay_date: '2026-01-09', first_scheduled_pay_date: '2026-01-09' })]} currentYear={2026} failed={false} />);
  expect(screen.queryByText(/This counts only payroll/)).toBeNull();
  expect(screen.queryByText(/Counts paydays from/)).toBeNull();
  cleanup();
  // With earlier records the total already includes them.
  renderCard(<ClientYearPayrollCost years={[row(2026, { quickbooks_record_count: 4, cornerstone_payroll_count: 3, first_cornerstone_pay_date: '2026-09-17', first_scheduled_pay_date: '2026-01-09' })]} currentYear={2026} failed={false} />);
  expect(screen.queryByText(/This counts only payroll|Counts paydays from/)).toBeNull();
});

it('always names the first payday counted when the schedule can’t tell the year’s first payday', () => {
  renderCard(<ClientYearPayrollCost years={[row(2026, { cornerstone_payroll_count: 3, first_cornerstone_pay_date: '2026-01-09', first_scheduled_pay_date: null })]} currentYear={2026} failed={false} />);
  expect(screen.getByText('Counts paydays from Jan 9, 2026.')).toBeTruthy();
  expect(screen.queryByText(/This counts only payroll/)).toBeNull();
});
