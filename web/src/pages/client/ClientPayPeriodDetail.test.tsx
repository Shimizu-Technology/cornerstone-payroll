// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { ClientPayPeriodDetail } from './ClientPayPeriodDetail';
import { getVisibleOptionalColumns } from './clientPayPeriodColumns';
import type { PayrollItem } from '@/types';

const apiMocks = vi.hoisted(() => ({ getPayPeriod: vi.fn(), getSubmission: vi.fn(), registerPdf: vi.fn() }));

vi.mock('@/components/layout/Header', () => ({ Header: ({ title, description }: { title: string; description?: string }) => <header><h1>{title}</h1><p>{description}</p></header> }));
vi.mock('@/components/client-portal/ClientPayrollReview', () => ({
  ClientPayrollReview: () => <section data-testid="payroll-review-card">Review preview</section>,
}));
vi.mock('@/components/client-portal/ClientPayStubButton', () => ({ ClientPayStubButton: () => null }));
vi.mock('@/services/payrollSubmissions', () => ({ clientPayrollSubmissionsApi: { get: apiMocks.getSubmission } }));
vi.mock('@/services/api', () => ({
  clientPayPeriodsApi: { get: apiMocks.getPayPeriod },
  clientReportsApi: { payrollRegisterPdf: apiMocks.registerPdf },
}));

beforeEach(() => {
  vi.clearAllMocks();
  apiMocks.getSubmission.mockRejectedValue(new Error('not found'));
});
afterEach(cleanup);

function renderDetail() {
  return render(
    <MemoryRouter initialEntries={['/companies/2/pay-runs/9/overview']}>
      <Routes>
        <Route path="/companies/:companyId/pay-runs/:id/:tab" element={<ClientPayPeriodDetail />} />
      </Routes>
    </MemoryRouter>,
  );
}

it('shows the pay-line message on desktop and mobile and keeps other rows readable', async () => {
  const detailsError = "Details for this pay line aren't available yet. Contact Cornerstone.";
  apiMocks.getPayPeriod.mockResolvedValue({
    pay_period: {
      id: 9,
      company_id: 2,
      start_date: '2026-08-01',
      end_date: '2026-08-14',
      pay_date: '2026-08-19',
      status: 'committed',
      payroll_items: [
        { id: 101, employee_name: 'Casey First', details_error: detailsError, net_pay: 180 },
        { id: 102, employee_name: 'Morgan Second', other_deductions: 25, net_pay: 260 },
      ],
    },
  });

  renderDetail();

  expect(await screen.findByRole('heading', { name: 'Aug 19, 2026 payday' })).toBeTruthy();
  const affectedRow = screen.getByRole('row', { name: /Casey First/ });
  expect(within(affectedRow).getByText(detailsError)).toBeTruthy();
  expect(within(screen.getByRole('row', { name: /Morgan Second/ })).getByText('$25.00')).toBeTruthy();
  const mobile = screen.getByLabelText('Employee payroll details');
  expect(within(mobile).getByText(detailsError)).toBeTruthy();
  expect(within(mobile).getByText('Morgan Second')).toBeTruthy();
});

