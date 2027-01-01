// @vitest-environment jsdom

import { readFileSync } from 'node:fs';
import path from 'node:path';
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import type { PayrollLiabilityCenter as PayrollLiabilityCenterData } from '@/types';
import { getRemittanceEstimates, type RemittanceEstimateRow, type RemittanceEstimates } from '@/services/remittance-estimates';
import { getDueDateEstimate } from '@/services/remittance-queue';
import { PayrollLiabilityCenter } from './PayrollLiabilityCenter';

// Read at run time: the staging image builds web/ on its own, where docs/ isn't present to import.
const fixture = JSON.parse(
  readFileSync(path.resolve(__dirname, '../../../../docs/contracts/fixtures/remittance_estimate.v1.json'), 'utf8'),
) as { remittance_estimates: RemittanceEstimates };

vi.mock('@/services/remittance-estimates', () => ({ getRemittanceEstimates: vi.fn() }));
vi.mock('@/services/remittance-queue', () => ({ getDueDateEstimate: vi.fn(async () => null) }));

const apiMocks = vi.hoisted(() => ({ updateDueDate: vi.fn() }));

vi.mock(import('@/services/api'), async importOriginal => {
  const actual = await importOriginal();
  return { ...actual, payrollLiabilityCenterApi: { ...actual.payrollLiabilityCenterApi, updateDueDate: apiMocks.updateDueDate } };
});

const recordingMocks = vi.hoisted(() => ({ get: vi.fn() }));
vi.mock('@/services/remittance-recording', () => ({ remittanceRecording: { get: recordingMocks.get } }));

// Said once for an agency, above its paydays.
const NO_DUE_DATE = 'No due date entered. Your payroll firm staff set it on each payday below.';

const center: PayrollLiabilityCenterData = {
  company_id: 7,
  as_of: '2026-09-14',
  remittance_estimates_enabled: false,
  remittance_recording_enabled: false,
  totals: {
    calculated_amount: 448,
    prepared_amount: 124,
    paid_amount: 0,
    outstanding_amount: 448,
    unreserved_amount: 324,
    overdue_count: 0,
  },
  obligations: [
    {
      key: '17:United States Treasury',
      pay_period_id: 17,
      authority: 'United States Treasury',
      liability_date: '2026-08-20',
      period_start: '2026-08-01',
      period_end: '2026-08-15',
      pay_date: '2026-08-20',
      due_date: null,
      calculated_amount: 124,
      prepared_amount: 124,
      paid_amount: 0,
      outstanding_amount: 124,
      unreserved_amount: 0,
      status: 'prepared',
      entry_ids: [1, 2],
      categories: [
        { category: 'social_security_employee', amount: 62 },
        { category: 'social_security_employer', amount: 62 },
      ],
    },
    {
      key: '18:United States Treasury',
      pay_period_id: 18,
      authority: 'United States Treasury',
      liability_date: '2026-09-05',
      period_start: '2026-08-16',
      period_end: '2026-08-31',
      pay_date: '2026-09-05',
      due_date: null,
      calculated_amount: 124,
      prepared_amount: 0,
      paid_amount: 0,
      outstanding_amount: 124,
      unreserved_amount: 124,
      status: 'unpaid',
      entry_ids: [3, 4],
      categories: [{ category: 'medicare_employee', amount: 124 }],
    },
    {
      key: '18:Guam Department of Revenue and Taxation',
      pay_period_id: 18,
      authority: 'Guam Department of Revenue and Taxation',
      liability_date: '2026-09-05',
      period_start: '2026-08-16',
      period_end: '2026-08-31',
      pay_date: '2026-09-05',
      due_date: null,
      calculated_amount: 200,
      prepared_amount: 0,
      paid_amount: 0,
      outstanding_amount: 200,
      unreserved_amount: 200,
      status: 'unpaid',
      entry_ids: [5],
      categories: [{ category: 'guam_income_tax_withheld', amount: 200 }],
    },
  ],
  payments: [],
};

