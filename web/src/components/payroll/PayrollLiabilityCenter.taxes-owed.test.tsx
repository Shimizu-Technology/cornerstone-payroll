// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { ReactNode } from 'react';
import type { PayrollLiabilityCenter as PayrollLiabilityCenterData, PayrollLiabilityCenterObligation } from '@/types';
import { PayrollLiabilityCenter } from './PayrollLiabilityCenter';

// Record payment reads the center it is given; capture it.
const recordingCenters = vi.hoisted(() => [] as PayrollLiabilityCenterData[]);
vi.mock('./RecordPaymentDialog', () => ({
  RemittanceRecordingPanel: ({ center, children }: { center: PayrollLiabilityCenterData; children: () => ReactNode }) => { recordingCenters.push(center); return <>{children()}<p>Record payment panel</p></>; },
}));
vi.mock('./RemittanceEstimatePanel', () => ({ RemittanceEstimatePanel: () => null }));

const DRT = 'Guam Department of Revenue and Taxation';
const obligation = (overrides: Partial<PayrollLiabilityCenterObligation>): PayrollLiabilityCenterObligation => ({
  key: `${overrides.pay_period_id}:${overrides.authority ?? DRT}`, pay_period_id: 1, authority: DRT,
  liability_date: '2026-12-20', period_start: '2026-12-01', period_end: '2026-12-15', pay_date: '2026-12-20',
  calculated_amount: 200, prepared_amount: 0, paid_amount: 0, outstanding_amount: 200, unreserved_amount: 200,
  status: 'unpaid', entry_ids: [1], categories: [{ category: 'guam_income_tax_withheld', amount: 200 }], payments: [], ...overrides,
});

// Fictional demo company in January 2027: December 2026's taxes are unpaid; November's FIT
// was paid by a check with no remittance proof yet; a 2027 payroll is fully paid.
const center: PayrollLiabilityCenterData = {
  company_id: 7, as_of: '2027-01-12',
  totals: { calculated_amount: 600, prepared_amount: 400, paid_amount: 400, outstanding_amount: 200, unreserved_amount: 200, overdue_count: 0 },
  obligations: [
    obligation({ pay_period_id: 30 }),
    obligation({ pay_period_id: 29, period_start: '2026-11-01', period_end: '2026-11-15', pay_date: '2026-11-20', prepared_amount: 200,
      paid_amount: 200, outstanding_amount: 0, unreserved_amount: 0, status: 'paid',
      payments: [{ id: 81, payable_to: 'Treasurer of Guam', check_number: '3400', payment_method: 'check', payment_date: '2026-11-20', paid_at: '2026-11-20T01:00:00Z', status: 'paid', amount: 200 }] }),
    obligation({ pay_period_id: 31, period_start: '2027-01-01', period_end: '2027-01-15', pay_date: '2027-01-10', prepared_amount: 200,
      paid_amount: 200, outstanding_amount: 0, unreserved_amount: 0, status: 'paid' }),
  ],
  payments: [{ id: 81, payable_to: 'Treasurer of Guam', amount: 200, payment_method: 'check', payment_date: '2026-11-20', check_number: '3400',
    status: 'paid', paid_at: '2026-11-20T01:00:00Z', voided: false, has_remittance_proof: false, allocated_amount: 200 }],
} as PayrollLiabilityCenterData;

beforeEach(() => {
  recordingCenters.length = 0;
  vi.useFakeTimers({ toFake: ['Date'] });
  vi.setSystemTime(new Date('2027-01-12T00:00:00Z'));
});
afterEach(() => { cleanup(); vi.useRealTimers(); });

function renderCenter() {
  return render(<MemoryRouter><PayrollLiabilityCenter center={center} selectedCompanyId={7} loading={false} error={null} onPrepare={vi.fn()} onUpdated={vi.fn()} /></MemoryRouter>);
}

