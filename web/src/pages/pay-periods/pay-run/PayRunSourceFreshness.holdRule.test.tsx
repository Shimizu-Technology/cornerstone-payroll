// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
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

it('reports when another admin clears the hold while Checks and payments stays open', async () => {
  const onReleaseChanged = vi.fn();
  apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: unconfirmed });
  render(<PayRunSourceFreshness payPeriod={committed} placement="release" canApprovePlan={false}
    watchRelease onReleaseChanged={onReleaseChanged} />);
  await screen.findByText('Printing is paused for this payroll');
  expect(onReleaseChanged).not.toHaveBeenCalled();
  apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: confirmed });

  // The text can show before the focus listener is attached; let the effects run first.
  await act(async () => {});
  fireEvent(window, new Event('focus'));

  await screen.findByText(/Time confirmed by Orla Admin/);
  expect(onReleaseChanged).toHaveBeenCalledOnce();
});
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

describe('PayRunSourceFreshness reads hold_rule', () => {
  const sealedStale: PayrollSourceFreshness = {
    ...base, state: 'stale', code: 'payroll_source_changed', disposition_allowed: true,
    message: 'Time changed after this payroll was committed. Record an approved late-correction plan that pays the change through one later payroll before releasing payment.',
    changes: owedAfterConfirm.changes,
  };

  it('uses the time-changed words for a sealed run only when the rule is on', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: { ...sealedStale, hold_rule: 'on' } });
    renderPanel({ canConfirmTime: true });
    expect(text(await screen.findByRole('alert'))).toContain('The change has to be assigned to a later payroll before these checks can be printed.');
  });

  for (const mode of ['off', 'shadow', undefined] as const) {
    it(`keeps today's time-changed words with the rule ${mode ?? 'absent'}`, async () => {
      apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: { ...sealedStale, hold_rule: mode } });
      renderPanel({ canConfirmTime: true });
      const alert = await screen.findByRole('alert');
      expect(text(alert)).toContain('Payment release is on hold');
      expect(text(alert)).toContain(sealedStale.message as string);
      expect(screen.queryByText('Printing is paused for this payroll')).toBeNull();
    });

    it(`hides the already-late line with the rule ${mode ?? 'absent'}`, async () => {
      apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: { ...sealedStale, hold_rule: mode, original_payday_passed: true } });
      renderPanel({ canConfirmTime: true });
      await screen.findByRole('button', { name: 'Approve late-correction plan' });
      expect(screen.queryByText('This time is already late. Choose the earliest payroll you can.')).toBeNull();
    });
  }

  it('shows the already-late line for a sealed run when the rule is on', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: { ...sealedStale, hold_rule: 'on', original_payday_passed: true } });
    renderPanel({ canConfirmTime: true });
    expect(await screen.findByText('This time is already late. Choose the earliest payroll you can.')).toBeTruthy();
  });

  it('shows the time-after-approval words on an approved run under the rule', async () => {
    const message = 'Time was recorded for this payroll after it was approved. Unapprove it, recalculate, and approve it again.';
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: {
      ...base, hold_rule: 'on', stage: 'staff_approval', code: 'payroll_source_time_after_approval', message,
    } });
    renderPanel({ payPeriod: { ...committed, status: 'approved' }, placement: 'work' });
    const alert = await screen.findByRole('alert');
    expect(text(alert)).toContain('Commit is on hold');
    expect(text(alert)).toContain(message);
  });

  it('shows nothing for a not-applicable payload in any mode', async () => {
    for (const mode of ['off', 'shadow', 'on'] as const) {
      apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: { applies: false, state: 'not_applicable', hold_rule: mode, accepted_corrections_awaiting_delivery: [], awaiting_delivery_count: 0 } });
      const view = renderPanel({ canConfirmTime: true });
      await waitFor(() => expect(apiMocks.sourceFreshness).toHaveBeenCalled());
      await waitFor(() => expect(view.container.textContent).toBe(''));
      cleanup();
      apiMocks.sourceFreshness.mockReset();
    }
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

  async function refusedWith(refusal: Error, ...later: PayrollSourceFreshness[]) {
    apiMocks.sourceFreshness.mockResolvedValueOnce({ source_freshness: unconfirmed });
    later.forEach((next) => apiMocks.sourceFreshness.mockResolvedValueOnce({ source_freshness: next }));
    apiMocks.confirmPayrollTime.mockRejectedValueOnce(refusal);
    const onChanged = vi.fn();
    renderPanel({ canConfirmTime: true, onChanged });
    const dialog = await openDialog();
    answer(dialog, 'Quill Moonfield', 'Already paid in this payroll');
    answer(dialog, 'Zephyr Ashgrove', 'Still owed');
    fireEvent.change(within(dialog).getByLabelText("Why you're sure"), { target: { value: 'Zephyr was left off this payroll.' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm time' }));
    await within(dialog).findByRole('alert');
    return { dialog, onChanged };
  }

  it('says once that time changed, and one button shows the new hours', async () => {
    const changed = { ...unconfirmed, expected_source_digest: 'd'.repeat(64), confirmation_workers: [{ ...workers[0], clocked_hours: '9.0' }, workers[1]] };
    // What the page gets from services/api: the server's words, with its own advice after them.
    const { dialog } = await refusedWith(apiError('Time or a paycheck changed while you were reviewing, so nothing was saved. Reload the record and review the latest values before trying again.', 409, 'payroll_source_changed_again'), changed);

    expect(within(dialog).getByRole('alert').textContent).toBe('Time or a paycheck changed while you were reviewing, so nothing was saved.');
    expect(text(dialog)).not.toMatch(/reload|refresh/i);
    expect(within(dialog).queryByRole('button', { name: 'Confirm time' })).toBeNull();
    const next = within(dialog).getByRole('button', { name: 'Show the new hours' });
    expect(document.activeElement).toBe(next);
    // Nothing moves until the person asks for it.
    expect(apiMocks.sourceFreshness).toHaveBeenCalledTimes(1);
    expect(text(dialog)).toContain('Clocked: 15.5 hours');

    fireEvent.click(next);
    await waitFor(() => expect(text(dialog)).toContain('Clocked: 9 hours'));
    const notice = within(dialog).getByText('Time changed. Review the updated hours and answer again.');
    await waitFor(() => expect(document.activeElement).toBe(notice));
    expect(within(dialog).queryByRole('alert')).toBeNull();
    expect(within(dialog).getAllByRole('radio').every((radio) => !(radio as HTMLInputElement).checked)).toBe(true);
    expect((within(dialog).getByLabelText("Why you're sure") as HTMLTextAreaElement).value).toBe('Zephyr was left off this payroll.');

    apiMocks.confirmPayrollTime.mockResolvedValueOnce({ confirmation_id: 1, replayed: false, source_freshness: confirmed });
    answer(dialog, 'Quill Moonfield', 'Already paid in this payroll');
    answer(dialog, 'Zephyr Ashgrove', 'Still owed');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm time' }));
    await waitFor(() => expect(apiMocks.confirmPayrollTime).toHaveBeenCalledTimes(2));
    const [first, second] = apiMocks.confirmPayrollTime.mock.calls.map((call) => call[1]);
    expect(second.expected_source_digest).toBe('d'.repeat(64));
    expect(second.idempotency_key).not.toBe(first.idempotency_key);
  });

  it('keeps the button when the new hours do not load', async () => {
    const { dialog } = await refusedWith(apiError('Changed.', 409, 'payroll_source_changed_again'));
    apiMocks.sourceFreshness.mockRejectedValueOnce(new Error('offline'));

    fireEvent.click(within(dialog).getByRole('button', { name: 'Show the new hours' }));
    expect(await within(dialog).findByText("The new hours didn't load. Check your connection and try again.")).toBeTruthy();

    apiMocks.sourceFreshness.mockResolvedValueOnce({ source_freshness: { ...unconfirmed, expected_source_digest: 'f'.repeat(64) } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Show the new hours' }));
    expect(await within(dialog).findByText('Time changed. Review the updated hours and answer again.')).toBeTruthy();
    expect(within(dialog).getByRole('button', { name: 'Confirm time' })).toBeTruthy();
  });

  // "Show the new hours", then something else on the page loads the time check
  // again before the first answer came back. Both answers are held here.
  async function overtaken() {
    const { dialog } = await refusedWith(apiError('Changed.', 409, 'payroll_source_changed_again'));
    const answers: { resolve: (next: PayrollSourceFreshness) => void; reject: (error: Error) => void }[] = [];
    apiMocks.sourceFreshness.mockImplementation(() => new Promise((resolve, reject) => {
      answers.push({ resolve: (next) => resolve({ source_freshness: next }), reject });
    }));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Show the new hours' }));
    fireEvent(window, new Event('payroll:source-freshness-changed'));
    await waitFor(() => expect(answers).toHaveLength(2));
    return { dialog, older: answers[0], newer: answers[1] };
  }
  const cancel = (dialog: HTMLElement) => within(dialog).getByRole('button', { name: 'Cancel' }) as HTMLButtonElement;
  const hours = (digest: string, clocked: string) => ({ ...unconfirmed, expected_source_digest: digest.repeat(64), confirmation_workers: [{ ...workers[0], clocked_hours: clocked }, workers[1]] });

  it('stays locked when an older answer comes first, and opens on the newest one', async () => {
    const { dialog, older, newer } = await overtaken();
    await act(async () => { older.resolve(hours('d', '12.0')); });
    expect(within(dialog).queryByRole('button', { name: 'Confirm time' })).toBeNull();
    expect(text(dialog)).toContain('Clocked: 15.5 hours');
    // Cancel waits for the same answer, by button and by key.
    expect(cancel(dialog).disabled).toBe(true);
    fireEvent.keyDown(dialog, { key: 'Escape' });
    expect(screen.getByRole('dialog')).toBeTruthy();

    await act(async () => { newer.resolve(hours('e', '9.0')); });
    expect(text(dialog)).toContain('Clocked: 9 hours');
    expect(within(dialog).getByText('Time changed. Review the updated hours and answer again.')).toBeTruthy();
    expect(within(dialog).getByRole('button', { name: 'Confirm time' })).toBeTruthy();
    expect(cancel(dialog).disabled).toBe(false);
  });

  it('stays locked and says so when the older answer comes first and the newer one fails', async () => {
    const { dialog, older, newer } = await overtaken();
    await act(async () => { older.resolve(hours('d', '12.0')); });
    await act(async () => { newer.reject(new Error('offline')); });

    expect(within(dialog).getByText("The new hours didn't load. Check your connection and try again.")).toBeTruthy();
    expect(within(dialog).queryByRole('button', { name: 'Confirm time' })).toBeNull();
    expect(within(dialog).getAllByRole('radio').every((radio) => (radio.closest('fieldset') as HTMLFieldSetElement).disabled)).toBe(true);
    expect(cancel(dialog).disabled).toBe(false);

    apiMocks.sourceFreshness.mockReset().mockResolvedValue({ source_freshness: hours('f', '7.0') });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Show the new hours' }));
    await waitFor(() => expect(text(dialog)).toContain('Clocked: 7 hours'));
    expect(within(dialog).getByRole('button', { name: 'Confirm time' })).toBeTruthy();
  });

  it('opens on the newest answer when it arrives before the older one fails', async () => {
    const { dialog, older, newer } = await overtaken();
    await act(async () => { newer.resolve(hours('e', '9.0')); });
    await act(async () => { older.reject(new Error('offline')); });
    expect(text(dialog)).toContain('Clocked: 9 hours');
    expect(within(dialog).queryByRole('alert')).toBeNull();
    expect(within(dialog).getByRole('button', { name: 'Confirm time' })).toBeTruthy();
  });

  it('closes and shows the payroll when the new hours need no confirmation, and does not open again by itself', async () => {
    const { dialog } = await refusedWith(apiError('Changed.', 409, 'payroll_source_changed_again'),
      { applies: false, state: 'not_applicable', hold_rule: 'on' } as PayrollSourceFreshness);

    fireEvent.click(within(dialog).getByRole('button', { name: 'Show the new hours' }));
    expect(await screen.findByText("There is no time left to confirm. This payroll isn't on hold.")).toBeTruthy();
    expect(screen.queryByRole('dialog')).toBeNull();

    apiMocks.sourceFreshness.mockResolvedValueOnce({ source_freshness: unconfirmed });
    fireEvent(window, new Event('payroll:source-freshness-changed'));
    await screen.findByText('Printing is paused for this payroll');
    expect(screen.queryByRole('dialog')).toBeNull();
  });

  it.each([
    ['payroll_voided', 409, 'This payroll was voided, so there is no time to confirm. Nothing was saved.'],
    ['payroll_time_already_confirmed', 409, "Someone already confirmed the time for this payroll, so your answers weren't saved."],
    ['confirmation_not_allowed', 422, "This payroll's time can't be confirmed any more, so nothing was saved."],
    ['nothing_to_confirm', 422, "This payroll's time can't be confirmed any more, so nothing was saved."],
    ['payroll_source_missing_seal', 422, "This payroll's time can't be confirmed any more, so nothing was saved."],
    [undefined, 404, "Confirming time isn't available for this payroll right now. Nothing was saved."],
  ])('%s: one sentence and one button that shows the payroll', async (code, status, sentence) => {
    const { dialog, onChanged } = await refusedWith(apiError('Server words. Reload the page and try again.', status, code), confirmed);

    expect(within(dialog).getByRole('alert').textContent).toBe(sentence);
    expect(within(dialog).queryByRole('button', { name: 'Cancel' })).toBeNull();
    fireEvent.click(within(dialog).getByRole('button', { name: 'Show this payroll' }));

    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(onChanged).toHaveBeenCalledTimes(1);
    expect(await screen.findByText(/Time confirmed by Orla Admin on Nov 20, 2026/)).toBeTruthy();
  });

  it('tries again with a new key, with no reload, when the key itself was refused', async () => {
    const { dialog } = await refusedWith(apiError('Server words.', 422, 'invalid_idempotency_key'));
    expect(within(dialog).getByRole('alert').textContent).toBe("Your answers couldn't be sent, so nothing was saved. Try again.");
    apiMocks.confirmPayrollTime.mockResolvedValueOnce({ confirmation_id: 1, replayed: false, source_freshness: confirmed });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm time' }));
    await waitFor(() => expect(apiMocks.confirmPayrollTime).toHaveBeenCalledTimes(2));
    const keys = apiMocks.confirmPayrollTime.mock.calls.map((call) => call[1].idempotency_key);
    expect(keys[0]).not.toBe(keys[1]);
  });

  it('says a voided payroll has nothing to confirm or print', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: { ...unconfirmed, confirm_allowed: false } });
    renderPanel({ canConfirmTime: true, payPeriod: { ...committed, correction_status: 'voided' } });
    expect(await screen.findByText('This payroll was voided, so there is no time to confirm and nothing to print.')).toBeTruthy();
    expect(screen.queryByText('Printing is paused for this payroll')).toBeNull();
    expect(screen.queryByText(/Ask an Organization Admin/)).toBeNull();
  });

  it.each([['on', /^Time changed again while you were reviewing, so no plan was saved\. Look over the changes above/], ['off', /^Server words\. Reload/]] as const)(
    'late-correction plan with the rule %s: says what happened', async (mode, words) => {
      apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: { ...owedAfterConfirm, stage: 'commit', hold_rule: mode } });
      apiMocks.recordLateCorrection.mockRejectedValue(apiError('Server words. Reload the changes.', 409, 'payroll_source_changed_again'));
      renderPanel({ canApprovePlan: true });
      fireEvent.change(await screen.findByLabelText('Why this plan'), { target: { value: 'Pay it on the next payroll.' } });
      fireEvent.click(screen.getByRole('button', { name: 'Approve late-correction plan' }));
      expect(await screen.findByText(words)).toBeTruthy();
    });

  it('says time changed when the hours reload with no error showing', async () => {
    let resolveSecond!: (value: unknown) => void;
    apiMocks.sourceFreshness.mockResolvedValueOnce({ source_freshness: unconfirmed })
      .mockImplementationOnce(() => new Promise((resolve) => { resolveSecond = resolve; }));
    const view = renderPanel({ canConfirmTime: true });
    const dialog = await openDialog();
    answer(dialog, 'Quill Moonfield', 'Already paid in this payroll');

    // Another part of the page reloads the time check (a refreshKey bump).
    view.rerender(<PayRunSourceFreshness payPeriod={committed} canApprovePlan placement="release" canConfirmTime refreshKey={1} />);
    resolveSecond({ source_freshness: { ...unconfirmed, expected_source_digest: 'e'.repeat(64) } });

    expect(await within(dialog).findByText('Time changed. Review the updated hours and answer again.')).toBeTruthy();
    expect(within(dialog).getAllByRole('radio').every((radio) => !(radio as HTMLInputElement).checked)).toBe(true);
  });

  it('sends once when Confirm is pressed twice while the request is in flight', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: unconfirmed });
    let finish!: (value: unknown) => void;
    apiMocks.confirmPayrollTime.mockImplementation(() => new Promise((resolve) => { finish = resolve; }));
    renderPanel({ canConfirmTime: true });
    const dialog = await openDialog();

    answer(dialog, 'Quill Moonfield', 'Already paid in this payroll');
    answer(dialog, 'Zephyr Ashgrove', 'Already paid in this payroll');
    fireEvent.change(within(dialog).getByLabelText("Why you're sure"), { target: { value: 'Checked the paper timesheets.' } });
    const form = within(dialog).getByRole('button', { name: 'Confirm time' }).closest('form') as HTMLFormElement;
    fireEvent.submit(form);
    fireEvent.submit(form);

    expect(apiMocks.confirmPayrollTime).toHaveBeenCalledTimes(1);
    finish({ confirmation_id: 1, replayed: false, source_freshness: confirmed });
    expect(await screen.findByText('Time confirmed. You can print these checks.')).toBeTruthy();
  });

  it('announces field errors, focuses the first one, and clears the reason error on typing', async () => {
    apiMocks.sourceFreshness.mockResolvedValue({ source_freshness: unconfirmed });
    renderPanel({ canConfirmTime: true });
    const dialog = await openDialog();

    answer(dialog, 'Quill Moonfield', 'Already paid in this payroll');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm time' }));
    const alerts = within(dialog).getAllByRole('alert').map((node) => node.textContent);
    expect(alerts).toEqual(['Choose an answer for 1 more worker.', 'Explain your answer in at least 10 characters.']);
    const zephyr = within(within(dialog).getByRole('radiogroup', { name: 'Zephyr Ashgrove' })).getAllByRole('radio')[0];
    expect(document.activeElement).toBe(zephyr);

    answer(dialog, 'Zephyr Ashgrove', 'Still owed');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm time' }));
    expect(document.activeElement).toBe(within(dialog).getByLabelText("Why you're sure"));
    fireEvent.change(within(dialog).getByLabelText("Why you're sure"), { target: { value: 'Z' } });
    expect(within(dialog).queryByText('Explain your answer in at least 10 characters.')).toBeNull();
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
});
