// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { PayrollSourceFreshness } from '@/types';
import { PayRunSourceFreshness } from './PayRunSourceFreshness';

const apiMocks = vi.hoisted(() => ({
  sourceFreshness: vi.fn(),
  recordLateCorrection: vi.fn(),
}));

vi.mock('@/services/api', () => ({
  payPeriodsApi: {
    sourceFreshness: apiMocks.sourceFreshness,
    recordLateCorrection: apiMocks.recordLateCorrection,
  },
}));

const approved = { id: 41, company_id: 7, status: 'approved' as const, updated_at: '2026-11-18T00:00:00Z' };
const committed = { ...approved, status: 'committed' as const };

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
  latest_deliver_by: '2026-12-04',
  paying_paths: [
    { key: 'next_regular_payroll', label: 'Next regular payroll' },
    { key: 'corrective_paycheck', label: 'Corrective paycheck' },
  ],
  changes: [
    { key: 'shift:9', kind: 'shift', label: 'Clock times', change: 'added', employee_id: 3, employee_name: 'Kai Native', work_date: '2026-11-12' },
  ],
  dispositions: [],
  accepted_corrections_awaiting_delivery: [],
  awaiting_delivery_count: 0,
};

const coveredAfterPlan: PayrollSourceFreshness = {
  ...staleBeforeCommit,
  state: 'covered',
  code: null,
  message: 'Every time change since Cornerstone approval has an approved late-correction plan.',
  commit_allowed: true,
  disposition_allowed: false,
  changes: [],
  accepted_corrections_awaiting_delivery: [
    { source: 'native_late_correction', id: 5, label: 'Late time correction', paying_path_label: 'Next regular payroll', deliver_by: '2026-12-04', change_count: 1, employee_names: ['Kai Native'] },
  ],
  awaiting_delivery_count: 1,
};

function renderPanel(props: Partial<Parameters<typeof PayRunSourceFreshness>[0]> = {}) {
  return render(<PayRunSourceFreshness payPeriod={approved} canApprovePlan placement="work" {...props} />);
}