it('renders Salary and /yr for salaried rows and includes Other deductions so row totals reconcile', async () => {
  apiMocks.getPayPeriod.mockResolvedValue({
    pay_period: {
      id: 9,
      company_id: 2,
      start_date: '2026-08-01',
      end_date: '2026-08-14',
      pay_date: '2026-08-19',
      status: 'committed',
      employee_count: 2,
      total_gross: 4215.38,
      total_net: 3255.31,
      payroll_items: [
        {
          id: 101,
          employee_id: 11,
          employee_name: 'Morgan Salary',
          employment_type: 'salary',
          salary_type: 'annual',
          pay_rate: 68000,
          total_hours: 0,
          hours_worked: 0,
          gross_pay: 2615.38,
          withholding_tax: 220,
          additional_withholding: 10,
          social_security_tax: 162.15,
          medicare_tax: 37.92,
          state_withheld: 0,
          retirement_payment: 100,
          roth_retirement_payment: 25,
          loan_payment: 50,
          insurance_payment: 40,
          other_deductions: 0,
          total_deductions: 645.07,
          net_pay: 1970.31,
        },
        {
          id: 102,
          employee_id: 12,
          employee_name: 'Casey Server',
          employment_type: 'hourly',
          pay_rate: 16,
          total_hours: 80,
          hours_worked: 80,
          gross_pay: 1600,
          withholding_tax: 120,
          additional_withholding: 0,
          social_security_tax: 99.2,
          medicare_tax: 23.2,
          state_withheld: 0,
          retirement_payment: 30,
          roth_retirement_payment: 0,
          loan_payment: 20,
          insurance_payment: 7.6,
          other_deductions: 15,
          total_deductions: 315,
          net_pay: 1285,
        },
      ],
    },
  });

  renderDetail();

  expect(await screen.findByRole('columnheader', { name: 'Other deductions' })).toBeTruthy();
  expect(screen.queryByRole('columnheader', { name: 'Other pay, not taxed' })).toBeNull();

  const salaryRow = screen.getByRole('row', { name: /Morgan Salary/ });
  const salaryCells = within(salaryRow).getAllByRole('cell').map(cell => cell.textContent?.trim());
  expect(salaryCells[2]).toBe('Salary');
  expect(salaryCells[3]).toBe('$68,000/yr');
  expect(salaryCells[9]).toBe('$0.00');
  expect(salaryCells[10]).toBe('$645.07');

  const serverRow = screen.getByRole('row', { name: /Casey Server/ });
  const serverCells = within(serverRow).getAllByRole('cell').map(cell => cell.textContent?.trim());
  expect(serverCells[2]).toBe('80');
  expect(serverCells[3]).toBe('$16.00/hr');
  expect(serverCells[9]).toBe('$15.00');
  expect(serverCells[10]).toBe('$315.00');

  const parseDollars = (text: string | undefined) => Number((text ?? '0').replace(/[^0-9.-]/g, ''));
  const serverSum = serverCells.slice(5, 10).reduce((acc, cell) => acc + parseDollars(cell), 0);
  expect(Math.round(serverSum * 100) / 100).toBe(parseDollars(serverCells[10]));

  const salarySum = salaryCells.slice(5, 10).reduce((acc, cell) => acc + parseDollars(cell), 0);
  expect(Math.round(salarySum * 100) / 100).toBe(parseDollars(salaryCells[10]));
});

