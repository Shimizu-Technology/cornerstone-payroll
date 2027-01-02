// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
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

  // From the start of last quarter, so a tax paid in the fall never looks missed in January.
  const history = screen.getByRole('region', { name: 'Paid history' });
  expect((screen.getByLabelText('Paid history from') as HTMLInputElement).value).toBe('2026-10-01');
  expect(within(history).getByText(/Payday Jan 10, 2027/)).toBeTruthy();
  expect(within(history).getByText(/Payday Nov 20, 2026/)).toBeTruthy();
  expect(within(history).queryByRole('button', { name: 'Show all paid taxes' })).toBeNull();
  // December 2026 is unpaid and still shown on January 12.
  expect(screen.getByText('Guam Department of Revenue and Taxation · unpaid')).toBeTruthy();
  expect(screen.getByText('Not started')).toBeTruthy();

  // A range that leaves out every 2026 payroll still shows December's unpaid taxes.
  fireEvent.change(screen.getByLabelText('Paid history from'), { target: { value: '2027-01-05' } });
  expect(screen.getByText('Guam Department of Revenue and Taxation · unpaid')).toBeTruthy();
  // It says what the dates leave out, and one press brings back November's paid payroll and its linked check.
  expect(within(history).queryByText(/Payday Nov 20, 2026/)).toBeNull();
  expect(within(history).getByText('1 paid tax is outside these dates.')).toBeTruthy();
  fireEvent.click(within(history).getByRole('button', { name: 'Show all paid taxes' }));
  expect(within(history).queryByText(/outside these dates/)).toBeNull();
  expect(within(history).getByText(/Payday Nov 20, 2026/)).toBeTruthy();
  expect(within(history).getByRole('link', { name: /Check #3400/ }).getAttribute('href')).toBe('/checks-payments?tab=payments&payment=81');
});

it('gives Record payment every payroll and the proof-less paid check, whatever the date range', () => {
  renderCenter();
  fireEvent.change(screen.getByLabelText('Paid history from'), { target: { value: '2027-01-05' } });
  fireEvent.change(screen.getByLabelText('Paid history through'), { target: { value: '2027-01-06' } });
  expect(within(screen.getByRole('region', { name: 'Paid history' })).getByText('Nothing paid in these dates.')).toBeTruthy();

  const latest = recordingCenters[recordingCenters.length - 1];
  expect(latest.obligations.map((row) => row.pay_period_id)).toEqual([30, 29, 31]);
  expect(latest.payments.filter((payment) => payment.paid_at && !payment.has_remittance_proof).map((payment) => payment.id)).toEqual([81]);
});

it('says what each total includes', () => {
  renderCenter();
  expect(screen.getByText('All unpaid paydays')).toBeTruthy();
  expect(screen.getByText('Listed in Paid history below')).toBeTruthy();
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

it('lists unpaid taxes newest payday first and says once per agency who sets the due dates', () => {
  const older = obligation({ pay_period_id: 27, period_start: '2026-10-01', period_end: '2026-10-15', pay_date: '2026-10-20' });
  const unordered = { ...center, obligations: [older, ...center.obligations] } as PayrollLiabilityCenterData;
  const { container } = render(<MemoryRouter><PayrollLiabilityCenter center={unordered} selectedCompanyId={7} loading={false} error={null} onPrepare={vi.fn()} onUpdated={vi.fn()} /></MemoryRouter>);

  expect(screen.getByRole('heading', { name: /Unpaid · every payroll, newest first/ })).toBeTruthy();
  expect(screen.getAllByText(/Your payroll firm staff set it on each payday below/)).toHaveLength(1);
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

// Two unpaid paydays for one agency: one past the due date staff entered, one with no date.
const twoPaydays = { ...center, remittance_estimates_enabled: false, obligations: [
  obligation({ pay_period_id: 30, calculated_amount: 100000, outstanding_amount: 100000, unreserved_amount: 100000 }),
  obligation({ pay_period_id: 28, period_start: '2026-11-16', period_end: '2026-11-30', pay_date: '2026-12-05', due_date: '2026-12-10', status: 'overdue',
    calculated_amount: 50000, outstanding_amount: 50000, unreserved_amount: 50000 }),
] } as PayrollLiabilityCenterData;
const renderTwo = (props: Partial<Parameters<typeof PayrollLiabilityCenter>[0]> = {}) => {
  const onPrepare = vi.fn();
  render(<MemoryRouter><PayrollLiabilityCenter center={twoPaydays} selectedCompanyId={7} loading={false} error={null} estimateSettingsPath="/modules"
    onPrepare={onPrepare} onUpdated={vi.fn()} {...props} /></MemoryRouter>);
  return onPrepare;
};

it('says who enters due dates, with the setup link, once for the agency', () => {
  renderTwo();
  expect(screen.getAllByText(/Your payroll firm staff set it on each payday below/)).toHaveLength(1);
  expect(screen.getAllByRole('link', { name: 'Turn on estimated due dates' })).toHaveLength(1);
});

it('calls only a payday past its entered due date late', () => {
  renderTwo();
  expect(screen.getByText('1 payday is late. It was due Dec 10, 2026.')).toBeTruthy();
  expect(screen.getAllByText('Late')).toHaveLength(1);
  expect(screen.getByText('Was due Dec 10, 2026')).toBeTruthy();
  expect(screen.getByText(/^No due date entered for 1 payday\./)).toBeTruthy();
});

it('shows the paydays and amounts a combined payment covers before it prepares anything', () => {
  const onPrepare = renderTwo();
  fireEvent.click(screen.getByRole('button', { name: 'Prepare combined $150,000.00 payment' }));
  const dialog = screen.getByRole('dialog', { name: 'One payment for 2 paydays' });
  expect(within(dialog).getAllByRole('listitem').map((item) => item.textContent)).toEqual([
    'Payday Dec 20, 2026Dec 1 – 15, 2026$100,000.00',
    'Payday Dec 5, 2026Nov 16 – 30, 2026Late. Was due Dec 10, 2026$50,000.00',
  ]);
  expect(within(dialog).getByText('$150,000.00')).toBeTruthy();
  expect(onPrepare).not.toHaveBeenCalled();
  fireEvent.click(within(dialog).getByRole('button', { name: 'Not now' }));
  expect(screen.queryByRole('dialog')).toBeNull();
  expect(onPrepare).not.toHaveBeenCalled();

  fireEvent.click(screen.getByRole('button', { name: 'Prepare combined $150,000.00 payment' }));
  fireEvent.click(screen.getByRole('button', { name: 'Continue to the payment' }));
  expect(onPrepare).toHaveBeenCalledExactlyOnceWith(twoPaydays.obligations);
});

describe('paydays in more than one month', () => {
  const inMonths = { ...center, obligations: [
    obligation({ pay_period_id: 1, pay_date: '2026-09-24' }),
    obligation({ pay_period_id: 2, pay_date: '2026-10-08', outstanding_amount: 300, unreserved_amount: 300 }),
    obligation({ pay_period_id: 3, pay_date: '2026-10-22' }),
    obligation({ pay_period_id: 4, pay_date: '2026-12-31', outstanding_amount: 50, unreserved_amount: 50 }),
  ] } as PayrollLiabilityCenterData;
  const open = () => {
    const onPrepare = vi.fn();
    render(<MemoryRouter><PayrollLiabilityCenter center={inMonths} selectedCompanyId={7} loading={false} error={null} onPrepare={onPrepare} onUpdated={vi.fn()} /></MemoryRouter>);
    fireEvent.click(screen.getByRole('button', { name: 'Prepare a month or quarter' }));
    return onPrepare;
  };
  const paydays = () => within(screen.getByRole('list', { name: 'Paydays covered' })).getAllByRole('listitem').map((item) => item.textContent?.match(/Payday (\w+ \d+, \d+)/)?.[1]);

  it('opens on the oldest month, and offers each month, quarter and everything with its amount', () => {
    open();
    expect(screen.getByRole('dialog', { name: 'One payment for 1 payday' })).toBeTruthy();
    expect(within(screen.getByLabelText('Pay for')).getAllByRole('option').map((option) => option.textContent)).toEqual([
      'September 2026 · 1 payday · $200.00', 'October 2026 · 2 paydays · $500.00', 'December 2026 · 1 payday · $50.00',
      'Oct to Dec 2026 (quarter 4) · 3 paydays · $550.00', 'All unpaid · 4 paydays · $750.00',
    ]);
    expect(paydays()).toEqual(['Sep 24, 2026']);
  });

  it('prepares only the chosen month or quarter', () => {
    const onPrepare = open();
    fireEvent.change(screen.getByLabelText('Pay for'), { target: { value: '2026-10' } });
    expect(paydays()).toEqual(['Oct 22, 2026', 'Oct 8, 2026']);
    fireEvent.change(screen.getByLabelText('Pay for'), { target: { value: '2026-Q4' } });
    expect(paydays()).toEqual(['Dec 31, 2026', 'Oct 22, 2026', 'Oct 8, 2026']);
    fireEvent.click(screen.getByRole('button', { name: 'Continue to the payment' }));
    expect(onPrepare.mock.calls[0][0].map((row: PayrollLiabilityCenterObligation) => row.pay_period_id)).toEqual([4, 3, 2]);
  });

  it('says what mixing quarters means before it is done', () => {
    open();
    expect(screen.queryByText(/more than one quarter/)).toBeNull();
    fireEvent.change(screen.getByLabelText('Pay for'), { target: { value: 'all' } });
    expect(screen.getByText(/more than one quarter/)).toBeTruthy();
  });
});

describe('a combined payment window left open', () => {
  const open = (props: Partial<Parameters<typeof PayrollLiabilityCenter>[0]> = {}) => {
    const onPrepare = vi.fn();
    const view = (changes: Partial<Parameters<typeof PayrollLiabilityCenter>[0]> = {}) => <MemoryRouter><PayrollLiabilityCenter center={twoPaydays}
      selectedCompanyId={7} loading={false} error={null} onPrepare={onPrepare} onUpdated={vi.fn()} {...props} {...changes} /></MemoryRouter>;
    const { rerender } = render(view());
    fireEvent.click(screen.getByRole('button', { name: 'Prepare combined $150,000.00 payment' }));
    return { onPrepare, update: (changes: Partial<Parameters<typeof PayrollLiabilityCenter>[0]>) => rerender(view(changes)) };
  };
  const [first, second] = twoPaydays.obligations;

  it('shows and prepares the newest amounts, and says they changed', () => {
    const { onPrepare, update } = open();
    expect(screen.queryByRole('alert')).toBeNull();
    update({ loading: true });
    expect((screen.getByRole('button', { name: 'Checking the amounts…' }) as HTMLButtonElement).disabled).toBe(true);

    const changed = { ...first, unreserved_amount: 80000, outstanding_amount: 80000 };
    update({ center: { ...twoPaydays, obligations: [changed, second] } });
    const dialog = screen.getByRole('dialog', { name: 'One payment for 2 paydays' });
    expect(within(dialog).getByText('$130,000.00')).toBeTruthy();
    expect(within(dialog).queryByText('$100,000.00')).toBeNull();
    expect(within(dialog).getByRole('alert').textContent).toContain('The taxes owed changed while this was open.');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Continue with the new amounts' }));
    expect(onPrepare).toHaveBeenCalledExactlyOnceWith([changed, second]);
  });

  it('says nothing changed when the same figures load again', () => {
    const { onPrepare, update } = open();
    const reloaded = { ...twoPaydays, obligations: twoPaydays.obligations.map((row) => ({ ...row })) };
    update({ center: reloaded });
    expect(screen.queryByRole('alert')).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Continue to the payment' }));
    expect(onPrepare).toHaveBeenCalledExactlyOnceWith(reloaded.obligations);
  });

  it.each<[string, Partial<Parameters<typeof PayrollLiabilityCenter>[0]>]>([
    ['another client is chosen', { selectedCompanyId: 8 }],
    ['another client’s figures arrive', { selectedCompanyId: 8, center: { ...twoPaydays, company_id: 8 } }],
    ['the person can only view', { readOnly: true }],
    ['one payday is left', { center: { ...twoPaydays, obligations: [first, { ...second, unreserved_amount: 0 }] } }],
  ])('closes for good when %s', (_when, changes) => {
    const { onPrepare, update } = open();
    update(changes);
    expect(screen.queryByRole('dialog')).toBeNull();
    update({});
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(onPrepare).not.toHaveBeenCalled();
  });
});

it('sends Already paid this? to the payment form for that payday', () => {
  const onPrepare = renderTwo();
  const links = screen.getAllByRole('button', { name: 'Already paid this?' });
  expect(links).toHaveLength(2);
  fireEvent.click(links[1]);
  expect(onPrepare).toHaveBeenCalledExactlyOnceWith([twoPaydays.obligations[1]], { paid: true });
});

it('shows a view-only person what is owed, and nothing to change', () => {
  renderTwo({ readOnly: true });
  expect(screen.getByText('1 payday is late. It was due Dec 10, 2026.')).toBeTruthy();
  expect(screen.getByText('Due Dec 10, 2026')).toBeTruthy();
  expect(screen.queryByRole('button')).toBeNull();
  expect(screen.queryByLabelText(/^Due date for/)).toBeNull();
});
