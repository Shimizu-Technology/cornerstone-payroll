// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { PayrollSourceFreshness, PayrollTimeConfirmationWorker } from '@/types';
import { PayRunSourceFreshness } from './PayRunSourceFreshness';

// W-F hold rule states on the pay run page (design section 4). Fictional data.

const apiMocks = vi.hoisted(() => ({
  sourceFreshness: vi.fn(),
  recordLateCorrection: vi.fn(),
  linkLateCorrectionPayroll: vi.fn(),
  confirmPayrollTime: vi.fn(),
}));
const stepUpPost = vi.hoisted(() => vi.fn());

vi.mock('@/services/api', () => ({ payPeriodsApi: apiMocks }));
vi.mock('@/lib/useStepUpPost', () => ({ useStepUpPost: () => stepUpPost }));

const committed = { id: 41, company_id: 7, status: 'committed' as const, updated_at: '2026-11-18T00:00:00Z' };

const UNCONFIRMED_MESSAGE = "Time clock hours were recorded for dates this payroll covers, but they weren't part of it when it was committed. "
  + 'An Organization Admin needs to check whether those hours were already paid before payment is released.';
const MISSING_SEAL_MESSAGE = "This payroll was paid from time clock hours, but its saved time record is missing. Contact support with this pay run's pay date. Admins can't clear this one.";

const base: PayrollSourceFreshness = {
  applies: true,
  state: 'unsealed',
  stage: 'commit',
  stage_label: 'commit',
  commit_allowed: false,
  release_allowed: false,
  disposition_allowed: false,
  confirm_allowed: false,
  original_payday_passed: false,
  expected_source_digest: 'b'.repeat(64),
  today: '2026-11-20',
  latest_deliver_by: '2026-12-04',
  paying_paths: [{ key: 'next_regular_payroll', label: 'Next regular payroll' }],
  eligible_target_pay_periods: [],
  changes: [],
  dispositions: [],
  confirmation_workers: [],
  confirmation: null,
  accepted_corrections_awaiting_delivery: [],
  awaiting_delivery_count: 0,
};

const workers: PayrollTimeConfirmationWorker[] = [
  {
    employee_id: 3, employee_name: 'Quill Moonfield', work_dates: ['2026-11-10', '2026-11-11'], clocked_hours: '15.5',
    shift_statuses: { needs_review: 1, approved: 1 }, on_this_payroll: true, paid_hours: '40.0', entry_count: 4,
  },
  {
    employee_id: 8, employee_name: 'Zephyr Ashgrove', work_dates: ['2026-11-12'], clocked_hours: '6.0',
    shift_statuses: { pending: 1 }, on_this_payroll: false, paid_hours: '0.0', entry_count: 2,
  },
];

const unconfirmed: PayrollSourceFreshness = {
  ...base, code: 'payroll_source_unconfirmed', message: UNCONFIRMED_MESSAGE, confirm_allowed: true, confirmation_workers: workers,
};
const missingSeal: PayrollSourceFreshness = { ...base, code: 'payroll_source_missing_seal', message: MISSING_SEAL_MESSAGE };
const confirmation = {
  confirmed_at: '2026-11-20T02:00:00Z', confirmed_by_name: 'Orla Admin', reason: 'Checked the paper timesheets for both workers.',
  worker_decisions: [],
};
const confirmed: PayrollSourceFreshness = {
  ...base, state: 'confirmed', code: null, stage: 'release_confirmation', stage_label: 'time confirmation', release_allowed: true,
  message: "Time for this payroll was confirmed and hasn't changed since.", confirmation,
};
const owedAfterConfirm: PayrollSourceFreshness = {
  ...base, state: 'stale', code: 'payroll_source_changed', stage: 'release_confirmation', stage_label: 'time confirmation',
  disposition_allowed: true, message: 'Time changed after this payroll was committed.', confirmation,
  changes: [{ key: 'shift:9', kind: 'shift', label: 'Clock times', change: 'added', employee_id: 8, employee_name: 'Zephyr Ashgrove', work_date: '2026-11-12' }],
};
// Today's unsealed hold, unchanged with the rule off.
const offUnsealed: PayrollSourceFreshness = {
  ...base, code: 'payroll_source_unsealed',
  message: 'This payroll was committed without a time record for its native hours. Review the native hours with an admin before releasing payment.',
};