it('preserves negative Other deductions in fallback, omits unknown rate units, and shows other untaxed pay on desktop and mobile', async () => {
  apiMocks.getPayPeriod.mockResolvedValue({
    pay_period: {
      id: 9,
      company_id: 2,
      start_date: '2026-08-01',
      end_date: '2026-08-14',
      pay_date: '2026-08-19',
      status: 'committed',
      employee_count: 3,
      total_gross: 3715.38,
      total_net: 2995.44,
      payroll_items: [
        {
          id: 201,
          employee_id: 21,
          employee_name: 'Riley Refund',
          employment_type: 'hourly',
          pay_rate: 20,
          total_hours: 10,
          gross_pay: 200,
          withholding_tax: 41.49,
          additional_withholding: 0,
          social_security_tax: 12.4,
          medicare_tax: 2.9,
          state_withheld: 0,
          retirement_payment: 0,
          roth_retirement_payment: 0,
          loan_payment: 0,
          insurance_payment: 0,
          total_deductions: 46.79,
          net_pay: 153.21,
        },
        {
          id: 202,
          employee_id: 22,
          employee_name: 'Pat Historical',
          employment_type: 'salary',
          salary_type: null,
          pay_rate: 68000,
          total_hours: 0,
          gross_pay: 2615.38,
          withholding_tax: 500,
          additional_withholding: 0,
          social_security_tax: 0,
          medicare_tax: 0,
          state_withheld: 0,
          retirement_payment: 0,
          roth_retirement_payment: 0,
          loan_payment: 0,
          insurance_payment: 0,
          other_deductions: 0,
          total_deductions: 500,
          net_pay: 2115.38,
        },
        {
          id: 203,
          employee_id: 23,
          employee_name: 'Taylor Reimbursed',
          employment_type: 'contractor',
          contractor_pay_type: null,
          pay_rate: 900,
          total_hours: 0,
          gross_pay: 900,
          non_taxable_additions_total: 50,
          withholding_tax: 108.15,
          additional_withholding: 0,
          social_security_tax: 0,
          medicare_tax: 0,
          state_withheld: 0,
          retirement_payment: 45,
          roth_retirement_payment: 0,
          loan_payment: 0,
          insurance_payment: 25,
          other_deductions: 45,
          total_deductions: 223.15,
          net_pay: 726.85,
        },
      ],
    },
  });

  renderDetail();

  const refundRow = await screen.findByRole('row', { name: /Riley Refund/ });
  const refundCells = within(refundRow).getAllByRole('cell').map(cell => cell.textContent?.trim());
  expect(screen.queryByRole('columnheader', { name: 'Loans' })).toBeNull();
  expect(refundCells[9]).toBe('-$10.00');
  expect(refundCells[10]).toBe('$46.79');

  const legacyRow = screen.getByRole('row', { name: /Pat Historical/ });
  const legacyCells = within(legacyRow).getAllByRole('cell').map(cell => cell.textContent?.trim());
  expect(legacyCells[3]).toBe('$68,000.00');

  const reimbRow = screen.getByRole('row', { name: /Taylor Reimbursed/ });
  const reimbCells = within(reimbRow).getAllByRole('cell').map(cell => cell.textContent?.trim());
  expect(reimbCells[3]).toBe('$900.00');
  expect(reimbCells[4]).toBe('$900.00');
  expect(reimbCells[5]).toBe('$50.00');
  expect(reimbCells[10]).toBe('$223.15');
  expect(reimbCells[1]).toBe('$726.85');

  const mobileList = screen.getByLabelText('Employee payroll details');
  expect(within(mobileList).getAllByText('Other pay, not taxed').length).toBe(3);
  expect(within(mobileList).getByText('$50.00')).toBeTruthy();
  expect(within(mobileList).getByText('-$10.00')).toBeTruthy();
});

it('hides all five optional columns when every row in the period is zero and shows each when non-zero', async () => {
  const zeroItem = {
    id: 301,
    employee_id: 31,
    employee_name: 'Jordan Zero',
    employment_type: 'hourly',
    pay_rate: 15,
    total_hours: 40,
    hours_worked: 40,
    gross_pay: 600,
    withholding_tax: 40,
    additional_withholding: 0,
    social_security_tax: 37.2,
    medicare_tax: 8.7,
    state_withheld: 0,
    retirement_payment: 0,
    roth_retirement_payment: 0,
    loan_payment: 0,
    insurance_payment: 0,
    other_deductions: 0,
    total_deductions: 85.9,
    net_pay: 514.1,
  } as unknown as PayrollItem;

  expect(getVisibleOptionalColumns([zeroItem])).toEqual({
    nonTaxableAdditions: false,
    tips: false,
    tipsPaidInCash: false,
    retirement: false,
    loans: false,
    insurance: false,
    otherDeductions: false,
    count: 0,
  });

  expect(getVisibleOptionalColumns([
    zeroItem,
    { ...zeroItem, id: 302, loan_payment: 35, total_deductions: 120.9 } as unknown as PayrollItem,
  ])).toEqual({
    nonTaxableAdditions: false,
    tips: false,
    tipsPaidInCash: false,
    retirement: false,
    loans: true,
    insurance: false,
    otherDeductions: false,
    count: 1,
  });

  apiMocks.getPayPeriod.mockResolvedValue({
    pay_period: {
      id: 9,
      company_id: 2,
      start_date: '2026-08-01',
      end_date: '2026-08-14',
      pay_date: '2026-08-19',
      status: 'committed',
      employee_count: 1,
      total_gross: 600,
      total_net: 514.1,
      payroll_items: [zeroItem],
    },
  });

  renderDetail();

  expect(await screen.findByRole('columnheader', { name: 'Take-home pay' })).toBeTruthy();
  expect(screen.getAllByRole('columnheader').map((th) => th.textContent?.trim())).toEqual([
    'Employee', 'Take-home pay', 'Hours', 'Rate', 'Pay before taxes', 'Taxes', 'Total deductions',
  ]);
});

