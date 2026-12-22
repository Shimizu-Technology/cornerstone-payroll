// @vitest-environment jsdom
import { act, cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { FormsBatch, FormsBatchPreview, onboardingFormsApi } from '@/services/onboarding-forms-api';

const stepUp = vi.hoisted(() => ({ send: vi.fn() }));
vi.mock('@/lib/useOptionalStepUpRequest', () => ({ useOptionalStepUpRequest: () => stepUp.send }));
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
const started = (id: number) => new Response(JSON.stringify({ data: { id, status: 'running' } }), { status: 202 });
const refused = (error: string, status = 422) => new Response(JSON.stringify({ error }), { status });

function renderDialog({ w4 = [1, 2], w9 = [11] }: { w4?: number[]; w9?: number[] } = {}) {
  const onFinished = vi.fn();
  render(
    <SendFormsDialog w4Ids={w4} w9Ids={w9} api={api as unknown as ReturnType<typeof onboardingFormsApi>} companyId={7}
      audience="client" formYear={2027} onClose={vi.fn()} onFinished={onFinished} pollMs={5} />,
  );
  return { onFinished, user: userEvent.setup() };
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
    expect(await within(dialog).findByText('Each gets an invite to sign in the employee app.')).toBeTruthy();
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
});
