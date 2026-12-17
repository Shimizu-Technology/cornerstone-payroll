// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { PayrollSourceFreshness } from '@/types';
import { PAYROLL_SOURCE_FRESHNESS_EVENT } from '@/lib/payroll-source-freshness-event';
import { PayRunSourceFreshness } from './PayRunSourceFreshness';

const apiMocks = vi.hoisted(() => ({
  sourceFreshness: vi.fn(),
  recordLateCorrection: vi.fn(),
  linkLateCorrectionPayroll: vi.fn(),
}));

vi.mock('@/services/api', () => ({
  payPeriodsApi: {
    sourceFreshness: apiMocks.sourceFreshness,
    recordLateCorrection: apiMocks.recordLateCorrection,
    linkLateCorrectionPayroll: apiMocks.linkLateCorrectionPayroll,
  },
}));

const approved = { id: 41, company_id: 7, status: 'approved' as const, updated_at: '2026-11-18T00:00:00Z' };
const committed = { ...approved, status: 'committed' as const };

const nextRegular = {
  id: 52, paying_path: 'next_regular_payroll' as const, start_date: '2026-11-18', end_date: '2026-12-01', pay_date: '2026-12-04',
  status: 'draft', committed: false, voided: false,
};

const staleBeforeCommit: PayrollSourceFreshness = {
  applies: true,
  state: 'stale',
  code: 'payroll_source_changed',
  message: 'Time changed after Cornerstone approval. Recalculate payroll and approve it again, or record an approved late-correction plan that pays the change through one later payroll.',
  stage: 'staff_approval',
  stage_label: 'Cornerstone approval',
  commit_allowed: false,
  release_allowed: false,
  disposition_allowed: true,
  expected_source_digest: 'a'.repeat(64),
  today: '2026-11-18',
  latest_deliver_by: '2026-12-04',
  paying_paths: [
    { key: 'next_regular_payroll', label: 'Next regular payroll' },
    { key: 'corrective_paycheck', label: 'Corrective paycheck' },
  ],
  eligible_target_pay_periods: [nextRegular],
  changes: [
    { key: 'shift:9', kind: 'shift', label: 'Clock times', change: 'added', employee_id: 3, employee_name: 'Kai Native', work_date: '2026-11-12' },
  ],
  dispositions: [],
  accepted_corrections_awaiting_delivery: [],
  awaiting_delivery_count: 0,
};

const plan = {
  id: 5, paying_path: 'next_regular_payroll' as const, paying_path_label: 'Next regular payroll', deliver_by: '2026-12-04',
  reason: 'Pay the late Thursday shift', approved_by_name: 'Avery Admin', approved_at: '2026-11-18T01:00:00Z',
  target_pay_period_id: null, target_pay_period: null, delivered: false, overdue: false, superseded: false, changes: [],
};

const awaitingRow = {
  source: 'native_late_correction' as const, id: 5, disposition_id: 5, label: 'Late time correction', paying_path: 'next_regular_payroll' as const,
  paying_path_label: 'Next regular payroll', deliver_by: '2026-12-04', overdue: false, target_pay_period: null, change_count: 1,
  employee_names: ['Kai Native'],
};

const coveredAfterPlan: PayrollSourceFreshness = {
  ...staleBeforeCommit,
  state: 'covered',
  code: null,
  message: 'Every time change since Cornerstone approval has an approved late-correction plan.',
  commit_allowed: true,
  disposition_allowed: false,
  changes: [],
  dispositions: [plan],
  accepted_corrections_awaiting_delivery: [awaitingRow],
  awaiting_delivery_count: 1,
};

function renderPanel(props: Partial<Parameters<typeof PayRunSourceFreshness>[0]> = {}) {
  return render(<PayRunSourceFreshness payPeriod={approved} canApprovePlan placement="work" {...props} />);
}

function apiError(message: string, status: number, code?: string) {
  return Object.assign(new Error(message), { status, data: code ? { code, error: message } : { error: message } });
}

async function fillPlan(reason = 'Pay the late Thursday shift on the next payroll') {
  fireEvent.change(await screen.findByLabelText('Why this plan'), { target: { value: reason } });
}