it('keeps last year\u2019s unpaid taxes and narrows only the paid history by date', () => {
  renderCenter();

  // This year's paid history by default: the 2027 payroll, not November 2026.
  const history = screen.getByRole('region', { name: 'Paid history' });
  expect((screen.getByLabelText('Paid history from') as HTMLInputElement).value).toBe('2027-01-01');
  expect(within(history).getByText(/Payday Jan 10, 2027/)).toBeTruthy();
  expect(within(history).queryByText(/Payday Nov 20, 2026/)).toBeNull();
  // December 2026 is unpaid and still shown on January 12.
  expect(screen.getByText('Guam Department of Revenue and Taxation · unpaid')).toBeTruthy();
  expect(screen.getByText('Not started')).toBeTruthy();

  // A range that leaves out every 2026 payroll still shows December's unpaid taxes.
  fireEvent.change(screen.getByLabelText('Paid history from'), { target: { value: '2027-01-05' } });
  expect(screen.getByText('Guam Department of Revenue and Taxation · unpaid')).toBeTruthy();
  // Widening it brings November's paid payroll and its linked check into the history.
  fireEvent.change(screen.getByLabelText('Paid history from'), { target: { value: '2026-11-01' } });
  expect(within(history).getByText(/Payday Nov 20, 2026/)).toBeTruthy();
  expect(within(history).getByRole('link', { name: /Check #3400/ }).getAttribute('href')).toBe('/checks-payments?tab=payments&payment=81');
});

it('gives Record payment every payroll and the proof-less paid check, whatever the date range', () => {
  renderCenter();
  fireEvent.change(screen.getByLabelText('Paid history from'), { target: { value: '2027-01-05' } });
  fireEvent.change(screen.getByLabelText('Paid history through'), { target: { value: '2027-01-06' } });
  expect(within(screen.getByRole('region', { name: 'Paid history' })).getByText('No fully paid payrolls in these dates.')).toBeTruthy();

  const latest = recordingCenters[recordingCenters.length - 1];
  expect(latest.obligations.map((row) => row.pay_period_id)).toEqual([30, 29, 31]);
  expect(latest.payments.filter((payment) => payment.paid_at && !payment.has_remittance_proof).map((payment) => payment.id)).toEqual([81]);
});

it('says what each total includes', () => {
  renderCenter();
  expect(screen.getByText('All unpaid paydays')).toBeTruthy();
  expect(screen.getByText('Fully paid payrolls listed below')).toBeTruthy();
  expect(screen.getByText(/gets the Guam income tax withheld/)).toBeTruthy();
  expect(screen.getByText(/gets Social Security and Medicare/)).toBeTruthy();
});

it('words a linked payment the way the Payments tab does', () => {
  const needsReplacement = { ...center, obligations: [obligation({ pay_period_id: 30, payments: [
    { id: 82, payable_to: 'Treasurer of Guam', check_number: '3401', payment_method: 'check', payment_date: '2026-12-22',
      paid_at: '2026-12-22T01:00:00Z', status: 'replacement_needed', amount: 200 },
  ] })] } as PayrollLiabilityCenterData;
  render(<MemoryRouter><PayrollLiabilityCenter center={needsReplacement} selectedCompanyId={7} loading={false} error={null} onPrepare={vi.fn()} onUpdated={vi.fn()} /></MemoryRouter>);
  expect(screen.getByText(/· Replacement needed/)).toBeTruthy();
  expect(screen.queryByText(/· Paid$/)).toBeNull();
});

it('lists unpaid taxes newest payday first and says who sets each due date', () => {
  const older = obligation({ pay_period_id: 27, period_start: '2026-10-01', period_end: '2026-10-15', pay_date: '2026-10-20' });
  const unordered = { ...center, obligations: [older, ...center.obligations] } as PayrollLiabilityCenterData;
  const { container } = render(<MemoryRouter><PayrollLiabilityCenter center={unordered} selectedCompanyId={7} loading={false} error={null} onPrepare={vi.fn()} onUpdated={vi.fn()} /></MemoryRouter>);

  expect(screen.getByRole('heading', { name: /Unpaid · every payroll, newest first/ })).toBeTruthy();
  expect(screen.getByTestId('liability-due-date-owner').textContent).toBe('Your payroll firm staff set each due date on its row. Estimates are shown separately from dates staff enter.');
  const history = screen.getByRole('region', { name: 'Paid history' });
  const unpaidPaydays = Array.from(container.querySelectorAll('p'))
    .filter((node) => !history.contains(node) && /^Payday /.test(node.textContent ?? ''))
    .map((node) => node.textContent);
  expect(unpaidPaydays).toEqual(['Payday Dec 20, 2026', 'Payday Oct 20, 2026']);
});

it('labels the chosen payday totals and distinguishes a partly paid balance from an overpayment', () => {
  const withBalances = { ...center, obligations: [
    obligation({ pay_period_id: 29, paid_amount: 50, outstanding_amount: 150, status: 'partially_paid' }),
    obligation({ pay_period_id: 29, authority: 'United States Treasury', paid_amount: 220, outstanding_amount: -20, status: 'credit' }),
    ...center.obligations.filter(row => row.pay_period_id !== 29),
  ] };
  render(<MemoryRouter><PayrollLiabilityCenter center={withBalances} selectedCompanyId={7} paydayId={29} loading={false} error={null} onPrepare={vi.fn()} onUpdated={vi.fn()} /></MemoryRouter>);
  const payday = screen.getByRole('region', { name: 'This payday · Dec 20, 2026' });
  expect(within(payday).getByText(DRT)).toBeTruthy();
  expect(within(payday).getAllByText('Taxes for this payday')).toHaveLength(2);
  expect(within(payday).getAllByText('$200.00')).toHaveLength(2);
  expect(within(payday).getByText('Still owed $150.00')).toBeTruthy();
  expect(within(payday).getByText('Overpaid by $20.00')).toBeTruthy();
  expect(screen.queryByText(/-\$20\.00/)).toBeNull();
  expect(payday.compareDocumentPosition(screen.getByText('All unpaid paydays')) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
});

it('groups unpaid balances and credits by payday month and shows the earliest entered date', () => {
  const grouped = { ...center, totals: { ...center.totals, outstanding_amount: 1.04 }, obligations: [
    obligation({ pay_period_id: 1, pay_date: '2027-01-08', outstanding_amount: 1.01, due_date: '2027-02-10' }),
    obligation({ pay_period_id: 2, pay_date: '2027-01-09', outstanding_amount: 0.08, due_date: '2027-02-03' }),
    obligation({ pay_period_id: 3, pay_date: '2026-12-31', outstanding_amount: -0.05, status: 'credit', due_date: '2027-01-13' }),
    ...center.obligations.filter(row => row.status === 'paid'),
  ] };
  render(<MemoryRouter><PayrollLiabilityCenter center={grouped} selectedCompanyId={7} loading={false} error={null} onPrepare={vi.fn()} onUpdated={vi.fn()} /></MemoryRouter>);
  const months = within(screen.getByRole('region', { name: 'Balance by payday month' }));
  expect(months.getByText('January 2027').nextElementSibling?.textContent).toBe('Still owed $1.09');
  expect(months.getByText('December 2026').nextElementSibling?.textContent).toBe('Overpaid by $0.05');
  expect(months.queryByText('November 2026')).toBeNull();
  expect(screen.getByText('Next due date Feb 3, 2027')).toBeTruthy();
});
