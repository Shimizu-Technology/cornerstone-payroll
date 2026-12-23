// @vitest-environment jsdom
import { act, cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { FormsBatch, FormsBatchPreview, onboardingFormsApi } from '@/services/onboarding-forms-api';

const stepUp = vi.hoisted(() => ({ send: vi.fn() }));
vi.mock('@/lib/useOptionalStepUpRequest', () => ({ useOptionalStepUpRequest: () => stepUp.send }));
vi.mock('@clerk/react/errors', () => ({
  isReverificationCancelledError: (caught: unknown) => (caught as { code?: string } | null)?.code === 'reverification_cancelled',
}));
vi.mock('@/lib/useStepUpRequest', () => ({
  stepUpErrorMessage: (body: unknown, fallback: string) => (body as { error?: string } | null)?.error ?? fallback,
}));

const { SendFormsDialog } = await import('./SendFormsDialog');

const api = {
  preview: vi.fn(),
  previewW9: vi.fn(),
  batch: vi.fn(),
};

function w4Preview(overrides: Partial<FormsBatchPreview> = {}): FormsBatchPreview {
  return {
    recipients: [
      { employee_id: 1, name: 'Avery Synthetic', masked_email: 'a••••@example.test', wording: 'please_complete', status_label: 'Missing', route: 'link' },
      { employee_id: 2, name: 'Jordan Synthetic', masked_email: 'j••••@example.test', wording: 'please_complete', status_label: 'Missing', route: 'link' },
    ],
    excluded: [], max_size: 50, daily_remaining: 200, form_kind: 'w4',
    ...overrides,
  };
}
function w9Preview(overrides: Partial<FormsBatchPreview> = {}): FormsBatchPreview {
  return {
    recipients: [
      { employee_id: 11, name: 'Reese Synthetic Contractor', masked_email: 'r••••@example.test', wording: 'w9_required', status_label: 'Missing' },
    ],
    excluded: [], max_size: 50, daily_remaining: 200, form_kind: 'w9', email_confirmation_required: true, confirmation_key: 'b'.repeat(64),
    ...overrides,
  };
}
const empty = (kind: 'w4' | 'w9'): FormsBatchPreview => ({ recipients: [], excluded: [], max_size: 50, daily_remaining: 200, form_kind: kind });

function batch(status: FormsBatch['status'], overrides: Partial<FormsBatch['counts']> = {}, results: FormsBatch['results'] = []): { data: FormsBatch } {
  return {
    data: {
      id: 21, form_kind: 'w4', status, started_at: '2026-12-23T00:00:00Z', finished_at: null, started_by: 'Morgan Synthetic',
      counts: { selected: 2, excluded: 0, sent: 2, queued: 0, skipped: 0, failed: 0, cancelled: 0, revoked: 0, revoke_failed: 0, ...overrides },
      excluded: [], results,
    },
  };
}
const cancelledCheck = () => Object.assign(new Error('User cancelled attempted verification'), { code: 'reverification_cancelled' });
const emptyReply = () => new Response('{}', { status: 200 });
const keysSent = () => stepUp.send.mock.calls.map(([body]) => (body as { request_key: string }).request_key);
const started = (id: number) => new Response(JSON.stringify({ data: { id, status: 'running' } }), { status: 202 });
const refused = (error: string, status = 422) => new Response(JSON.stringify({ error }), { status });

type Notice = { tone: 'success' | 'warning'; text: string };

function renderDialog({ w4 = [1, 2], w9 = [11], onFinished = vi.fn<(notice: Notice) => void>(), waitLimitMs, onRefresh = vi.fn() }: {
  w4?: number[]; w9?: number[]; onFinished?: (notice: Notice) => void; waitLimitMs?: number; onRefresh?: () => void;
} = {}) {
  const view = render(
    <SendFormsDialog w4Ids={w4} w9Ids={w9} api={api as unknown as ReturnType<typeof onboardingFormsApi>} companyId={7}
      audience="client" formYear={2027} onClose={vi.fn()} onFinished={onFinished} onRefresh={onRefresh} pollMs={5}
      waitLimitMs={waitLimitMs} />,
  );
  return { onFinished, onRefresh, unmount: view.unmount, user: userEvent.setup() };
}

async function confirmAndSend(user: ReturnType<typeof userEvent.setup>, label = 'Send 3 invites') {
  const dialog = await screen.findByRole('dialog');
  await within(dialog).findByText(/W-9 for contractors/);
  const box = within(dialog).queryByRole('checkbox', { name: /the email shown is theirs/ });
  if (box) await user.click(box);
  await user.click(within(dialog).getByRole('button', { name: label }));
  return dialog;
}

describe('SendFormsDialog', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    api.preview.mockResolvedValue({ data: w4Preview() });
    api.previewW9.mockResolvedValue({ data: w9Preview() });
  });
  afterEach(cleanup);

  it('does not start the W-9s when the W-4 batch is cancelled while it waits, and says why', async () => {
    stepUp.send.mockResolvedValueOnce(started(21));
    api.batch.mockResolvedValueOnce(batch('running')).mockResolvedValue(batch('cancelled', { sent: 1, cancelled: 1 }));
    const { onFinished, user } = renderDialog();
    await confirmAndSend(user);

    await waitFor(() => expect(onFinished).toHaveBeenCalledWith({
      tone: 'warning',
      text: 'The W-4 invites were cancelled after 1 W-4 invite went out, so the W-9 invites did not start. Send the W-9s when you are ready.',
    }));
    expect(stepUp.send).toHaveBeenCalledTimes(1);
  });

  it('names who the W-4 batch missed in the final notice, since the W-9 batch replaces its card', async () => {
    stepUp.send.mockResolvedValueOnce(started(21)).mockResolvedValueOnce(started(22));
    api.batch.mockResolvedValue(batch('finished', { sent: 0, failed: 1, skipped: 1 }, [
      { employee_id: 1, name: 'Avery Synthetic', status: 'failed' },
      { employee_id: 2, name: 'Jordan Synthetic', status: 'skipped' },
    ]));
    const { onFinished, user } = renderDialog();
    await confirmAndSend(user);

    await waitFor(() => expect(onFinished).toHaveBeenCalledWith({
      tone: 'warning',
      text: 'Sending 1 W-9 invite. 0 W-4 invites went out. Not sent: Avery Synthetic (failed), Jordan Synthetic (skipped). '
        + 'This page updates as they go out.',
    }));
    expect(stepUp.send).toHaveBeenCalledTimes(2);
  });

  it('retries a failed status check and carries on once it answers', async () => {
    stepUp.send.mockResolvedValueOnce(started(21)).mockResolvedValueOnce(started(22));
    api.batch.mockRejectedValueOnce(new Error('Network error')).mockRejectedValueOnce(new Error('Network error'))
      .mockResolvedValue(batch('finished'));
    const { onFinished, user } = renderDialog();
    await confirmAndSend(user);

    await waitFor(() => expect(onFinished).toHaveBeenCalledWith({
      tone: 'success', text: 'Sending 2 W-4 invites and 1 W-9 invite. This page updates as they go out.',
    }));
    expect(api.batch).toHaveBeenCalledTimes(3);
  });

  it('stops after repeated failed status checks and says the W-4s may still be going out', async () => {
    stepUp.send.mockResolvedValueOnce(started(21));
    api.batch.mockRejectedValue(new Error('Network error'));
    const { onFinished, user } = renderDialog();
    const dialog = await confirmAndSend(user);

    expect(await within(dialog).findByText(
      'The W-4 invites were started and may still be going out, but checking on them failed: Network error '
      + 'The W-9 invites did not start. Close this, check the tracker, then send the W-9s.',
    )).toBeTruthy();
    expect(api.batch).toHaveBeenCalledTimes(4);
    expect(stepUp.send).toHaveBeenCalledTimes(1);
    expect(onFinished).not.toHaveBeenCalled();
    expect(within(dialog).getByRole('button', { name: 'Close' })).toBeTruthy();
  });

  it('with no W-4s, clears the email check and reloads the W-9 list when the review is out of date', async () => {
    api.preview.mockResolvedValue({ data: empty('w4') });
    api.previewW9.mockResolvedValueOnce({ data: w9Preview() })
      .mockResolvedValueOnce({ data: w9Preview({ confirmation_key: 'c'.repeat(64) }) });
    stepUp.send.mockResolvedValueOnce(refused('The list changed since you reviewed it.')).mockResolvedValueOnce(started(22));
    const { onFinished, user } = renderDialog({ w4: [] });
    const dialog = await confirmAndSend(user, 'Send 1 invite');

    expect(await within(dialog).findByText('The list changed since you reviewed it. Nothing was sent.')).toBeTruthy();
    await waitFor(() => expect(api.previewW9).toHaveBeenCalledTimes(2));
    const box = await within(dialog).findByRole('checkbox', { name: /the email shown is theirs/ });
    expect((box as HTMLInputElement).checked).toBe(false);
    expect((within(dialog).getByRole('button', { name: 'Send 1 invite' }) as HTMLButtonElement).disabled).toBe(true);

    await user.click(box);
    await user.click(within(dialog).getByRole('button', { name: 'Send 1 invite' }));
    await waitFor(() => expect(onFinished).toHaveBeenCalled());
    expect(stepUp.send).toHaveBeenLastCalledWith(expect.objectContaining({ confirmation_key: 'c'.repeat(64) }));
    // A new list is a new request: the refused key is not reused.
    const keys = keysSent();
    expect(keys).toHaveLength(2);
    expect(keys[1]).not.toBe(keys[0]);
  });

  it('shows what is left today and refuses before sending anything when either kind is over it', async () => {
    api.preview.mockResolvedValue({ data: w4Preview({ daily_remaining: 1 }) });
    const { user } = renderDialog();
    const dialog = await screen.findByRole('dialog');
    await within(dialog).findByText(/W-9 for contractors/);
    expect(within(dialog).getByTestId('daily-remaining').textContent).toBe('Left to send today: 1 W-4 invite and 200 W-9 invites.');
    expect(within(dialog).getByText(/Only 1 more W-4 invite can go out today, and this review has 2\./)).toBeTruthy();

    await user.click(within(dialog).getByRole('checkbox', { name: /the email shown is theirs/ }));
    expect((within(dialog).getByRole('button', { name: 'Send 3 invites' }) as HTMLButtonElement).disabled).toBe(true);
    expect(stepUp.send).not.toHaveBeenCalled();
  });

  it('starts one W-4 batch for a double click', async () => {
    let release: (value: Response) => void = () => {};
    stepUp.send.mockReturnValueOnce(new Promise<Response>((resolve) => { release = resolve; }));
    api.preview.mockResolvedValue({ data: w4Preview() });
    api.previewW9.mockResolvedValue({ data: empty('w9') });
    const { onFinished } = renderDialog({ w9: [] });
    const dialog = await screen.findByRole('dialog');
    const send = await within(dialog).findByRole('button', { name: 'Send 2 invites' });
    // Both clicks land before React re-renders, so the button is still enabled for the second one.
    act(() => { send.click(); send.click(); });
    release(started(21));

    await waitFor(() => expect(onFinished).toHaveBeenCalled());
    expect(stepUp.send).toHaveBeenCalledTimes(1);
  });

  it('labels each W-4 by its route, says so in the header, and makes no claim when the route is missing', async () => {
    api.preview.mockResolvedValue({ data: w4Preview({ recipients: [
      { employee_id: 1, name: 'Avery Synthetic', masked_email: 'a••••@example.test', wording: 'please_complete', status_label: 'Missing', route: 'app' },
      { employee_id: 2, name: 'Jordan Synthetic', masked_email: 'j••••@example.test', wording: 'please_complete', status_label: 'Missing', route: 'app' },
    ] }) });
    renderDialog();
    const dialog = await screen.findByRole('dialog');
    expect(await within(dialog).findByText(/^Each gets an invite to sign in the employee app\. This is checked again when you send/))
      .toBeTruthy();
    expect(within(dialog).getByText('a••••@example.test · Employee app')).toBeTruthy();
    cleanup();

    api.preview.mockResolvedValue({ data: w4Preview({ recipients: [
      { employee_id: 1, name: 'Avery Synthetic', masked_email: 'a••••@example.test', wording: 'please_complete', status_label: 'Missing' },
      { employee_id: 2, name: 'Jordan Synthetic', masked_email: 'j••••@example.test', wording: 'please_complete', status_label: 'Missing', route: null },
    ] }) });
    renderDialog();
    const again = await screen.findByRole('dialog');
    expect(await within(again).findByText('a••••@example.test')).toBeTruthy();
    expect(within(again).queryByText(/Emailed link|Employee app/)).toBeNull();
    expect(within(again).queryByText(/Each gets an emailed link|Each gets an invite to sign in the employee app/)).toBeNull();
  });

  it('does not start the W-9s when the W-4 batch ends in a status it does not know', async () => {
    stepUp.send.mockResolvedValueOnce(started(21));
    api.batch.mockResolvedValue({ data: { ...batch('finished').data, status: 'stalled' as FormsBatch['status'] } });
    const { onFinished } = renderDialog();
    const dialog = await confirmAndSend(userEvent.setup());

    expect(await within(dialog).findByText(/The W-4 invites stopped without finishing, so the W-9 invites did not start\./)).toBeTruthy();
    expect(stepUp.send).toHaveBeenCalledTimes(1);
    expect(onFinished).not.toHaveBeenCalled();
    expect(within(dialog).getByRole('button', { name: 'Close' })).toBeTruthy();
    expect(within(dialog).queryByRole('button', { name: /Send|Try again/ })).toBeNull();
  });

  it('names who the W-4 start left out that the review did not, on a W-4-only send', async () => {
    api.preview.mockResolvedValue({ data: w4Preview({
      excluded: [{ employee_id: 3, name: 'Casey Synthetic', reason: 'Already signed' }],
    }) });
    api.previewW9.mockResolvedValue({ data: empty('w9') });
    const startedBatch = batch('running', { selected: 1, excluded: 2, sent: 0, queued: 1 }).data;
    startedBatch.excluded = [
      { employee_id: 3, name: 'Casey Synthetic', reason: 'Already signed' },
      { employee_id: 2, name: 'Jordan Synthetic', reason: 'Add email first' },
    ];
    stepUp.send.mockResolvedValueOnce(new Response(JSON.stringify({ data: startedBatch }), { status: 202 }));
    const { onFinished, user } = renderDialog({ w9: [] });
    const dialog = await screen.findByRole('dialog');
    await within(dialog).findByText(/W-9 for contractors/);
    await user.click(within(dialog).getByRole('button', { name: 'Send 2 invites' }));

    await waitFor(() => expect(onFinished).toHaveBeenCalledWith({ tone: 'warning',
      text: '1 W-4 invite started. Not sent: Jordan Synthetic (left out: Add email first). This page updates as they go out.' }));
    expect(api.batch).not.toHaveBeenCalled();
  });

  it('counts what the finished W-4 batch sent and names at most five it missed, start-time exclusions included', async () => {
    const startedBatch = batch('running', { selected: 1, excluded: 1 }).data;
    startedBatch.excluded = [{ employee_id: 2, name: 'Jordan Synthetic', reason: 'Add email first' }];
    stepUp.send.mockResolvedValueOnce(new Response(JSON.stringify({ data: startedBatch }), { status: 202 })).mockResolvedValueOnce(started(22));
    const failed = Array.from({ length: 6 }, (_, index) => ({ employee_id: 40 + index, name: `Failed ${index + 1} Synthetic`, status: 'failed' }));
    const finished = batch('finished', { selected: 7, sent: 1, failed: 6, excluded: 1 }, failed).data;
    finished.excluded = startedBatch.excluded;
    api.batch.mockResolvedValue({ data: finished });
    const { onFinished } = renderDialog();
    await confirmAndSend(userEvent.setup());

    await waitFor(() => expect(onFinished).toHaveBeenCalledWith({ tone: 'warning', text: 'Sending 1 W-9 invite. 1 W-4 invite went out. '
      + 'Not sent: Failed 1 Synthetic (failed), Failed 2 Synthetic (failed), Failed 3 Synthetic (failed), Failed 4 Synthetic (failed), '
      + 'Failed 5 Synthetic (failed), and 2 more. This page updates as they go out.' }));
  });

  it('keeps the send done, and never says the W-9s failed, when showing the result throws', async () => {
    stepUp.send.mockResolvedValueOnce(started(21)).mockResolvedValueOnce(started(22));
    api.batch.mockResolvedValue(batch('finished'));
    const onFinished = vi.fn<(notice: Notice) => void>(() => { throw new Error('The tracker could not update.'); });
    renderDialog({ onFinished });
    const dialog = await confirmAndSend(userEvent.setup());

    expect(await within(dialog).findByText(
      'Sending 2 W-4 invites and 1 W-9 invite. This page updates as they go out. Close this and check the tracker.',
    )).toBeTruthy();
    expect(within(dialog).queryByText(/did not start/)).toBeNull();
    expect(within(dialog).queryByRole('button', { name: /Send|Try again/ })).toBeNull();
    expect(stepUp.send).toHaveBeenCalledTimes(2);
  });

  it('does nothing more when the dialog closes while the W-4 start is in flight', async () => {
    let answer: (response: Response) => void = () => undefined;
    stepUp.send.mockReturnValueOnce(new Promise<Response>((resolve) => { answer = resolve; }));
    const { onFinished, onRefresh, unmount } = renderDialog();
    await confirmAndSend(userEvent.setup());
    unmount();
    // A server error would report an unknown outcome and refresh the tracker, had the dialog still been open.
    await act(async () => { answer(new Response('{}', { status: 500 })); await new Promise((resolve) => { setTimeout(resolve, 30); }); });

    expect(stepUp.send).toHaveBeenCalledTimes(1);
    expect(api.batch).not.toHaveBeenCalled();
    expect(onFinished).not.toHaveBeenCalled();
    expect(onRefresh).not.toHaveBeenCalled();
  });

  it('shows that it is checking the contractors again after a W-9 start is refused', async () => {
    api.preview.mockResolvedValue({ data: empty('w4') });
    let reload: (value: { data: FormsBatchPreview }) => void = () => undefined;
    api.previewW9.mockResolvedValueOnce({ data: w9Preview() })
      .mockReturnValueOnce(new Promise((resolve) => { reload = resolve; }));
    stepUp.send.mockResolvedValueOnce(refused('The list changed.'));
    renderDialog({ w4: [] });
    const dialog = await confirmAndSend(userEvent.setup(), 'Send 1 invite');

    expect(await within(dialog).findByText('Checking the contractor list and addresses again…')).toBeTruthy();
    expect(within(dialog).getByText('The list changed. Nothing was sent.')).toBeTruthy();
    await act(async () => { reload({ data: w9Preview({ confirmation_key: 'c'.repeat(64) }) }); });
    await waitFor(() => expect(within(dialog).queryByText('Checking the contractor list and addresses again…')).toBeNull());
    expect((within(dialog).getByRole('checkbox', { name: /the email shown is theirs/ }) as HTMLInputElement).checked).toBe(false);
  });

  it('cuts off a status check that hangs at the wait limit and treats it as taking a while', async () => {
    stepUp.send.mockResolvedValueOnce(started(21));
    const signals: AbortSignal[] = [];
    api.batch.mockImplementation((_id: number, signal: AbortSignal) => new Promise((_resolve, reject) => {
      signals.push(signal);
      signal.addEventListener('abort', () => reject(new DOMException('Aborted', 'AbortError')));
    }));
    const { onFinished } = renderDialog({ waitLimitMs: 60 });
    await confirmAndSend(userEvent.setup());

    await waitFor(() => expect(onFinished).toHaveBeenCalledWith(expect.objectContaining({ tone: 'warning',
      text: expect.stringContaining('They are taking a while, so the W-9 invites have not started.') })));
    expect(signals).toHaveLength(1);
    expect(signals[0].aborted).toBe(true);
    expect(stepUp.send).toHaveBeenCalledTimes(1);
  });

  it('says the W-4 outcome is unknown on a server error, not that nothing was sent', async () => {
    stepUp.send.mockResolvedValueOnce(new Response(JSON.stringify({ error: 'Internal error' }), { status: 500 }));
    const { onRefresh } = renderDialog();
    const dialog = await confirmAndSend(userEvent.setup());

    expect(await within(dialog).findByText(/We couldn't tell whether the W-4 invites started: The server answered with an error \(500\)\./))
      .toBeTruthy();
    expect(within(dialog).queryByText(/Nothing was sent/)).toBeNull();
    expect(onRefresh).toHaveBeenCalledTimes(1);
    expect((within(dialog).getByRole('button', { name: 'Try again' }) as HTMLButtonElement).disabled).toBe(false);
  });

  it('after a dropped W-9 start, Try again keeps the finished W-4 result and retries only the W-9s with the same key', async () => {
    stepUp.send
      .mockResolvedValueOnce(started(21))
      .mockRejectedValueOnce(new Error('The connection was interrupted.'))
      .mockResolvedValueOnce(started(22));
    api.batch.mockResolvedValue(batch('finished', { sent: 1, failed: 1 }, [
      { employee_id: 2, name: 'Jordan Synthetic', status: 'failed', message: 'Mailbox full' },
    ]));
    const { onFinished, onRefresh, user } = renderDialog();
    const dialog = await screen.findByRole('dialog');
    expect(await within(dialog).findByTestId('keep-open')).toBeTruthy();
    await confirmAndSend(user);

    expect(await within(dialog).findByText(/^1 W-4 invite went out\. Not sent: Jordan Synthetic \(failed\)\. We couldn't tell whether the W-9 invites started: The connection was interrupted\. Try again sends the same request/))
      .toBeTruthy();
    expect(onRefresh).toHaveBeenCalledTimes(1);
    await user.click(within(dialog).getByRole('button', { name: 'Try again' }));

    await waitFor(() => expect(onFinished).toHaveBeenCalledWith({ tone: 'warning',
      text: 'Sending 1 W-9 invite. 1 W-4 invite went out. Not sent: Jordan Synthetic (failed). This page updates as they go out.' }));
    expect(stepUp.send).toHaveBeenCalledTimes(3);
    expect(stepUp.send.mock.calls[2][0]).toMatchObject({ form_kind: 'w9' });
    expect(api.batch).toHaveBeenCalledTimes(1);
    const keys = keysSent();
    expect(keys[2]).toBe(keys[1]);
    expect(keys[0]).not.toBe(keys[1]);
  });

  it('stays unknown when a W-4 retry is refused after a server error, and never says nothing was sent', async () => {
    stepUp.send
      .mockResolvedValueOnce(new Response('{}', { status: 502 }))
      .mockResolvedValueOnce(refused('You can no longer send invites for this company.', 403));
    const { onFinished, onRefresh, user } = renderDialog();
    const dialog = await confirmAndSend(user);
    await within(dialog).findByText(/We couldn't tell whether the W-4 invites started/);
    await user.click(within(dialog).getByRole('button', { name: 'Try again' }));

    expect(await within(dialog).findByText(/^We still can't confirm whether the W-4 invites started\. Trying again was refused: You can no longer send invites for this company\. Check the tracker/))
      .toBeTruthy();
    expect(within(dialog).queryByText(/Nothing was sent|did not start/)).toBeNull();
    expect(within(dialog).getByRole('button', { name: 'Try again' })).toBeTruthy();
    expect(onRefresh).toHaveBeenCalledTimes(2);
    expect(onFinished).not.toHaveBeenCalled();
    const keys = keysSent();
    expect(keys[1]).toBe(keys[0]);
  });

  it('stays unknown when the sign-in check is cancelled on a W-9 retry, and keeps the W-4 result', async () => {
    stepUp.send
      .mockResolvedValueOnce(started(21))
      .mockRejectedValueOnce(new Error('The connection was interrupted.'))
      .mockRejectedValueOnce(cancelledCheck());
    api.batch.mockResolvedValue(batch('finished'));
    const { user } = renderDialog();
    const dialog = await confirmAndSend(user);
    await within(dialog).findByText(/We couldn't tell whether the W-9 invites started/);
    await user.click(within(dialog).getByRole('button', { name: 'Try again' }));

    expect(await within(dialog).findByText(/^2 W-4 invites went out\. We still can't confirm whether the W-9 invites started\. Trying again was refused: Sign-in check cancelled\./))
      .toBeTruthy();
    expect(within(dialog).queryByText(/Nothing was sent|did not start/)).toBeNull();
    expect(stepUp.send).toHaveBeenCalledTimes(3);
    expect(stepUp.send.mock.calls[2][0]).toMatchObject({ form_kind: 'w9' });
  });

  it('says nothing was sent when the sign-in check is cancelled on the first attempt', async () => {
    stepUp.send.mockRejectedValueOnce(cancelledCheck());
    renderDialog();
    const dialog = await confirmAndSend(userEvent.setup());

    expect(await within(dialog).findByText('Sign-in check cancelled. Nothing was sent.')).toBeTruthy();
    expect(within(dialog).getByRole('button', { name: 'Send 3 invites' })).toBeTruthy();
  });

  it('treats an empty reply to the W-4 start as unknown', async () => {
    stepUp.send.mockResolvedValueOnce(emptyReply());
    renderDialog();
    const dialog = await confirmAndSend(userEvent.setup());

    expect(await within(dialog).findByText(/^We couldn't tell whether the W-4 invites started: The server sent back an empty reply\./)).toBeTruthy();
    expect(api.batch).not.toHaveBeenCalled();
  });

  it('treats an empty reply to the W-9 start as unknown and keeps what the W-4s did', async () => {
    stepUp.send.mockResolvedValueOnce(started(21)).mockResolvedValueOnce(emptyReply());
    api.batch.mockResolvedValue(batch('finished'));
    renderDialog();
    const dialog = await confirmAndSend(userEvent.setup());

    expect(await within(dialog).findByText(/^2 W-4 invites went out\. We couldn't tell whether the W-9 invites started: The server sent back an empty reply\./))
      .toBeTruthy();
  });

  it('uses the finished-batch result when a W-4-only retry comes back already finished', async () => {
    api.previewW9.mockResolvedValue({ data: empty('w9') });
    stepUp.send
      .mockResolvedValueOnce(new Response('{}', { status: 500 }))
      .mockResolvedValueOnce(new Response(JSON.stringify(batch('finished', { sent: 1, failed: 1 }, [
        { employee_id: 2, name: 'Jordan Synthetic', status: 'failed', message: 'Mailbox full' },
      ])), { status: 200 }));
    const { onFinished, user } = renderDialog({ w9: [] });
    const dialog = await screen.findByRole('dialog');
    await within(dialog).findByText(/W-9 for contractors/);
    await user.click(within(dialog).getByRole('button', { name: 'Send 2 invites' }));
    await within(dialog).findByText(/We couldn't tell whether the W-4 invites started/);
    await user.click(within(dialog).getByRole('button', { name: 'Try again' }));

    await waitFor(() => expect(onFinished).toHaveBeenCalledWith({ tone: 'warning',
      text: '1 W-4 invite went out. Not sent: Jordan Synthetic (failed).' }));
    expect(api.batch).not.toHaveBeenCalled();
  });

  it('uses the cancelled-batch result when a W-4-only retry comes back cancelled', async () => {
    api.previewW9.mockResolvedValue({ data: empty('w9') });
    stepUp.send
      .mockResolvedValueOnce(new Response('{}', { status: 500 }))
      .mockResolvedValueOnce(new Response(JSON.stringify(batch('cancelled', { sent: 1, cancelled: 1 })), { status: 200 }));
    const { onFinished, user } = renderDialog({ w9: [] });
    const dialog = await screen.findByRole('dialog');
    await within(dialog).findByText(/W-9 for contractors/);
    await user.click(within(dialog).getByRole('button', { name: 'Send 2 invites' }));
    await within(dialog).findByText(/We couldn't tell whether the W-4 invites started/);
    await user.click(within(dialog).getByRole('button', { name: 'Try again' }));

    await waitFor(() => expect(onFinished).toHaveBeenCalledWith({ tone: 'warning',
      text: 'The W-4 invites were cancelled after 1 W-4 invite went out.' }));
  });

  it('does not wait on a W-4 batch that comes back already finished before starting the W-9s', async () => {
    stepUp.send.mockResolvedValueOnce(new Response(JSON.stringify(batch('finished')), { status: 200 })).mockResolvedValueOnce(started(22));
    const { onFinished } = renderDialog();
    await confirmAndSend(userEvent.setup());

    await waitFor(() => expect(onFinished).toHaveBeenCalledWith({ tone: 'success',
      text: 'Sending 2 W-4 invites and 1 W-9 invite. This page updates as they go out.' }));
    expect(api.batch).not.toHaveBeenCalled();
  });

  it('aborts the status check and reports nothing when the dialog closes while it waits', async () => {
    stepUp.send.mockResolvedValueOnce(started(21));
    const signals: AbortSignal[] = [];
    api.batch.mockImplementation((_id: number, signal: AbortSignal) => new Promise((_resolve, reject) => {
      signals.push(signal);
      signal.addEventListener('abort', () => reject(new DOMException('Aborted', 'AbortError')));
    }));
    const { onFinished, onRefresh, unmount } = renderDialog();
    await confirmAndSend(userEvent.setup());
    await waitFor(() => expect(signals).toHaveLength(1));
    unmount();
    await act(async () => { await new Promise((resolve) => { setTimeout(resolve, 30); }); });

    expect(signals[0].aborted).toBe(true);
    expect(stepUp.send).toHaveBeenCalledTimes(1);
    expect(onFinished).not.toHaveBeenCalled();
    expect(onRefresh).not.toHaveBeenCalled();
  });

  const w9Batch = (status: FormsBatch['status'], counts: Partial<FormsBatch['counts']> = {}, results: FormsBatch['results'] = []) =>
    new Response(JSON.stringify({ data: { ...batch(status, { selected: 1, sent: 1, ...counts }, results).data, id: 22, form_kind: 'w9' } }),
      { status: 200 });

  async function dropW9ThenRetry(retry: Response) {
    stepUp.send
      .mockResolvedValueOnce(started(21))
      .mockRejectedValueOnce(new Error('The connection was interrupted.'))
      .mockResolvedValueOnce(retry);
    api.batch.mockResolvedValue(batch('finished'));
    const rendered = renderDialog();
    const dialog = await confirmAndSend(rendered.user);
    await within(dialog).findByText(/We couldn't tell whether the W-9 invites started/);
    await rendered.user.click(within(dialog).getByRole('button', { name: 'Try again' }));
    return { ...rendered, dialog };
  }

  it('says who a W-9 retry missed when it comes back already finished, not that it is sending', async () => {
    const { onFinished } = await dropW9ThenRetry(w9Batch('finished', { sent: 0, failed: 1 }, [
      { employee_id: 11, name: 'Reese Synthetic Contractor', status: 'failed', message: 'Mailbox full' },
    ]));

    await waitFor(() => expect(onFinished).toHaveBeenCalledWith({ tone: 'warning',
      text: '2 W-4 invites went out. 0 W-9 invites went out. Not sent: Reese Synthetic Contractor (failed).' }));
    expect(stepUp.send).toHaveBeenCalledTimes(3);
  });

  it('reports a clean finished W-9 retry as sent, on a W-9-only send', async () => {
    api.preview.mockResolvedValue({ data: empty('w4') });
    stepUp.send.mockResolvedValueOnce(new Response('{}', { status: 503 })).mockResolvedValueOnce(w9Batch('finished'));
    const { onFinished, user } = renderDialog({ w4: [] });
    const dialog = await confirmAndSend(user, 'Send 1 invite');
    await within(dialog).findByText(/^We couldn't tell whether the W-9 invites started/);
    await user.click(within(dialog).getByRole('button', { name: 'Try again' }));

    await waitFor(() => expect(onFinished).toHaveBeenCalledWith({ tone: 'success', text: '1 W-9 invite went out.' }));
    const keys = keysSent();
    expect(keys[1]).toBe(keys[0]);
  });

  it('warns when a W-9 retry comes back cancelled, keeping what the W-4s did', async () => {
    const { onFinished } = await dropW9ThenRetry(w9Batch('cancelled', { sent: 0, cancelled: 1 }));

    await waitFor(() => expect(onFinished).toHaveBeenCalledWith({ tone: 'warning',
      text: '2 W-4 invites went out. The W-9 invites were cancelled after 0 W-9 invites went out.' }));
  });

  it('shows an error, not a success, when a W-9 retry comes back in a status it does not know', async () => {
    const { dialog, onFinished } = await dropW9ThenRetry(w9Batch('stalled' as FormsBatch['status']));

    expect(await within(dialog).findByText(
      '2 W-4 invites went out. The W-9 invites stopped without finishing. Close this and check the tracker to see what went out.',
    )).toBeTruthy();
    expect(onFinished).not.toHaveBeenCalled();
    expect(within(dialog).queryByRole('button', { name: /Send|Try again/ })).toBeNull();
  });

  it('reports an unexpected failure during a W-9-only send against the W-9s', async () => {
    api.preview.mockResolvedValue({ data: empty('w4') });
    // A reply that breaks while it is read, after the request went out.
    stepUp.send.mockResolvedValueOnce({ ok: true, status: 202,
      json: async () => ({ get data() { throw new Error('The reply could not be read.'); } }) });
    const { user } = renderDialog({ w4: [] });
    const dialog = await confirmAndSend(user, 'Send 1 invite');

    expect(await within(dialog).findByText(/^We couldn't tell whether the W-9 invites started: The reply could not be read\./)).toBeTruthy();
  });

  it('counts a running W-9 batch by its own selected count when that differs from the review', async () => {
    api.preview.mockResolvedValue({ data: empty('w4') });
    api.previewW9.mockResolvedValue({ data: w9Preview({ recipients: [
      ...w9Preview().recipients,
      { employee_id: 12, name: 'Quinn Synthetic Contractor', masked_email: 'q••••@example.test', wording: 'w9_required', status_label: 'Missing' },
    ] }) });
    // The start re-checks the list under lock and selects one of the two the review showed.
    stepUp.send.mockResolvedValueOnce(w9Batch('running', { selected: 1, sent: 0, queued: 1 }));
    const { onFinished, user } = renderDialog({ w4: [], w9: [11, 12] });
    await confirmAndSend(user, 'Send 2 invites');

    await waitFor(() => expect(onFinished).toHaveBeenCalledWith({
      tone: 'success', text: 'Sending 1 W-9 invite. This page updates as they go out.',
    }));
  });

  it('keeps the unknown result and Try again when reloading the tracker throws', async () => {
    stepUp.send.mockResolvedValueOnce(new Response(JSON.stringify({ error: 'Internal error' }), { status: 500 }));
    const onRefresh = vi.fn(() => { throw new Error('The tracker could not reload.'); });
    renderDialog({ onRefresh });
    const dialog = await confirmAndSend(userEvent.setup());

    expect(await within(dialog).findByText(/We couldn't tell whether the W-4 invites started: The server answered with an error \(500\)\./))
      .toBeTruthy();
    expect(onRefresh).toHaveBeenCalledTimes(1);
    expect(within(dialog).queryByText(/The tracker could not reload/)).toBeNull();
    expect((within(dialog).getByRole('button', { name: 'Try again' }) as HTMLButtonElement).disabled).toBe(false);
  });

  it('asks to keep the window open only when both kinds go out', async () => {
    api.previewW9.mockResolvedValue({ data: empty('w9') });
    renderDialog({ w9: [] });
    const dialog = await screen.findByRole('dialog');
    await within(dialog).findByText(/W-9 for contractors/);
    expect(within(dialog).queryByTestId('keep-open')).toBeNull();
  });
});