it('renders the approval review card above the employee table when a review is active, and isolates the table scroll container', async () => {
  apiMocks.getPayPeriod.mockResolvedValue({
    pay_period: {
      id: 9,
      company_id: 2,
      start_date: '2026-11-08',
      end_date: '2026-11-21',
      pay_date: '2026-11-27',
      status: 'approved',
      employee_count: 1,
      total_gross: 1000,
      total_net: 850,
      payroll_review: { id: 1, revision: 1, status: 'pending', published_at: '2026-11-25T00:00:00Z' },
      payroll_items: [{ id: 101, employee_name: 'Casey First', net_pay: 850 }],
    },
  });

  renderDetail();

  const review = await screen.findByTestId('payroll-review-card');
  const tableHeading = screen.getByRole('heading', { name: 'Employee payroll' });
  expect(Boolean(review.compareDocumentPosition(tableHeading) & Node.DOCUMENT_POSITION_FOLLOWING)).toBe(true);
  const tableScroll = screen.getByRole('table').parentElement;
  expect(tableScroll?.className).toContain('isolate');
});

it('shows an inline recovery card when a pay period cannot be loaded', async () => {
  apiMocks.getPayPeriod.mockRejectedValue(new Error('Pay period not found'));

  renderDetail();

  expect(await screen.findByRole('heading', { name: "This pay period isn't available yet" })).toBeTruthy();
  expect(screen.getByRole('alert').textContent).toContain('Pay period not found');
  expect(screen.getByRole('button', { name: 'Back to pay periods' })).toBeTruthy();
  expect(screen.getByRole('button', { name: 'Try again' })).toBeTruthy();
});

const serverTotals = {
  paycheck_count: 3, gross_pay: '5211.11', non_taxable_pay: '0.00', employee_taxes: '612.40', other_employee_deductions: '25.00',
  loan_repayments: '0.00', tips_paid_out: '410.00', net_pay: '4163.71', check_count: 1, check_disbursement_total: '1500.00',
  direct_deposit_count: 1, direct_deposit_disbursement_total: '2663.71', non_disbursed_adjustment: '0.00', employer_taxes: '398.65',
  employer_contributions: '240.00', total_payroll_cost: '5849.76', no_pay_count: 1, reported_tips: '750.00', tips_in_checks: '340.00',
};

function reviewPeriod(overrides: Record<string, unknown> = {}) {
  return {
    id: 9, company_id: 2, start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2026-12-31', status: 'approved',
    totals: serverTotals, can_download_payroll: false,
    payroll_items: [
      { id: 1, employee_id: 1, employee_name: 'Ana Check', employment_type: 'hourly', payment_method: 'paper_check', gross_pay: 1800, net_pay: 1500,
        reported_tips: '340.0', tips_paid_in_cash: '0.0', taxes_total: '275.00', other_deductions: '25.0', total_deductions: 300 },
      { id: 2, employee_id: 2, employee_name: 'Ben Deposit', employment_type: 'salary', payment_method: 'direct_deposit', gross_pay: 3411.11, net_pay: 2663.71,
        reported_tips: '410.0', tips_paid_in_cash: '410.0', taxes_total: '337.40', other_deductions: '0.0', total_deductions: 747.4 },
      { id: 3, employee_id: 3, employee_name: 'Cy Leave', employment_type: 'hourly', payment_method: 'none', gross_pay: 0, net_pay: 0,
        reported_tips: '0.0', tips_paid_in_cash: '0.0', taxes_total: '0.00', other_deductions: '0.0', total_deductions: 0 },
    ],
    ...overrides,
  };
}

