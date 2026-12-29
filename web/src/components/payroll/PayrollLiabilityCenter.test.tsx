// @vitest-environment jsdom

import { readFileSync } from 'node:fs';
import path from 'node:path';
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import type { PayrollLiabilityCenter as PayrollLiabilityCenterData } from '@/types';
import { getRemittanceEstimates, type RemittanceEstimates } from '@/services/remittance-estimates';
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

  it('keeps working when an older API omits remittance_estimates_enabled and silences legacy 404', async () => {
    const legacyCenter: PayrollLiabilityCenterData = { ...center, remittance_estimates_enabled: undefined };
    vi.mocked(getRemittanceEstimates).mockResolvedValueOnce(fixture.remittance_estimates as RemittanceEstimates);
    const { rerender } = render(<PayrollLiabilityCenter center={legacyCenter} selectedCompanyId={7} loading={false} error={null} onPrepare={vi.fn()} onUpdated={vi.fn()} />);
    expect(await screen.findByText('Due-date estimates')).toBeTruthy();

    vi.mocked(getRemittanceEstimates).mockRejectedValueOnce(new ApiError('Not found', 404));
    rerender(<PayrollLiabilityCenter center={{ ...legacyCenter }} selectedCompanyId={7} loading={false} error={null} onPrepare={vi.fn()} onUpdated={vi.fn()} />);
    await waitFor(() => expect(getRemittanceEstimates).toHaveBeenCalledTimes(2));
    expect(screen.queryByText('Due-date estimates')).toBeNull();
    expect(screen.queryByText('Due-date estimates could not be loaded.')).toBeNull();
  });

  it('shows an initial error and retries without affecting the Center', async () => {
    const enabledCenter = { ...center, remittance_estimates_enabled: true };
    vi.mocked(getRemittanceEstimates)
      .mockRejectedValueOnce(new Error('Synthetic failure'))
      .mockResolvedValueOnce(fixture.remittance_estimates as RemittanceEstimates);
    render(<PayrollLiabilityCenter center={enabledCenter} selectedCompanyId={7} loading={false} error={null} onPrepare={vi.fn()} onUpdated={vi.fn()} />);
    expect((await screen.findByText('Due-date estimates could not be loaded.')).closest('details')?.open).toBe(true);
    expect(screen.getByText('United States Treasury')).toBeTruthy();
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
    expect(screen.getByText('Employee Social Security · $62.00')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Prepare $124.00' }));
    expect(onPrepare).toHaveBeenCalledWith([center.obligations[1]]);
  });

  it.each([false, true])('offers receipt recording only when permitted (withdraw-only %s)', async (withdrawOnly) => {
    const obligation = center.obligations[1];
    const onPrepare = vi.fn();
    recordingMocks.get.mockResolvedValue({ withdraw_only: withdrawOnly, next_page: null,
      periods: [{ id: obligation.pay_period_id }], reservations: [], settlements: [] });
    render(<PayrollLiabilityCenter center={{ ...center, remittance_recording_enabled: true }} selectedCompanyId={7} loading={false} error={null} onPrepare={onPrepare} onUpdated={vi.fn()} />);

    if (withdrawOnly) {
      await waitFor(() => expect(recordingMocks.get).toHaveBeenCalled());
      expect(screen.queryByRole('button', { name: 'Already paid? Record it' })).toBeNull();
      return;
    }
    const rowActions = screen.getByRole('button', { name: 'Prepare $124.00' }).parentElement!;
    await userEvent.click(await within(rowActions).findByRole('button', { name: 'Already paid? Record it' }));
    expect(await screen.findByRole('dialog', { name: 'Record payment' })).toBeTruthy();
    expect((screen.getByLabelText('Recipient') as HTMLSelectElement).value).toBe(obligation.authority);
    expect(screen.getByLabelText('Payment date', { exact: true })).toBeTruthy();
    expect(screen.getByLabelText('Confirmation number')).toBeTruthy();
    expect(onPrepare).not.toHaveBeenCalled();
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