describe('PayrollLiabilityCenter', () => {
  beforeEach(() => {
    apiMocks.updateDueDate.mockReset();
    vi.mocked(getRemittanceEstimates).mockReset().mockResolvedValue(fixture.remittance_estimates as RemittanceEstimates);
    vi.mocked(getDueDateEstimate).mockReset().mockResolvedValue(null);
    recordingMocks.get.mockReset().mockResolvedValue({ withdraw_only: false, next_page: null, periods: [], reservations: [], settlements: [] });
  });
  afterEach(cleanup);

  it('shows the shared estimate contract in an independent collapsible panel', async () => {
    const enabledCenter = { ...center, remittance_estimates_enabled: true };
    vi.mocked(getRemittanceEstimates).mockResolvedValue(fixture.remittance_estimates as RemittanceEstimates);
    render(<PayrollLiabilityCenter center={enabledCenter} selectedCompanyId={7} loading={false} error={null} onPrepare={vi.fn()} onUpdated={vi.fn()} />);
    const summary = await screen.findByText('Due-date estimates');
    expect(summary.parentElement?.hasAttribute('open')).toBe(false);
    await userEvent.click(summary);
    expect(summary.parentElement?.hasAttribute('open')).toBe(true);
    expect(screen.getByText('Estimated latest date Dec 25, 2026')).toBeTruthy();
    expect(screen.getByText(/Estimated from the scheduled payday \(Dec 20\)/)).toBeTruthy();
    expect(screen.getByText('$100.00 employee withheld')).toBeTruthy();
    expect(screen.getByText('$50.00 employer contribution')).toBeTruthy();
    expect(screen.getByText('Payment date unverified.')).toBeTruthy();
    expect(screen.getByText(/Example union dues/)).toBeTruthy();
    expect(getRemittanceEstimates).toHaveBeenCalledWith(7, expect.any(AbortSignal), 1);
  });

  it('skips fetching estimates and recording when their switches are off', () => {
    render(<PayrollLiabilityCenter center={{ ...center, remittance_estimates_enabled: false, remittance_recording_enabled: false }} selectedCompanyId={7} loading={false} error={null} onPrepare={vi.fn()} onUpdated={vi.fn()} />);
    expect(getRemittanceEstimates).not.toHaveBeenCalled();
    expect(recordingMocks.get).not.toHaveBeenCalled();
    expect(screen.queryByText('Due-date estimates')).toBeNull();
    expect(screen.getByText('United States Treasury')).toBeTruthy();
  });

  it('shows an error when estimates return a real 404 while the switch is on', async () => {
    const enabledCenter = { ...center, remittance_estimates_enabled: true };
    vi.mocked(getRemittanceEstimates).mockRejectedValueOnce(new ApiError('Not found', 404));
    render(<PayrollLiabilityCenter center={enabledCenter} selectedCompanyId={7} loading={false} error={null} onPrepare={vi.fn()} onUpdated={vi.fn()} />);
    expect((await screen.findByText('Due-date estimates could not be loaded.')).closest('details')?.open).toBe(true);
    expect(getRemittanceEstimates).toHaveBeenCalledTimes(1);
  });

  it.each([403, 404])('keeps typed date information when an older API omits the flag and estimates return %s', async status => {
    const legacyCenter: PayrollLiabilityCenterData = { ...center, remittance_estimates_enabled: undefined };
    vi.mocked(getRemittanceEstimates).mockResolvedValueOnce(fixture.remittance_estimates as RemittanceEstimates);
    const { rerender } = render(<PayrollLiabilityCenter center={legacyCenter} selectedCompanyId={7} loading={false} error={null} onPrepare={vi.fn()} onUpdated={vi.fn()} />);
    expect(await screen.findByText('Due-date estimates')).toBeTruthy();

    vi.mocked(getRemittanceEstimates).mockRejectedValueOnce(new ApiError('Unavailable', status));
    rerender(<PayrollLiabilityCenter center={{ ...legacyCenter }} selectedCompanyId={7} loading={false} error={null} onPrepare={vi.fn()} onUpdated={vi.fn()} />);
    await waitFor(() => expect(getRemittanceEstimates).toHaveBeenCalledTimes(2));
    expect(screen.queryByText('Due-date estimates')).toBeNull();
    expect(screen.queryByText('Due-date estimates could not be loaded.')).toBeNull();
    expect(screen.getAllByText(NO_DUE_DATE)).toHaveLength(2);
    expect(screen.queryByText(/estimates aren’t shown/)).toBeNull();
  });

  it('shows an initial error and retries without affecting the Center', async () => {
    const enabledCenter = { ...center, remittance_estimates_enabled: true };
    vi.mocked(getRemittanceEstimates)
      .mockRejectedValueOnce(new Error('Synthetic failure'))
      .mockResolvedValueOnce(fixture.remittance_estimates as RemittanceEstimates);
    render(<PayrollLiabilityCenter center={enabledCenter} selectedCompanyId={7} loading={false} error={null} onPrepare={vi.fn()} onUpdated={vi.fn()} />);
    expect((await screen.findByText('Due-date estimates could not be loaded.')).closest('details')?.open).toBe(true);
    expect(screen.getByText('United States Treasury')).toBeTruthy();
    expect(screen.getAllByText(NO_DUE_DATE)).toHaveLength(2);
    expect(screen.queryByText(/estimates aren’t shown/)).toBeNull();
    await userEvent.click(screen.getByRole('button', { name: 'Retry estimates' }));
    expect(await screen.findByText('Estimated latest date Dec 25, 2026')).toBeTruthy();
  });

  it('removes the panel during a client change even if the previous Center response is still present', async () => {
    const enabledCenter = { ...center, remittance_estimates_enabled: true };
    vi.mocked(getRemittanceEstimates).mockResolvedValue(fixture.remittance_estimates as RemittanceEstimates);
    const props = { center: enabledCenter, loading: false, error: null, onPrepare: vi.fn(), onUpdated: vi.fn() };
    const { rerender } = render(<PayrollLiabilityCenter {...props} selectedCompanyId={7} />);
    expect(await screen.findByText('Due-date estimates')).toBeTruthy();
    rerender(<PayrollLiabilityCenter {...props} selectedCompanyId={19} />);
    expect(screen.queryByText('Due-date estimates')).toBeNull();
    expect(getRemittanceEstimates).toHaveBeenCalledTimes(1);
  });

  it('distinguishes prepared from paid and prepares the exact available obligation', async () => {
    const user = userEvent.setup();
    const onPrepare = vi.fn();
    render(<PayrollLiabilityCenter center={center} selectedCompanyId={7} loading={false} error={null} onPrepare={onPrepare} onUpdated={vi.fn()} />);

    expect(screen.getByText('Prepared')).toBeTruthy();
    expect(screen.getAllByText('Not started')).toHaveLength(2);
    expect(screen.getByText(/^Employee Social Security/).textContent).toBe('Employee Social Security · $62.00');
    await user.click(screen.getByRole('button', { name: 'Prepare $124.00' }));
    expect(onPrepare).toHaveBeenCalledWith([center.obligations[1]]);
  });

  it.each([false, true])('sends Already paid this? to Record payment when allowed, else to preparing the payment (withdraw-only %s)', async (withdrawOnly) => {
    const obligation = center.obligations[1];
    const onPrepare = vi.fn();
    recordingMocks.get.mockResolvedValue({ withdraw_only: withdrawOnly, next_page: null,
      periods: [{ id: obligation.pay_period_id }], reservations: [], settlements: [] });
    render(<PayrollLiabilityCenter center={{ ...center, remittance_recording_enabled: true }} selectedCompanyId={7} loading={false} error={null} onPrepare={onPrepare} onUpdated={vi.fn()} />);

    if (withdrawOnly) {
      await waitFor(() => expect(recordingMocks.get).toHaveBeenCalled());
      const rowActions = screen.getByRole('button', { name: 'Prepare $124.00' }).parentElement!;
      await userEvent.click(await within(rowActions).findByRole('button', { name: 'Already paid this?' }));
      expect(onPrepare).toHaveBeenCalledExactlyOnceWith([obligation], { paid: true });
      expect(screen.queryByRole('dialog', { name: 'Record payment' })).toBeNull();
      return;
    }
    const rowActions = screen.getByRole('button', { name: 'Prepare $124.00' }).parentElement!;
    await userEvent.click(await within(rowActions).findByRole('button', { name: 'Already paid this?' }));
    expect(await screen.findByRole('dialog', { name: 'Record payment' })).toBeTruthy();
    expect((screen.getByLabelText('Recipient') as HTMLSelectElement).value).toBe(obligation.authority);
    expect(screen.getByLabelText('Payment date', { exact: true })).toBeTruthy();
    expect(screen.getByLabelText('Confirmation number')).toBeTruthy();
    expect(onPrepare).not.toHaveBeenCalled();
  });

  const recordingCenter = { ...center, remittance_recording_enabled: true };
  const renderRecording = () => {
    const onPrepare = vi.fn();
    render(<PayrollLiabilityCenter center={recordingCenter} selectedCompanyId={7} loading={false} error={null} onPrepare={onPrepare} onUpdated={vi.fn()} />);
    return onPrepare;
  };
  const recordingPage = (periods: number[], next_page: number | null) => ({ withdraw_only: false, next_page, periods: periods.map((id) => ({ id })), reservations: [], settlements: [] });
  const paidLinks = () => screen.queryAllByRole('button', { name: 'Already paid this?' });

  it('says recorded payments couldn’t load, with Try again, and never offers the flow without proof', async () => {
    recordingMocks.get.mockRejectedValueOnce(new ApiError('Temporary server error', 500))
      .mockResolvedValueOnce(recordingPage(center.obligations.map((row) => row.pay_period_id), null));
    const onPrepare = renderRecording();
    expect((await screen.findByRole('alert')).textContent).toContain('couldn’t be loaded');
    expect(paidLinks()).toHaveLength(0);
    await userEvent.click(screen.getByRole('button', { name: 'Try again' }));
    await waitFor(() => expect(paidLinks().length).toBeGreaterThan(0));
    expect(screen.queryByRole('alert')).toBeNull();
    await userEvent.click(paidLinks()[0]);
    expect(await screen.findByRole('dialog', { name: 'Record payment' })).toBeTruthy();
    expect(onPrepare).not.toHaveBeenCalled();
  });

  it('loads the page a payday is on, then opens Record payment for it', async () => {
    const payday = center.obligations[1];
    recordingMocks.get.mockReset().mockResolvedValueOnce(recordingPage([901], 2))
      .mockResolvedValueOnce(recordingPage([902], 3)).mockRejectedValueOnce(new ApiError('Temporary server error', 500))
      .mockResolvedValueOnce(recordingPage([payday.pay_period_id], null));
    const onPrepare = renderRecording();
    const row = screen.getByRole('button', { name: 'Prepare $124.00' }).parentElement!;
    await userEvent.click(await within(row).findByRole('button', { name: 'Already paid this?' }));
    // The third page failed: it says so on that payday and picks up from there.
    expect((await within(row).findByRole('alert')).textContent).toContain('couldn’t be loaded');
    expect(screen.queryByRole('dialog')).toBeNull();
    await userEvent.click(within(row).getByRole('button', { name: 'Try again' }));
    expect(await screen.findByRole('dialog', { name: 'Record payment' })).toBeTruthy();
    expect((screen.getByLabelText('Recipient') as HTMLSelectElement).value).toBe(payday.authority);
    expect(recordingMocks.get.mock.calls.map(([, , page]) => page)).toEqual([undefined, 2, 3, 3]);
    expect(onPrepare).not.toHaveBeenCalled();
  });

  it('says so when no page has the payday', async () => {
    recordingMocks.get.mockReset().mockResolvedValue(recordingPage([901], null));
    const onPrepare = renderRecording();
    const row = screen.getByRole('button', { name: 'Prepare $124.00' }).parentElement!;
    await userEvent.click(await within(row).findByRole('button', { name: 'Already paid this?' }));
    expect((await within(row).findByRole('alert')).textContent).toContain('can’t be recorded for this payday yet');
    expect(onPrepare).not.toHaveBeenCalled();
  });

  it('waits to hear whether an older API records payments before offering another way', async () => {
    let refuse!: (reason: unknown) => void;
    recordingMocks.get.mockReset().mockReturnValueOnce(new Promise((_resolve, reject) => { refuse = reject; }));
    render(<PayrollLiabilityCenter center={{ ...center, remittance_recording_enabled: undefined }} selectedCompanyId={7} loading={false} error={null}
      onPrepare={vi.fn()} onUpdated={vi.fn()} />);
    await waitFor(() => expect(recordingMocks.get).toHaveBeenCalled());
    expect(paidLinks()).toHaveLength(0);
    refuse(new ApiError('Remittance recording is off for this client', 404));
    await waitFor(() => expect(paidLinks().length).toBeGreaterThan(0));
  });

  it('closes an open payment window, and one still opening, when the page turns view-only', async () => {
    const payday = center.obligations[1];
    let answer!: (page: unknown) => void;
    recordingMocks.get.mockReset().mockResolvedValueOnce(recordingPage([payday.pay_period_id], 2))
      .mockReturnValueOnce(new Promise((resolve) => { answer = resolve; }));
    const page = (readOnly: boolean) => <PayrollLiabilityCenter center={recordingCenter} selectedCompanyId={7} loading={false} error={null}
      readOnly={readOnly} onPrepare={vi.fn()} onUpdated={vi.fn()} />;
    const { rerender } = render(page(false));
    const row = () => screen.getByRole('button', { name: 'Prepare $124.00' }).parentElement!;
    await userEvent.click(await within(row()).findByRole('button', { name: 'Already paid this?' }));
    expect(await screen.findByRole('dialog', { name: 'Record payment' })).toBeTruthy();
    rerender(page(true));
    expect(screen.queryByRole('dialog')).toBeNull();
    rerender(page(false));
    expect(screen.queryByRole('dialog')).toBeNull();

    const earlier = screen.getByLabelText('Due date for United States Treasury 2026-08-15').closest<HTMLElement>('.grid')!;
    await userEvent.click(within(earlier).getByRole('button', { name: 'Already paid this?' }));
    await waitFor(() => expect(recordingMocks.get).toHaveBeenCalledTimes(2));
    rerender(page(true));
    await act(async () => answer(recordingPage([center.obligations[0].pay_period_id], null)));
    rerender(page(false));
    expect(screen.queryByRole('dialog')).toBeNull();
    expect((paidLinks()[0] as HTMLButtonElement).disabled).toBe(false);
  });

  it('marks a firm date from a draft DRT rule in the date editor', () => {
    const [first, second, drt] = center.obligations;
    const withDraft = { ...center, obligations: [
      first, second, { ...drt, due_date: '2026-10-15', firm_date_from_draft_drt: true },
    ] };
    render(<PayrollLiabilityCenter center={withDraft} selectedCompanyId={7} loading={false} error={null}
      onPrepare={vi.fn()} onUpdated={vi.fn()} />);
    const input = screen.getByLabelText('Due date for Guam Department of Revenue and Taxation 2026-08-31') as HTMLInputElement;
    expect(input.value).toBe('2026-10-15');
    expect(screen.getByText('From draft DRT rule')).toBeTruthy();
    cleanup();
    render(<PayrollLiabilityCenter center={withDraft} selectedCompanyId={7} loading={false} error={null} readOnly
      onPrepare={vi.fn()} onUpdated={vi.fn()} />);
    expect(screen.getByText('From draft DRT rule')).toBeTruthy();
  });

  it('saves an operator-reviewed due date and applies the returned worksheet', async () => {
    const user = userEvent.setup();
    const updated = { ...center, as_of: '2026-09-15' };
    apiMocks.updateDueDate.mockResolvedValue({ payroll_liability_center: updated });
    const onUpdated = vi.fn();
    render(<PayrollLiabilityCenter center={center} selectedCompanyId={7} loading={false} error={null} onPrepare={vi.fn()} onUpdated={onUpdated} />);

    const input = screen.getByLabelText('Due date for United States Treasury 2026-08-31');
    fireEvent.change(input, { target: { value: '2026-09-20' } });
    await waitFor(() => expect(screen.getAllByRole('button', { name: 'Save' }).some(button => !(button as HTMLButtonElement).disabled)).toBe(true));
    expect(screen.queryByLabelText('Reason (optional)')).toBeNull();
    const saveButtons = screen.getAllByRole('button', { name: 'Save' });
    await user.click(saveButtons.find((button) => !(button as HTMLButtonElement).disabled)!);

    await waitFor(() => expect(apiMocks.updateDueDate).toHaveBeenCalledWith({
      pay_period_id: 18,
      authority: 'United States Treasury',
      due_date: '2026-09-20',
    }));
    expect(onUpdated).toHaveBeenCalledWith(updated);
  });

  it('uses one estimates request for blank dates and only loads context for the opened editor', async () => {
    const row = {
      ...fixture.remittance_estimates.rows[0],
      pay_period_id: 18,
      authority: 'United States Treasury',
      tax_deposit_date: { status: 'deposit_due', due_on: '2026-09-18', draft: true, activation_id: 1, rule: 'monthly' },
    } as const;
    vi.mocked(getRemittanceEstimates).mockResolvedValue({
      ...fixture.remittance_estimates, rows: [row], pagination: { page: 1, next_page: 2 },
    });
    render(<PayrollLiabilityCenter center={{ ...center, remittance_estimates_enabled: true }} selectedCompanyId={7} loading={false} error={null} onPrepare={vi.fn()} onUpdated={vi.fn()} />);
    expect(await screen.findByText(/Draft deposit estimate Sep 18, 2026/)).toBeTruthy();
    expect(screen.getAllByText(/No due date entered/)).toHaveLength(2);
    expect(getRemittanceEstimates).toHaveBeenCalledTimes(1);
    expect(getDueDateEstimate).not.toHaveBeenCalled();

    const editor = screen.getByLabelText('Due date for United States Treasury 2026-08-31');
    expect(editor).toHaveProperty('value', '');
    fireEvent.focus(editor);
    fireEvent.change(editor, { target: { value: '2026-09-20' } });
    expect(getDueDateEstimate).toHaveBeenCalledExactlyOnceWith(7, 18, 'United States Treasury', expect.any(AbortSignal));
    expect(getRemittanceEstimates).toHaveBeenCalledTimes(1);
  });

  const estimateRow = (index: number, overrides: Partial<RemittanceEstimateRow> = {}): RemittanceEstimateRow => {
    const obligation = center.obligations[index];
    return { ...fixture.remittance_estimates.rows[0], pay_period_id: obligation.pay_period_id,
      authority: obligation.authority, estimated_latest_on: null, tax_deposit_date: undefined, ...overrides };
  };

  function renderDueDates(rows: RemittanceEstimateRow[], changes: Partial<PayrollLiabilityCenterData> = {}, nextPage: number | null = null): void {
    vi.mocked(getRemittanceEstimates).mockResolvedValue({ ...fixture.remittance_estimates, rows, pagination: { page: 1, next_page: nextPage } });
    render(<PayrollLiabilityCenter center={{ ...center, remittance_estimates_enabled: true, ...changes }}
      selectedCompanyId={7} loading={false} error={null} onPrepare={vi.fn()} onUpdated={vi.fn()} />);
  }

  it.each(['2026-09-13', '2026-09-23'])('leads with another payday’s earlier estimate when a staff-entered date is %s', async date => {
    renderDueDates([
      estimateRow(0),
      estimateRow(1, { estimated_latest_on: '2026-09-18' }),
      estimateRow(2),
    ], { obligations: [
      { ...center.obligations[0], due_date: date }, center.obligations[1], center.obligations[2],
    ] });
    expect(await screen.findByText('Next estimated due date Sep 18, 2026')).toBeTruthy();
    if (date < center.as_of) expect(screen.getByText('1 payday is late. It was due Sep 13, 2026.')).toBeTruthy();
    else expect(screen.queryByText('Next due date Sep 23, 2026')).toBeNull();
  });

  it.each(['2026-09-10', '2026-09-18'])('uses the staff-entered date instead of the same payday’s %s estimate', async estimated => {
    renderDueDates([
      estimateRow(0, { estimated_latest_on: estimated }), estimateRow(1), estimateRow(2),
    ], { obligations: center.obligations.map((row, i) => i === 0 ? { ...row, due_date: '2026-09-23' } : row) });
    await screen.findByText('Due-date estimates');
    expect(screen.getByText('Next due date Sep 23, 2026')).toBeTruthy();
    expect(screen.queryByText(/Next estimated due date|has passed/)).toBeNull();
  });

  it('does not say estimates are missing while they are still loading', () => {
    vi.mocked(getRemittanceEstimates).mockReturnValue(new Promise(() => {}));
    render(<PayrollLiabilityCenter center={{ ...center, remittance_estimates_enabled: true }}
      selectedCompanyId={7} loading={false} error={null} onPrepare={vi.fn()} onUpdated={vi.fn()} />);
    expect(screen.getAllByText(NO_DUE_DATE).length).toBeGreaterThan(0);
    expect(screen.queryByText(/estimates aren’t shown/)).toBeNull();
  });

  it('describes a past estimate without calling it the next date or saying payment is overdue', async () => {
    renderDueDates([estimateRow(0, { estimated_latest_on: '2026-09-10' }), estimateRow(1), estimateRow(2)]);
    expect(await screen.findByText('The estimated due date of Sep 10, 2026 has passed.')).toBeTruthy();
    expect(screen.queryByText(/Next estimated due date|(is|are) late/)).toBeNull();
    expect(screen.getAllByText(NO_DUE_DATE)).toHaveLength(2);
  });

  it('names the earliest date when more than one estimate has passed', async () => {
    renderDueDates([estimateRow(0, { estimated_latest_on: '2026-09-10' }), estimateRow(1, { estimated_latest_on: '2026-09-08' })]);
    expect(await screen.findByText('Earliest estimated due date Sep 8, 2026 has passed.')).toBeTruthy();
  });

  it('shows a staff-entered DRT date and leaves the draft date in the estimates panel', async () => {
    renderDueDates([estimateRow(0), estimateRow(1), estimateRow(2, {
      tax_deposit_date: { status: 'deposit_due', due_on: '2026-09-19', draft: true, activation_id: 1, rule: 'monthly' },
    })], { obligations: center.obligations.map((row, i) => i === 2 ? { ...row, due_date: '2026-09-21' } : row) });
    await screen.findByText('Due-date estimates');
    expect(screen.getByText('Next due date Sep 21, 2026')).toBeTruthy();
    expect(screen.queryByText(/Draft due date Sep 19/)).toBeNull();
  });

  it('points to the estimates pages when the agency has unpaid rows beyond the loaded page', async () => {
    renderDueDates([estimateRow(0), estimateRow(1)], {}, 2);
    const panel = await screen.findByText('Due-date estimates');
    const drt = screen.getByRole('heading', { name: /Guam Department of Revenue and Taxation · unpaid/ }).closest('section')!;
    expect(within(drt).getByText(/Some paydays’ estimates aren’t shown here/)).toBeTruthy();
    expect(within(drt).getByText(NO_DUE_DATE)).toBeTruthy();
    expect(getRemittanceEstimates).toHaveBeenCalledTimes(1);

    vi.mocked(getRemittanceEstimates).mockResolvedValueOnce({ ...fixture.remittance_estimates,
      rows: [estimateRow(2, { estimated_latest_on: '2026-09-18' })], pagination: { page: 2, next_page: null } });
    fireEvent.click(panel);
    fireEvent.click(within(panel.closest('details')!).getByRole('button', { name: 'Next' }));
    expect(await screen.findByText('Page 2')).toBeTruthy();
    expect(getRemittanceEstimates).toHaveBeenLastCalledWith(7, expect.any(AbortSignal), 2);
    expect(within(drt).queryByText('Next estimated due date Sep 18, 2026')).toBeNull();
  });

  const onSecondPage = async (): Promise<{ rerender: ReturnType<typeof render>['rerender']; props: Omit<Parameters<typeof PayrollLiabilityCenter>[0], 'center'> }> => {
    const props = { selectedCompanyId: 7, loading: false, error: null, onPrepare: vi.fn(), onUpdated: vi.fn() };
    vi.mocked(getRemittanceEstimates).mockReset().mockResolvedValueOnce({ ...fixture.remittance_estimates,
      rows: [estimateRow(0, { estimated_latest_on: '2026-09-18' })], pagination: { page: 1, next_page: 2 } });
    const { rerender } = render(<PayrollLiabilityCenter {...props} center={{ ...center, remittance_estimates_enabled: true }} />);
    expect(await screen.findByText('Next estimated due date Sep 18, 2026')).toBeTruthy();
    fireEvent.click(screen.getByText('Due-date estimates'));
    return { rerender, props };
  };

  it('stops using the first page when a later page fails, and reads both again on retry', async () => {
    await onSecondPage();
    vi.mocked(getRemittanceEstimates).mockRejectedValueOnce(new Error('offline'));
    fireEvent.click(screen.getByRole('button', { name: 'Next' }));
    expect(await screen.findByText('Due-date estimates could not be loaded.')).toBeTruthy();
    expect(screen.queryByText(/Next estimated due date|estimates aren’t shown/)).toBeNull();

    vi.mocked(getRemittanceEstimates).mockImplementation(async (_company, _signal, page) => ({ ...fixture.remittance_estimates,
      rows: [estimateRow(page === 1 ? 0 : 2, { estimated_latest_on: page === 1 ? '2026-09-18' : '2026-09-25' })],
      pagination: { page: page ?? 1, next_page: page === 1 ? 2 : null } }));
    fireEvent.click(screen.getByRole('button', { name: 'Retry estimates' }));
    expect(await screen.findByText('Page 2')).toBeTruthy();
    expect(await screen.findByText('Next estimated due date Sep 18, 2026')).toBeTruthy();
  });

  it('refreshes the first page when balances change while a later page is open', async () => {
    const { rerender, props } = await onSecondPage();
    vi.mocked(getRemittanceEstimates).mockImplementation(async (_company, _signal, page) => ({ ...fixture.remittance_estimates,
      rows: page === 1 ? [estimateRow(0, { estimated_latest_on: '2026-09-22' })] : [], pagination: { page: page ?? 1, next_page: page === 1 ? 2 : null } }));
    fireEvent.click(screen.getByRole('button', { name: 'Next' }));
    expect(await screen.findByText('Page 2')).toBeTruthy();
    expect(getRemittanceEstimates).toHaveBeenCalledTimes(2);

    rerender(<PayrollLiabilityCenter {...props} center={{ ...center, remittance_estimates_enabled: true }} />);
    expect(await screen.findByText('Next estimated due date Sep 22, 2026')).toBeTruthy();
    expect(screen.getByText('Page 2')).toBeTruthy();
    expect(getRemittanceEstimates).toHaveBeenCalledTimes(4);
  });

  it('leaves out the pagination hint when the only page omits a payday', async () => {
    renderDueDates([estimateRow(0), estimateRow(1)]);
    await screen.findByText('Due-date estimates');
    expect(screen.getAllByText(NO_DUE_DATE)).toHaveLength(2);
    expect(screen.queryByText(/estimates aren’t shown/)).toBeNull();
  });

  it.each(['switching clients', 'turning estimates off'])('discards page one after %s and waits for a fresh response', async (change) => {
    const pageOne = { ...fixture.remittance_estimates, rows: [estimateRow(0, { estimated_latest_on: '2026-09-18' })],
      pagination: { page: 1, next_page: 2 } };
    const enabledCenter = { ...center, remittance_estimates_enabled: true };
    vi.mocked(getRemittanceEstimates).mockResolvedValueOnce(pageOne).mockReturnValue(new Promise(() => {}));
    const props = { loading: false, error: null, onPrepare: vi.fn(), onUpdated: vi.fn() };
    const { rerender } = render(<PayrollLiabilityCenter {...props} center={enabledCenter} selectedCompanyId={7} />);
    expect(await screen.findByText('Next estimated due date Sep 18, 2026')).toBeTruthy();
    expect(screen.getAllByText(/estimates aren’t shown/)).toHaveLength(2);

    const intermediate = change === 'switching clients'
      ? { ...enabledCenter, company_id: 19 }
      : { ...enabledCenter, remittance_estimates_enabled: false };
    rerender(<PayrollLiabilityCenter {...props} center={intermediate} selectedCompanyId={intermediate.company_id} />);
    rerender(<PayrollLiabilityCenter {...props} center={enabledCenter} selectedCompanyId={7} />);

    expect(getRemittanceEstimates).toHaveBeenCalledTimes(change === 'switching clients' ? 3 : 2);
    expect(screen.queryByText('Next estimated due date Sep 18, 2026')).toBeNull();
    expect(screen.queryByText(/estimates aren’t shown/)).toBeNull();
    expect(screen.getAllByText(NO_DUE_DATE)).toHaveLength(2);
  });

  it('shows only staff-entered date information when estimates are switched off', () => {
    renderDueDates([estimateRow(0, { estimated_latest_on: '2026-09-18' })], { remittance_estimates_enabled: false });
    expect(screen.getAllByText(NO_DUE_DATE)).toHaveLength(2);
    expect(screen.queryByText(/Next estimated due date|has passed|estimates aren’t shown/)).toBeNull();
    expect(getRemittanceEstimates).not.toHaveBeenCalled();
  });

  it('omits a payday month whose amounts and credits net to zero', () => {
    renderDueDates([], { remittance_estimates_enabled: false, obligations: [
      center.obligations[0],
      { ...center.obligations[1], outstanding_amount: 200 },
      { ...center.obligations[2], outstanding_amount: -200, status: 'credit' },
    ] });
    const months = screen.getByRole('region', { name: 'Balance by payday month' });
    expect(within(months).getByText('August 2026')).toBeTruthy();
    expect(within(months).queryByText('September 2026')).toBeNull();
  });

  it('shows the optional reason for a later date and submits it with the reviewed date', async () => {
    const user = userEvent.setup();
    vi.mocked(getDueDateEstimate).mockResolvedValueOnce('2026-09-18');
    apiMocks.updateDueDate.mockResolvedValue({ payroll_liability_center: center });
    render(<PayrollLiabilityCenter center={center} selectedCompanyId={7} loading={false} error={null} onPrepare={vi.fn()} onUpdated={vi.fn()} />);

    const input = screen.getByLabelText('Due date for United States Treasury 2026-08-31');
    fireEvent.change(input, { target: { value: '2026-09-20' } });
    await user.type(await screen.findByLabelText('Reason (optional)'), 'Synthetic review');
    await user.click(screen.getAllByRole('button', { name: 'Save' }).find(button => !(button as HTMLButtonElement).disabled)!);
    expect(apiMocks.updateDueDate).toHaveBeenCalledWith({
      pay_period_id: 18,
      authority: 'United States Treasury',
      due_date: '2026-09-20',
      reason: 'Synthetic review',
      estimate_shown_on: '2026-09-18',
    });
  });
});