it('shows the server totals as they come, with tips paid in cash shown apart and no tax due dates', async () => {
  apiMocks.getPayPeriod.mockResolvedValue({ pay_period: reviewPeriod() });
  renderDetail();

  const cost = await screen.findByRole('region', { name: 'What this payroll costs' });
  expect(within(cost).getByText('$5,211.11')).toBeTruthy();
  expect(within(cost).getByText('Includes $750.00 in tips')).toBeTruthy();
  expect(within(cost).getByText('$398.65')).toBeTruthy();
  expect(within(cost).getByText('$240.00')).toBeTruthy();
  expect(within(cost).getByText('$5,849.76')).toBeTruthy();
  const staff = screen.getByRole('region', { name: 'What goes to staff' });
  expect(within(staff).getByText('$1,500.00')).toBeTruthy();
  expect(within(staff).getByText('$2,663.71')).toBeTruthy();
  expect(within(staff).getByText('$4,163.71')).toBeTruthy();
  expect(within(staff).getByText('Cy Leave')).toBeTruthy();
  expect(within(staff).getByText('Tips already paid in cash')).toBeTruthy();
  expect(within(staff).getByText('$410.00')).toBeTruthy();
  expect(screen.queryByText(/due date|deposit due|due by/i)).toBeNull();
  expect(screen.queryByRole('button', { name: 'Download this payroll' })).toBeNull();
});

it('shows how each person is paid and their tips, sorts by name or pay, and opens a phone row on a tap', async () => {
  // The server doesn't promise an order, so "Sort by name" has to sort.
  const period = reviewPeriod();
  apiMocks.getPayPeriod.mockResolvedValue({ pay_period: { ...period, payroll_items: [...period.payroll_items].reverse() } });
  renderDetail();

  const row = await screen.findByRole('row', { name: /Ben Deposit/ });
  expect(within(row).getByText('Salary · Bank deposit')).toBeTruthy();
  expect(screen.getAllByRole('columnheader').map(th => th.textContent?.trim())).toEqual([
    'Employee', 'Take-home pay', 'Hours', 'Rate', 'Pay before taxes', 'Tips', 'Taxes', 'Tips paid in cash', 'Other deductions', 'Total deductions',
  ]);
  const cells = within(row).getAllByRole('cell').map(cell => cell.textContent?.trim());
  expect(cells[5]).toBe('$410.00');
  expect(cells[6]).toBe('$337.40');
  expect(cells[7]).toBe('$410.00');
  expect(cells[8]).toBe('$0.00');
  expect(cells[9]).toBe('$747.40');

  const names = () => within(screen.getByRole('table')).getAllByRole('row').slice(1).map(r => within(r).getAllByRole('cell')[0].querySelector('p')?.textContent);
  expect(names()).toEqual(['Ana Check', 'Ben Deposit', 'Cy Leave']);
  fireEvent.change(screen.getByLabelText('Sort people'), { target: { value: 'net_desc' } });
  expect(names()).toEqual(['Ben Deposit', 'Ana Check', 'Cy Leave']);
  fireEvent.change(screen.getByLabelText('Sort people'), { target: { value: 'name' } });
  expect(names()).toEqual(['Ana Check', 'Ben Deposit', 'Cy Leave']);

  const mobile = screen.getByLabelText('Employee payroll details');
  const card = within(mobile).getByText('Cy Leave').closest('details')!;
  expect(card.open).toBe(false);
  expect(within(card).getByText('Hourly · No pay this time')).toBeTruthy();
  fireEvent.click(card.querySelector('summary')!);
  expect(card.open).toBe(true);
});

it('offers the official download on a finished payroll', async () => {
  apiMocks.registerPdf.mockResolvedValue({ blob: new Blob(['%PDF']), filename: 'register.pdf' });
  globalThis.URL.createObjectURL = vi.fn(() => 'blob:register');
  globalThis.URL.revokeObjectURL = vi.fn();
  apiMocks.getPayPeriod.mockResolvedValue({ pay_period: reviewPeriod({ status: 'committed', can_download_payroll: true }) });
  renderDetail();

  fireEvent.click(await screen.findByRole('button', { name: 'Download this payroll' }));
  await waitFor(() => expect(apiMocks.registerPdf).toHaveBeenCalledWith(9, 2));
});