function renderPanel(props: Partial<Parameters<typeof PayRunSourceFreshness>[0]> = {}) {
  return render(<PayRunSourceFreshness payPeriod={committed} canApprovePlan placement="release" {...props} />);
}

function text(element: HTMLElement): string {
  return (element.textContent ?? '').replace(/\s+/g, ' ');
}

function apiError(message: string, status: number, code?: string) {
  return Object.assign(new Error(message), { status, data: code ? { code, error: message } : { error: message } });
}

async function openDialog() {
  fireEvent.click(await screen.findByRole('button', { name: 'Review time for this payroll' }));
  return screen.findByRole('dialog', { name: 'Were these hours already paid?' });
}

function answer(dialog: HTMLElement, worker: string, choice: 'Already paid in this payroll' | 'Still owed') {
  fireEvent.click(within(within(dialog).getByRole('radiogroup', { name: worker })).getByRole('radio', { name: choice }));
}

beforeEach(() => {
  Object.values(apiMocks).forEach((mock) => mock.mockReset());
  stepUpPost.mockReset();
});
afterEach(cleanup);

describe('PayRunSourceFreshness with the hold rule', () => {
  it('shows the unconfirmed hold and the review action to an Organization Admin', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: unconfirmed });
    renderPanel({ canConfirmTime: true });

    const alert = await screen.findByRole('alert');
    expect(text(alert)).toContain('Printing is paused for this payroll');
    expect(text(alert)).toContain('Someone needs to check whether those hours were already paid. Nothing is wrong with the checks themselves, and no amounts have changed.');
    expect(text(alert)).toContain('Review the hours and mark each worker as already paid or still owed. It takes your second sign-in step.');
    expect(within(alert).getByRole('button', { name: 'Review time for this payroll' })).toBeTruthy();
  });

  it('tells other staff who can clear the hold, with no action', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: unconfirmed });
    renderPanel({ canConfirmTime: false });

    const alert = await screen.findByRole('alert');
    expect(text(alert)).toContain("Ask an Organization Admin to open this pay run and choose Review time for this payroll. Don't write replacement checks by hand: the hours could be paid twice.");
    expect(within(alert).queryByRole('button')).toBeNull();
  });

  it('shows the missing record hold with no way to clear it in the app', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: missingSeal });
    renderPanel({ canConfirmTime: true });

    const alert = await screen.findByRole('alert');
    expect(text(alert)).toContain('Printing is paused for this payroll');
    expect(text(alert)).toContain("Contact support with this pay run's pay date. Admins can't clear this one.");
    expect(within(alert).queryByRole('button')).toBeNull();
  });

  it('keeps the unsealed hold exactly as today when the rule is off', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: offUnsealed });
    renderPanel({ canConfirmTime: true });

    const alert = await screen.findByRole('alert');
    expect(text(alert)).toContain('Payment release is on hold');
    expect(text(alert)).toContain(offUnsealed.message as string);
    expect(screen.queryByText('Printing is paused for this payroll')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Review time for this payroll' })).toBeNull();
  });

  it('shows who confirmed the time, when, and why', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: confirmed });
    renderPanel({ canConfirmTime: true });

    expect(await screen.findByText(/Time confirmed by Orla Admin on Nov 20, 2026\. Reason: Checked the paper timesheets/)).toBeTruthy();
    expect(text(screen.getByRole('status'))).toContain("Time for this payroll was confirmed and hasn't changed since. Payment can be released.");
  });

  it('uses the time-changed words for a confirmed run that changed again', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: owedAfterConfirm });
    renderPanel({ canConfirmTime: true });

    const alert = await screen.findByRole('alert');
    expect(text(alert)).toContain('Someone changed time after this payroll was committed. The amounts on these checks stay the same. The change has to be assigned to a later payroll before these checks can be printed.');
    expect(screen.getByRole('button', { name: 'Approve late-correction plan' })).toBeTruthy();
  });

  it('says the time is already late only when the server allows a later date', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: { ...owedAfterConfirm, original_payday_passed: true } });
    renderPanel({ canConfirmTime: true });
    expect(await screen.findByText('This time is already late. Choose the earliest payroll you can.')).toBeTruthy();
    cleanup();

    // With the rule off the latest date is the payday that passed: no new words.
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: {
      ...owedAfterConfirm, stage: 'commit', original_payday_passed: true, latest_deliver_by: '2026-11-13',
    } });
    renderPanel({ canConfirmTime: true });
    await screen.findByRole('button', { name: 'Approve late-correction plan' });
    expect(screen.queryByText('This time is already late. Choose the earliest payroll you can.')).toBeNull();
  });
});