describe('PayRunSourceFreshness', () => {
  beforeEach(() => {
    apiMocks.sourceFreshness.mockReset();
    apiMocks.recordLateCorrection.mockReset();
  });
  afterEach(cleanup);

  it('renders nothing for a client without native time', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: { applies: false, state: 'not_applicable' } });
    const { container } = renderPanel();

    await waitFor(() => expect(apiMocks.sourceFreshness).toHaveBeenCalledWith(41, 7));
    expect(container.innerHTML).toBe('');
  });

  it('explains a stale approval in plain English with both recovery paths', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: staleBeforeCommit });
    renderPanel();

    const alert = await screen.findByRole('alert');
    expect(within(alert).getByText('Time changed after Cornerstone approval')).toBeTruthy();
    expect(within(alert).getByRole('list', { name: 'Time changes' }).textContent).toContain('Kai Native · Nov 12, 2026 · Clock times added');
    expect(within(alert).getByText(/unapprove this payroll, recalculate it with the new time, then approve it again/)).toBeTruthy();
    expect(within(alert).getByText('Or pay it through one later payroll')).toBeTruthy();
  });

  it('records an approved late-correction plan for the exact reviewed evidence', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: staleBeforeCommit });
    apiMocks.recordLateCorrection.mockResolvedValue({ disposition_id: 5, source_freshness: coveredAfterPlan });
    const onChanged = vi.fn();
    renderPanel({ onChanged });

    const path = await screen.findByLabelText('Which payroll pays the change');
    expect(path.tagName).toBe('SELECT');
    fireEvent.change(path, { target: { value: 'corrective_paycheck' } });
    const date = screen.getByLabelText('Pay the change by');
    expect(date.getAttribute('max')).toBe('2026-12-04');
    expect(screen.getByText('Latest timely date: Dec 4, 2026')).toBeTruthy();
    fireEvent.change(screen.getByLabelText('Why this plan'), { target: { value: 'Pay the late Thursday shift on a corrective check' } });
    const submit = screen.getByRole('button', { name: 'Approve late-correction plan' });
    expect(submit.className).toContain('min-h-11');
    fireEvent.click(submit);

    await waitFor(() => expect(apiMocks.recordLateCorrection).toHaveBeenCalledWith(41, 7, {
      expected_source_digest: 'a'.repeat(64),
      paying_path: 'corrective_paycheck',
      deliver_by: '2026-12-04',
      reason: 'Pay the late Thursday shift on a corrective check',
    }));
    expect(await screen.findByText(/has an approved late-correction plan/)).toBeTruthy();
    expect(screen.getByText('Accepted corrections awaiting delivery (1)')).toBeTruthy();
    expect(onChanged).toHaveBeenCalled();
  });

  it('asks for a reason before sending a plan', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: staleBeforeCommit });
    renderPanel();

    fireEvent.change(await screen.findByLabelText('Why this plan'), { target: { value: 'short' } });
    fireEvent.click(screen.getByRole('button', { name: 'Approve late-correction plan' }));

    expect(await screen.findByText('Explain the plan in at least 10 characters.')).toBeTruthy();
    expect(apiMocks.recordLateCorrection).not.toHaveBeenCalled();
  });

  it('reloads the changes when time changed again during review', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: staleBeforeCommit });
    apiMocks.recordLateCorrection.mockRejectedValue(Object.assign(
      new Error('Time changed again while you were reviewing. Reload the changes and review them again.'),
      { data: { code: 'payroll_source_changed_again' } }
    ));
    renderPanel();

    fireEvent.change(await screen.findByLabelText('Why this plan'), { target: { value: 'Pay the late shift on the next payroll' } });
    fireEvent.click(screen.getByRole('button', { name: 'Approve late-correction plan' }));

    expect(await screen.findByText(/Time changed again while you were reviewing/)).toBeTruthy();
    await waitFor(() => expect(apiMocks.sourceFreshness).toHaveBeenCalledTimes(2));
  });

  it('shows staff without approval authority that an admin must approve a plan', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: staleBeforeCommit });
    renderPanel({ canApprovePlan: false });

    expect(await screen.findByText(/An admin can instead approve a plan/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Approve late-correction plan' })).toBeNull();
  });

  it('holds payment release after commit until the change is planned', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: {
      ...staleBeforeCommit,
      stage: 'commit',
      stage_label: 'commit',
      message: 'Time changed after this payroll was committed. Record an approved late-correction plan that pays the change through one later payroll before releasing payment.',
    } });
    render(<PayRunSourceFreshness payPeriod={committed} canApprovePlan placement="release" />);

    const alert = await screen.findByRole('alert');
    expect(within(alert).getByText('Time changed after commit')).toBeTruthy();
    expect(within(alert).getByText(/before releasing payment/)).toBeTruthy();
    expect(within(alert).queryByText(/unapprove this payroll/)).toBeNull();
  });

  it('shows accepted corrections awaiting delivery before payment release', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: { ...coveredAfterPlan, stage: 'commit', release_allowed: true } });
    render(<PayRunSourceFreshness payPeriod={committed} canApprovePlan placement="release" />);

    expect(await screen.findByText('Accepted corrections awaiting delivery (1)')).toBeTruthy();
    expect(screen.getByText(/These corrections are approved but not paid yet. Check them before you release payment./)).toBeTruthy();
    expect(screen.getByText('Late time correction · Kai Native · Next regular payroll by Dec 4, 2026')).toBeTruthy();
    expect(screen.getByText(/Payment can be released\./)).toBeTruthy();
  });

  it('stays out of the release tab before the payroll is committed', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: staleBeforeCommit });
    const { container } = render(<PayRunSourceFreshness payPeriod={approved} canApprovePlan placement="release" />);

    await waitFor(() => expect(apiMocks.sourceFreshness).toHaveBeenCalled());
    expect(container.innerHTML).toBe('');
  });

  it('puts commit on hold when the payable revision changed', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: {
      ...staleBeforeCommit, code: 'payroll_revision_changed', disposition_allowed: false, changes: [],
      message: 'Payroll changed after Cornerstone approval. Recalculate payroll and approve it again.',
    } });
    renderPanel();

    const alert = await screen.findByRole('alert');
    expect(within(alert).getByText('Commit is on hold')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Approve late-correction plan' })).toBeNull();
  });
});