describe('PayRunSourceFreshness', () => {
  beforeEach(() => {
    apiMocks.sourceFreshness.mockReset();
    apiMocks.recordLateCorrection.mockReset();
    apiMocks.linkLateCorrectionPayroll.mockReset();
  });
  afterEach(cleanup);

  it('renders nothing for a client without native time or corrections awaiting delivery', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: { applies: false, state: 'not_applicable', accepted_corrections_awaiting_delivery: [], awaiting_delivery_count: 0 } });
    const { container } = renderPanel();

    await waitFor(() => expect(apiMocks.sourceFreshness).toHaveBeenCalledWith(41, 7));
    await waitFor(() => expect(container.innerHTML).toBe(''));
  });

  it('shows that it is checking time changes while loading', async () => {
    let resolve: (value: unknown) => void = () => undefined;
    apiMocks.sourceFreshness.mockReturnValue(new Promise((done) => { resolve = done; }));
    renderPanel();

    expect(screen.getByRole('status').textContent).toContain('Checking time changes…');
    await act(async () => resolve({ source_freshness: staleBeforeCommit }));
    expect(await screen.findByText('Time changed after Cornerstone approval')).toBeTruthy();
  });

  it('offers a retry when the time check cannot load', async () => {
    apiMocks.sourceFreshness.mockRejectedValueOnce(new Error('Could not reach payroll.')).mockResolvedValueOnce({ source_freshness: staleBeforeCommit });
    renderPanel();

    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toContain('Could not reach payroll.');
    fireEvent.click(within(alert).getByRole('button', { name: 'Retry' }));

    expect(await screen.findByText('Time changed after Cornerstone approval')).toBeTruthy();
    expect(screen.queryByText('Could not reach payroll.')).toBeNull();
  });

  it('keeps the plan form and its entries when a reload fails', async () => {
    apiMocks.sourceFreshness.mockResolvedValueOnce({ source_freshness: staleBeforeCommit }).mockRejectedValueOnce(new Error('Network down.'));
    renderPanel();
    await fillPlan('Keep this explanation while offline');

    act(() => { window.dispatchEvent(new CustomEvent('payroll:source-freshness-changed')); });

    expect(await screen.findByText('Network down.')).toBeTruthy();
    expect((screen.getByLabelText('Why this plan') as HTMLTextAreaElement).value).toBe('Keep this explanation while offline');
    expect(screen.getByRole('button', { name: 'Retry' }).className).toContain('min-h-11');
  });

  it('keeps the list of time changes but offers no plan to an admin when one is unavailable', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: { ...staleBeforeCommit, disposition_allowed: false } });
    renderPanel();
    expect((await screen.findByRole('alert')).textContent).toMatch(/More payroll actions → Roll Back Approval.*Apply Payroll time.*recalculate/i);
    expect(screen.getByRole('list', { name: 'Time changes' })).toBeTruthy();
    expect(document.body.textContent).not.toMatch(/late-correction plan|one later payroll|Why this plan/i);
  });

  it('explains a stale approval in plain English with both recovery paths', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: staleBeforeCommit });
    renderPanel();

    const hold = await screen.findByRole('alert');
    expect(within(hold).getByText('Commit is on hold')).toBeTruthy();
    expect(within(hold).getByText(/Time changed after Cornerstone approval/)).toBeTruthy();
    expect(screen.getByRole('heading', { name: 'Time changed after Cornerstone approval' })).toBeTruthy();
    expect(screen.getByRole('list', { name: 'Time changes' }).textContent).toContain('Kai Native · Nov 12, 2026 · Clock times added');
    expect(screen.getByText(/unapprove this payroll, recalculate it with the new time, then approve it again/)).toBeTruthy();
    expect(screen.getByText('Or pay it through one later payroll')).toBeTruthy();
    expect(screen.getAllByRole('alert')).toHaveLength(1);
  });

  it('records a plan with the chosen paying payroll and moves focus to the result', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: staleBeforeCommit });
    apiMocks.recordLateCorrection.mockResolvedValue({ disposition_id: 5, source_freshness: coveredAfterPlan });
    const onChanged = vi.fn();
    renderPanel({ onChanged });

    const payroll = await screen.findByLabelText('Paying payroll');
    expect(within(payroll).getAllByRole('option').map((option) => option.textContent)).toEqual([
      'Select paying payroll later', 'Nov 18 - Dec 1, 2026 payroll · pays Dec 4, 2026',
    ]);
    fireEvent.change(payroll, { target: { value: '52' } });
    expect(screen.getByText(/Paid when Nov 18 - Dec 1, 2026 payroll · pays Dec 4, 2026 is committed/)).toBeTruthy();
    const date = screen.getByLabelText('Pay the change by');
    expect(date.getAttribute('min')).toBe('2026-11-18');
    expect(date.getAttribute('max')).toBe('2026-12-04');
    await fillPlan();
    fireEvent.click(screen.getByRole('button', { name: 'Approve late-correction plan' }));

    await waitFor(() => expect(apiMocks.recordLateCorrection).toHaveBeenCalledWith(41, 7, {
      expected_source_digest: 'a'.repeat(64),
      paying_path: 'next_regular_payroll',
      deliver_by: '2026-12-04',
      reason: 'Pay the late Thursday shift on the next payroll',
      target_pay_period_id: 52,
    }));
    const status = await screen.findByText(/has an approved late-correction plan/);
    await waitFor(() => expect(status.closest('[tabindex="-1"]')).toBe(document.activeElement));
    expect(screen.getByText('Accepted corrections awaiting delivery (1)')).toBeTruthy();
    expect(onChanged).toHaveBeenCalled();
  });

  it('records a plan without a paying payroll and says honestly that none is chosen yet', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: { ...staleBeforeCommit, eligible_target_pay_periods: [] } });
    apiMocks.recordLateCorrection.mockResolvedValue({ disposition_id: 5, source_freshness: coveredAfterPlan });
    renderPanel();

    fireEvent.change(await screen.findByLabelText('How the change is paid'), { target: { value: 'corrective_paycheck' } });
    expect(screen.getByText('Issue the corrective paycheck for this payroll first, then link it here.')).toBeTruthy();
    await fillPlan();
    fireEvent.click(screen.getByRole('button', { name: 'Approve late-correction plan' }));

    await waitFor(() => expect(apiMocks.recordLateCorrection).toHaveBeenCalled());
    expect(apiMocks.recordLateCorrection.mock.calls[0][2]).not.toHaveProperty('target_pay_period_id');
    expect(apiMocks.recordLateCorrection.mock.calls[0][2]).toMatchObject({ paying_path: 'corrective_paycheck' });
    expect(await screen.findByText('No paying payroll is linked yet.')).toBeTruthy();
  });

  it('marks a missing reason on the field before sending', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: staleBeforeCommit });
    renderPanel();

    await fillPlan('short');
    fireEvent.click(screen.getByRole('button', { name: 'Approve late-correction plan' }));

    const reason = screen.getByLabelText('Why this plan');
    expect(await screen.findByText('Explain the plan in at least 10 characters.')).toBeTruthy();
    expect(reason.getAttribute('aria-invalid')).toBe('true');
    expect(document.getElementById(reason.getAttribute('aria-describedby') ?? '')?.textContent).toBe('Explain the plan in at least 10 characters.');
    expect(apiMocks.recordLateCorrection).not.toHaveBeenCalled();
  });

  it('refuses a pay-by date outside today through the next regular payday', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: staleBeforeCommit });
    renderPanel();

    await fillPlan();
    fireEvent.change(screen.getByLabelText('Pay the change by'), { target: { value: '2026-12-31' } });
    fireEvent.click(screen.getByRole('button', { name: 'Approve late-correction plan' }));

    expect(await screen.findByText('Choose a date from today through Dec 4, 2026.')).toBeTruthy();
    expect(screen.getByLabelText('Pay the change by').getAttribute('aria-invalid')).toBe('true');
    expect(apiMocks.recordLateCorrection).not.toHaveBeenCalled();
  });

  it('reloads the changes when time changed again during review', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: staleBeforeCommit });
    apiMocks.recordLateCorrection.mockRejectedValue(apiError('Time changed again while you were reviewing. Reload the changes and review them again.', 409, 'payroll_source_changed_again'));
    renderPanel();

    await fillPlan();
    fireEvent.click(screen.getByRole('button', { name: 'Approve late-correction plan' }));

    expect(await screen.findByText(/Time changed again while you were reviewing/)).toBeTruthy();
    await waitFor(() => expect(apiMocks.sourceFreshness).toHaveBeenCalledTimes(2));
  });

  it('shows a refused plan and keeps the entries', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: staleBeforeCommit });
    apiMocks.recordLateCorrection.mockRejectedValue(apiError('That payroll pays after the date you chose. Pick an earlier payroll or a later date.', 422));
    renderPanel();

    await fillPlan('Pay through the December payroll');
    fireEvent.click(screen.getByRole('button', { name: 'Approve late-correction plan' }));

    const refusal = await screen.findByText('That payroll pays after the date you chose. Pick an earlier payroll or a later date.');
    expect(refusal.getAttribute('role')).toBe('alert');
    expect((screen.getByLabelText('Why this plan') as HTMLTextAreaElement).value).toBe('Pay through the December payroll');
    expect(apiMocks.sourceFreshness).toHaveBeenCalledTimes(1);
  });

  it('falls back to a plain message for an unexpected failure', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: staleBeforeCommit });
    apiMocks.recordLateCorrection.mockRejectedValue('boom');
    renderPanel();

    await fillPlan();
    fireEvent.click(screen.getByRole('button', { name: 'Approve late-correction plan' }));

    expect(await screen.findByText('Could not record the late-correction plan. Your entries are still here.')).toBeTruthy();
  });

  it('sends one plan when the button is pressed twice in the same moment', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: staleBeforeCommit });
    let resolve: (value: unknown) => void = () => undefined;
    apiMocks.recordLateCorrection.mockReturnValue(new Promise((done) => { resolve = done; }));
    renderPanel();

    await fillPlan();
    const form = screen.getByRole('button', { name: 'Approve late-correction plan' }).closest('form') as HTMLFormElement;
    fireEvent.submit(form);
    fireEvent.submit(form);

    expect(apiMocks.recordLateCorrection).toHaveBeenCalledTimes(1);
    await act(async () => resolve({ disposition_id: 5, source_freshness: coveredAfterPlan }));
  });

  it('shows staff without approval authority that an admin must approve a plan', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: staleBeforeCommit });
    renderPanel({ canApprovePlan: false });

    expect(await screen.findByText(/An admin can instead approve a plan/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Approve late-correction plan' })).toBeNull();
  });

  it('holds payment release after commit without suggesting unapproval', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: {
      ...staleBeforeCommit,
      stage: 'commit',
      stage_label: 'commit',
      message: 'Time changed after this payroll was committed. Record an approved late-correction plan that pays the change through one later payroll before releasing payment.',
    } });
    render(<PayRunSourceFreshness payPeriod={committed} canApprovePlan placement="release" />);

    const hold = await screen.findByRole('alert');
    expect(within(hold).getByText('Payment release is on hold')).toBeTruthy();
    expect(within(hold).getByText(/before releasing payment/)).toBeTruthy();
    expect(screen.getByRole('heading', { name: 'Time changed after commit' })).toBeTruthy();
    expect(screen.getByText(/already committed, so its amounts stay as they are/)).toBeTruthy();
    expect(screen.getByText('Pay it through one later payroll')).toBeTruthy();
    expect(screen.queryByText(/unapprove/i)).toBeNull();
  });

  it('holds payment release for a payroll committed without a time record', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: {
      ...staleBeforeCommit, state: 'unsealed', code: 'payroll_source_unsealed', stage: 'commit', disposition_allowed: false, changes: [],
      message: 'This payroll was committed without a time record for its native hours. Review the native hours with an admin before releasing payment.',
    } });
    render(<PayRunSourceFreshness payPeriod={committed} canApprovePlan placement="release" />);

    const hold = await screen.findByRole('alert');
    expect(within(hold).getByText('Payment release is on hold')).toBeTruthy();
    expect(within(hold).getByText(/committed without a time record/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Approve late-correction plan' })).toBeNull();
  });

  it('waits for client approval while Cornerstone approval still matches the time', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: {
      ...staleBeforeCommit, state: 'awaiting_client_approval', code: null, disposition_allowed: false, changes: [],
      message: 'Waiting for client approval of this payroll.',
    } });
    renderPanel();

    const waiting = await screen.findByText('Waiting for client approval of this payroll.');
    expect(waiting.closest('[role="status"]')).toBeTruthy();
    expect(screen.queryByRole('alert')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Approve late-correction plan' })).toBeNull();
  });

  it('caps a long change list and lets the operator show every change', async () => {
    const changes = Array.from({ length: 8 }, (_, index) => ({
      key: `shift:${index}`, kind: 'shift' as const, label: 'Clock times', change: 'added' as const, employee_id: index,
      employee_name: `Worker With A Very Long Family Name Number ${index}`, work_date: '2026-11-12',
    }));
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: { ...staleBeforeCommit, changes } });
    renderPanel();

    const list = await screen.findByRole('list', { name: 'Time changes' });
    expect(within(list).getAllByRole('listitem')).toHaveLength(5);
    expect(within(list).getAllByRole('listitem')[0].className).toContain('break-words');
    const toggle = screen.getByRole('button', { name: 'Show all 8 changes' });
    expect(toggle.getAttribute('aria-expanded')).toBe('false');
    fireEvent.click(toggle);
    expect(within(list).getAllByRole('listitem')).toHaveLength(8);
    expect(screen.getByRole('button', { name: 'Show fewer changes' })).toBeTruthy();
  });

  it('shows accepted corrections awaiting delivery and links the paying payroll', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: { ...coveredAfterPlan, stage: 'commit', release_allowed: true } });
    apiMocks.linkLateCorrectionPayroll.mockResolvedValue({ delivery_id: 9, source_freshness: {
      ...coveredAfterPlan, stage: 'commit', release_allowed: true,
      accepted_corrections_awaiting_delivery: [{ ...awaitingRow, target_pay_period: nextRegular }],
    } });
    const onChanged = vi.fn();
    render(<PayRunSourceFreshness payPeriod={committed} canApprovePlan placement="release" onChanged={onChanged} />);

    expect(await screen.findByText('Accepted corrections awaiting delivery (1)')).toBeTruthy();
    expect(screen.getByText(/check that each one is included in the payroll that pays it/)).toBeTruthy();
    expect(screen.getByText('Late time correction · Kai Native · 1 change')).toBeTruthy();
    expect(screen.getByText('Next regular payroll, pay by Dec 4, 2026')).toBeTruthy();
    expect(screen.getByText('Approved by Avery Admin on Nov 18, 2026.')).toBeTruthy();
    expect(screen.getByText('No paying payroll is linked yet.')).toBeTruthy();
    expect(screen.getByText(/Payment can be released\./)).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Link payroll' }));
    expect(await screen.findByText('Choose the payroll that pays this change.')).toBeTruthy();
    fireEvent.change(screen.getByLabelText('Link the paying payroll'), { target: { value: '52' } });
    fireEvent.click(screen.getByRole('button', { name: 'Link payroll' }));

    await waitFor(() => expect(apiMocks.linkLateCorrectionPayroll).toHaveBeenCalledWith(41, 7, 5, 52));
    expect(await screen.findByText(/Paid when Nov 18 - Dec 1, 2026 payroll · pays Dec 4, 2026 is committed/)).toBeTruthy();
    expect(screen.queryByText(/No later regular payroll exists yet/)).toBeNull();
    expect(onChanged).toHaveBeenCalled();
  });

  it('lets an admin link another payroll when the linked payroll was committed and then voided', async () => {
    const voidedTarget = { ...nextRegular, status: 'committed', committed: true, voided: true };
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: {
      ...coveredAfterPlan, stage: 'commit', release_allowed: true,
      eligible_target_pay_periods: [{ ...nextRegular, id: 53 }],
      accepted_corrections_awaiting_delivery: [{ ...awaitingRow, target_pay_period: voidedTarget }],
    } });
    render(<PayRunSourceFreshness payPeriod={committed} canApprovePlan placement="release" />);

    expect(await screen.findByLabelText('Link a different paying payroll')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Link payroll' })).toBeTruthy();
  });

  it('does not offer to link another payroll once a real committed payroll pays the correction', async () => {
    const paidTarget = { ...nextRegular, status: 'committed', committed: true, voided: false };
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: {
      ...coveredAfterPlan, stage: 'commit', release_allowed: true,
      eligible_target_pay_periods: [{ ...nextRegular, id: 53 }],
      accepted_corrections_awaiting_delivery: [{ ...awaitingRow, target_pay_period: paidTarget }],
    } });
    render(<PayRunSourceFreshness payPeriod={committed} canApprovePlan placement="release" />);

    expect(await screen.findByText('Accepted corrections awaiting delivery (1)')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Link payroll' })).toBeNull();
  });

  it('forgets a chosen payroll that disappears from the refreshed target list', async () => {
    const stillThere = { ...nextRegular, id: 53, start_date: '2026-12-02', end_date: '2026-12-15', pay_date: '2026-12-04' };
    apiMocks.sourceFreshness.mockResolvedValueOnce({ source_freshness: {
      ...coveredAfterPlan, stage: 'commit', release_allowed: true, eligible_target_pay_periods: [nextRegular, stillThere],
    } });
    render(<PayRunSourceFreshness payPeriod={committed} canApprovePlan placement="release" />);

    fireEvent.change(await screen.findByLabelText('Link the paying payroll'), { target: { value: '52' } });
    expect((screen.getByLabelText('Link the paying payroll') as HTMLSelectElement).value).toBe('52');

    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: {
      ...coveredAfterPlan, stage: 'commit', release_allowed: true, eligible_target_pay_periods: [stillThere],
    } });
    act(() => { window.dispatchEvent(new CustomEvent(PAYROLL_SOURCE_FRESHNESS_EVENT)); });

    await waitFor(() => {
      const options = Array.from((screen.getByLabelText('Link the paying payroll') as HTMLSelectElement).options).map((option) => option.value);
      expect(options).toEqual(['', '53']);
    });
    fireEvent.click(screen.getByRole('button', { name: 'Link payroll' }));
    expect(await screen.findByText('Choose the payroll that pays this change.')).toBeTruthy();
    expect(apiMocks.linkLateCorrectionPayroll).not.toHaveBeenCalled();
  });

  it('flags an overdue correction clearly', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: {
      ...coveredAfterPlan, today: '2026-12-07', eligible_target_pay_periods: [],
      accepted_corrections_awaiting_delivery: [{ ...awaitingRow, overdue: true }],
    } });
    renderPanel({ canApprovePlan: false });

    expect(await screen.findByText('Overdue')).toBeTruthy();
    expect(screen.getByText(/One correction is past its pay-by date\./)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Link payroll' })).toBeNull();
  });

  it('lists a connected correction awaiting delivery even without native time', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: {
      applies: false, state: 'not_applicable', awaiting_delivery_count: 2,
      accepted_corrections_awaiting_delivery: [
        { source: 'connected_time_tracking', id: 3, label: 'Connected time correction', status: 'pending', employee_names: ['Mia Connected'] },
        { source: 'connected_time_tracking', id: 4, label: 'Connected time correction', status: 'error', employee_names: ['Ari Connected'] },
      ],
    } });
    render(<PayRunSourceFreshness payPeriod={committed} canApprovePlan placement="release" />);

    expect(await screen.findByText('Accepted corrections awaiting delivery (2)')).toBeTruthy();
    expect(screen.getByText('Connected time correction · Mia Connected')).toBeTruthy();
    expect(screen.getByText('Not yet confirmed by time tracking.')).toBeTruthy();
    expect(screen.getByText(/Time tracking has not confirmed it/)).toBeTruthy();
    expect(screen.queryByText(/source delivery/)).toBeNull();
    expect(screen.queryByText(/Payment release is on hold/)).toBeNull();
  });

  it('summarizes a paid plan', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: {
      ...coveredAfterPlan, state: 'fresh', message: 'No time changed since commit.', stage: 'commit', release_allowed: true,
      dispositions: [{ ...plan, delivered: true, target_pay_period: { ...nextRegular, status: 'committed', committed: true } }],
      accepted_corrections_awaiting_delivery: [], awaiting_delivery_count: 0,
    } });
    render(<PayRunSourceFreshness payPeriod={committed} canApprovePlan placement="release" />);

    expect(await screen.findByText('Paid late-correction plans (1)')).toBeTruthy();
    expect(screen.getByText(/approved by Avery Admin on Nov 18, 2026 · Paid by Nov 18 - Dec 1, 2026 payroll/)).toBeTruthy();
  });

  it('stays out of the release tab before the payroll is committed', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: staleBeforeCommit });
    const { container } = render(<PayRunSourceFreshness payPeriod={approved} canApprovePlan placement="release" />);

    expect(container.innerHTML).toBe('');
    expect(apiMocks.sourceFreshness).not.toHaveBeenCalled();
  });

  it('reloads when the page bumps its refresh key or a commit or release is refused', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: coveredAfterPlan });
    const { rerender } = renderPanel({ refreshKey: 0 });
    await waitFor(() => expect(apiMocks.sourceFreshness).toHaveBeenCalledTimes(1));

    rerender(<PayRunSourceFreshness payPeriod={approved} canApprovePlan placement="work" refreshKey={1} />);
    await waitFor(() => expect(apiMocks.sourceFreshness).toHaveBeenCalledTimes(2));

    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: staleBeforeCommit });
    act(() => { window.dispatchEvent(new CustomEvent('payroll:source-freshness-changed')); });
    expect(await screen.findByText('Commit is on hold')).toBeTruthy();
  });

  it('puts commit on hold when the payable revision changed', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: {
      ...staleBeforeCommit, code: 'payroll_revision_changed', disposition_allowed: false, changes: [],
      message: 'Payroll changed after Cornerstone approval. Recalculate payroll and approve it again.',
    } });
    renderPanel();

    const hold = await screen.findByRole('alert');
    expect(within(hold).getByText('Commit is on hold')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Approve late-correction plan' })).toBeNull();
  });
});