describe('Confirm time dialog', () => {
  it('lists each worker with dates, hours, review status and what this payroll paid', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: unconfirmed });
    renderPanel({ canConfirmTime: true });
    const dialog = await openDialog();

    expect(text(dialog)).toContain('Quill Moonfield');
    expect(text(dialog)).toContain('Clocked: 15.5 hours');
    expect(text(dialog)).toContain('Review status: Needs review, Approved');
    expect(text(dialog)).toContain('This payroll paid: 40 hours');
    expect(text(dialog)).toContain('Zephyr Ashgrove');
    expect(text(dialog)).toContain('Review status: Pending');
    expect(text(dialog)).toContain('This payroll paid: Not on this payroll');
  });

  it('asks for every worker and a reason before sending', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: unconfirmed });
    renderPanel({ canConfirmTime: true });
    const dialog = await openDialog();

    answer(dialog, 'Quill Moonfield', 'Already paid in this payroll');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm time' }));

    expect(within(dialog).getByText('Choose an answer for 1 more worker.')).toBeTruthy();
    expect(within(dialog).getByText('Explain your answer in at least 10 characters.')).toBeTruthy();
    expect(apiMocks.confirmPayrollTime).not.toHaveBeenCalled();
  });

  it('sends the decisions and shows that printing can resume', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: unconfirmed });
    apiMocks.confirmPayrollTime.mockResolvedValue({ confirmation_id: 1, replayed: false, source_freshness: confirmed });
    const onChanged = vi.fn();
    renderPanel({ canConfirmTime: true, onChanged });
    const dialog = await openDialog();

    answer(dialog, 'Quill Moonfield', 'Already paid in this payroll');
    answer(dialog, 'Zephyr Ashgrove', 'Already paid in this payroll');
    fireEvent.change(within(dialog).getByLabelText("Why you're sure"), { target: { value: 'Checked the paper timesheets for both workers.' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm time' }));

    await waitFor(() => expect(apiMocks.confirmPayrollTime).toHaveBeenCalledTimes(1));
    const [id, body, post] = apiMocks.confirmPayrollTime.mock.calls[0];
    expect(id).toBe(41);
    expect(post).toBe(stepUpPost);
    expect(body).toMatchObject({
      expected_source_digest: 'b'.repeat(64),
      decisions: [{ employee_id: 3, decision: 'already_paid' }, { employee_id: 8, decision: 'already_paid' }],
      reason: 'Checked the paper timesheets for both workers.',
    });
    expect(body.idempotency_key).toMatch(/^[A-Za-z0-9_:-]{8,128}$/);
    expect(await screen.findByText('Time confirmed. You can print these checks.')).toBeTruthy();
    expect(onChanged).toHaveBeenCalled();
  });

  it('says what comes next when some hours are still owed', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: unconfirmed });
    apiMocks.confirmPayrollTime.mockResolvedValue({ confirmation_id: 1, replayed: false, source_freshness: owedAfterConfirm });
    renderPanel({ canConfirmTime: true });
    const dialog = await openDialog();

    answer(dialog, 'Quill Moonfield', 'Already paid in this payroll');
    answer(dialog, 'Zephyr Ashgrove', 'Still owed');
    expect(within(dialog).getByText('Next, choose the payroll that will pay them. Printing starts again after that.')).toBeTruthy();
    fireEvent.change(within(dialog).getByLabelText("Why you're sure"), { target: { value: 'Zephyr was left off this payroll.' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm time' }));

    expect(await screen.findByRole('button', { name: 'Approve late-correction plan' })).toBeTruthy();
    expect(screen.getByText('Next, choose the payroll that will pay them. Printing starts again after that.')).toBeTruthy();
  });

  it('keeps the answers and reloads when time changed while reviewing', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: unconfirmed });
    apiMocks.confirmPayrollTime.mockRejectedValue(apiError('Time changed while you were reviewing. Reload the hours and review them again.', 409, 'payroll_source_changed_again'));
    renderPanel({ canConfirmTime: true });
    const dialog = await openDialog();

    answer(dialog, 'Quill Moonfield', 'Already paid in this payroll');
    answer(dialog, 'Zephyr Ashgrove', 'Still owed');
    fireEvent.change(within(dialog).getByLabelText("Why you're sure"), { target: { value: 'Zephyr was left off this payroll.' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm time' }));

    expect(await within(dialog).findByText('Time changed while you were reviewing. Reload the hours and review them again.')).toBeTruthy();
    await waitFor(() => expect(apiMocks.sourceFreshness).toHaveBeenCalledTimes(2));
  });

  it('shows the server answer for invalid decisions and sends a new key for a changed answer', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: unconfirmed });
    apiMocks.confirmPayrollTime.mockRejectedValueOnce(apiError('Choose already paid or still owed once for each worker.', 422, 'invalid_decisions'));
    apiMocks.confirmPayrollTime.mockResolvedValueOnce({ confirmation_id: 1, replayed: false, source_freshness: confirmed });
    renderPanel({ canConfirmTime: true });
    const dialog = await openDialog();

    answer(dialog, 'Quill Moonfield', 'Already paid in this payroll');
    answer(dialog, 'Zephyr Ashgrove', 'Still owed');
    fireEvent.change(within(dialog).getByLabelText("Why you're sure"), { target: { value: 'Checked the paper timesheets.' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm time' }));
    expect(await within(dialog).findByText('Choose already paid or still owed once for each worker.')).toBeTruthy();

    answer(dialog, 'Zephyr Ashgrove', 'Already paid in this payroll');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm time' }));
    await waitFor(() => expect(apiMocks.confirmPayrollTime).toHaveBeenCalledTimes(2));
    const keys = apiMocks.confirmPayrollTime.mock.calls.map((call) => call[1].idempotency_key);
    expect(keys[0]).not.toBe(keys[1]);
  });

  it('reuses the key when the same request is retried', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: unconfirmed });
    apiMocks.confirmPayrollTime.mockRejectedValueOnce(new Error('The connection dropped. Check whether the change was saved.'));
    apiMocks.confirmPayrollTime.mockResolvedValueOnce({ confirmation_id: 1, replayed: true, source_freshness: confirmed });
    renderPanel({ canConfirmTime: true });
    const dialog = await openDialog();

    answer(dialog, 'Quill Moonfield', 'Already paid in this payroll');
    answer(dialog, 'Zephyr Ashgrove', 'Already paid in this payroll');
    fireEvent.change(within(dialog).getByLabelText("Why you're sure"), { target: { value: 'Checked the paper timesheets.' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm time' }));
    await within(dialog).findByText('The connection dropped. Check whether the change was saved.');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm time' }));

    await waitFor(() => expect(apiMocks.confirmPayrollTime).toHaveBeenCalledTimes(2));
    const keys = apiMocks.confirmPayrollTime.mock.calls.map((call) => call[1].idempotency_key);
    expect(keys[0]).toBe(keys[1]);
  });

  it('says the action is unavailable when the endpoint answers 404', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: unconfirmed });
    apiMocks.confirmPayrollTime.mockRejectedValue(apiError('Not Found', 404));
    renderPanel({ canConfirmTime: true });
    const dialog = await openDialog();

    answer(dialog, 'Quill Moonfield', 'Already paid in this payroll');
    answer(dialog, 'Zephyr Ashgrove', 'Already paid in this payroll');
    fireEvent.change(within(dialog).getByLabelText("Why you're sure"), { target: { value: 'Checked the paper timesheets.' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm time' }));

    expect(await within(dialog).findByText(/Confirming time isn’t available for this payroll right now/)).toBeTruthy();
  });
});