it('calls a take-back a correction, not a person with no pay', async () => {
  const period = reviewPeriod({ status: 'committed' });
  apiMocks.getPayPeriod.mockResolvedValue({ pay_period: {
    ...period,
    payroll_items: [{ ...period.payroll_items[0], payment_method: 'correction', net_pay: -150 }],
    totals: { ...period.totals, no_pay_count: 0, non_disbursed_adjustment: '-150.00' },
  } });
  renderDetail();

  const row = await screen.findByRole('row', { name: /Ana Check/ });
  expect(within(row).getByText('Hourly · Correction, not paid out')).toBeTruthy();
  expect(screen.getByText('Correction not paid out')).toBeTruthy();
  expect(screen.queryByText('No pay this time')).toBeNull();
});

it('asks "A check didn\'t arrive?" on a finished payroll only', async () => {
  apiMocks.getPayPeriod.mockResolvedValue({ pay_period: reviewPeriod({ status: 'committed', can_download_payroll: true }) });
  renderDetail();
  expect(await screen.findByRole('heading', { name: "A check didn't arrive?" })).toBeTruthy();
  fireEvent.change(screen.getByLabelText('Who?'), { target: { value: '2' } });
  expect(screen.getByText('Bank deposit')).toBeTruthy();
  cleanup();

  apiMocks.getPayPeriod.mockResolvedValue({ pay_period: reviewPeriod() });
  renderDetail();
  expect(await screen.findByRole('row', { name: /Ana Check/ })).toBeTruthy();
  expect(screen.queryByRole('heading', { name: "A check didn't arrive?" })).toBeNull();
});

it('waits for the payday\'s conversation before "Tell" drafts the message, so it lands there', async () => {
  let found: (value: { data: { ref: string; thread_id: number } }) => void = () => {};
  apiMocks.getSubmission.mockReturnValue(new Promise(resolve => { found = resolve; }));
  apiMocks.getPayPeriod.mockResolvedValue({ pay_period: reviewPeriod({ status: 'committed', can_download_payroll: true }) });
  function Where() {
    const location = useLocation();
    return <p data-testid="messages">{`${location.pathname}${location.search}`}</p>;
  }
  render(
    <MemoryRouter initialEntries={['/companies/2/pay-runs/9/overview']}>
      <Routes>
        <Route path="/companies/:companyId/pay-runs/:id/:tab" element={<ClientPayPeriodDetail />} />
        <Route path="/messages" element={<Where />} />
      </Routes>
    </MemoryRouter>,
  );
  await screen.findByRole('heading', { name: "A check didn't arrive?" });
  fireEvent.change(screen.getByLabelText('Who?'), { target: { value: '2' } });
  const tell = screen.getByRole('button', { name: /^Tell / }) as HTMLButtonElement;
  expect(tell.disabled).toBe(true);

  await act(async () => { found({ data: { ref: 'p-9', thread_id: 44 } }); });
  expect(tell.disabled).toBe(false);
  fireEvent.click(tell);
  expect((await screen.findByTestId('messages')).textContent).toBe('/messages?thread_id=44');
});

// Round 3 testers: "Ken says he was paid 10 hours short" on a past payday.
it.each([[true, 'committed'], [false, 'approved']])('asks "Something wrong with this payday?" on a finished payroll only (finished: %s)', async (finished, status) => {
  apiMocks.getPayPeriod.mockResolvedValue({ pay_period: {
    id: 9, company_id: 2, start_date: '2026-08-01', end_date: '2026-08-14', pay_date: '2026-08-19', status, can_download_payroll: finished,
    payroll_items: [{ id: 101, employee_name: 'Ken Sample', net_pay: 180 }],
  } });
  renderDetail();
  await screen.findByRole('heading', { name: 'Aug 19, 2026 payday' });
  expect(screen.queryAllByRole('button', { name: 'Something wrong with this payday?' })).toHaveLength(finished ? 1 : 0);
  // The person's row on a computer, and their card on a phone.
  expect(screen.queryAllByRole('button', { name: "Something wrong with Ken Sample's pay?" })).toHaveLength(finished ? 2 : 0);
});
