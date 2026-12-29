// @vitest-environment jsdom

import { act, cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { InviteBatch } from '@/services/employee-app-rollout-api';
import { RowInvite } from './RowInvite';
import { useRowInvites } from './useRowInvites';

const mocks = vi.hoisted(() => ({ get: vi.fn(), post: vi.fn() }));
vi.mock('@/services/api', () => ({ apiClient: { get: mocks.get, post: mocks.post } }));

const batch = (overrides: Partial<InviteBatch> = {}): InviteBatch => ({
  id: 90, operation: 'invite', state: 'running', total: 1, done: 0, sent: 0, problems: 0,
  started_at: '2026-12-21T01:00:00Z', finished_at: null, started_by: 'Sample Manager', results: [], ...overrides,
});

function Harness({ audience = 'client', disabled = false, onFinished, copies = 1 }: {
  audience?: 'admin' | 'client'; disabled?: boolean; onFinished?: () => void; copies?: number;
}) {
  const invites = useRowInvites({ companyId: 7, audience, onFinished });
  return <>{Array.from({ length: copies }, (_, index) => (
    <div key={index} data-testid={`copy-${index}`}><RowInvite personId={21} personName="Sample One" invites={invites} disabled={disabled} /></div>
  ))}</>;
}

function renderRow(props: Parameters<typeof Harness>[0] = {}) {
  render(<Harness {...props} />);
}

describe('RowInvite', () => {
  afterEach(() => { cleanup(); vi.resetAllMocks(); vi.useRealTimers(); });

  it('says queued, not sent, until the group reports the email sent', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const onFinished = vi.fn();
    mocks.post.mockResolvedValue({ data: batch() });
    mocks.get.mockResolvedValue({ data: batch({ state: 'finished', done: 1, sent: 1, results: [{ id: 21, name: 'Sample One', outcome: 'sent' }] }) });
    renderRow({ onFinished });

    await userEvent.setup({ advanceTimers: vi.advanceTimersByTime }).click(screen.getByRole('button', { name: 'Invite Sample One' }));
    expect(await screen.findByText('Sending the invite to Sample One. The email goes out in a minute or so.')).toBeTruthy();
    expect(screen.queryByText(/sent/i)).toBeNull();
    expect(mocks.post).toHaveBeenCalledWith('/client/employee_app_rollout/7/invite',
      { employee_ids: [21], delivery: 'email', request_key: expect.any(String) }, { companyId: 7 });

    await act(async () => { await vi.advanceTimersByTimeAsync(3_100); });
    expect(await screen.findByText('Invite email sent.')).toBeTruthy();
    expect(mocks.get).toHaveBeenCalledWith('/client/employee_app_rollout/7/batches/90', undefined, expect.objectContaining({ companyId: 7 }));
    expect(onFinished).toHaveBeenCalledTimes(1);
  });

  it('keeps the phone and computer copies of a row on one result, with one poll', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    mocks.post.mockResolvedValue({ data: batch() });
    mocks.get.mockResolvedValue({ data: batch({ state: 'finished', done: 1, sent: 1, results: [{ id: 21, name: 'Sample One', outcome: 'sent' }] }) });
    const onFinished = vi.fn();
    renderRow({ copies: 2, onFinished });

    await userEvent.setup({ advanceTimers: vi.advanceTimersByTime }).click(within(screen.getByTestId('copy-0')).getByRole('button', { name: 'Invite Sample One' }));
    expect(await within(screen.getByTestId('copy-1')).findByText(/Sending the invite to Sample One/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Invite Sample One' })).toBeNull();
    await act(async () => { await vi.advanceTimersByTimeAsync(3_100); });
    expect(within(screen.getByTestId('copy-0')).getByText('Invite email sent.')).toBeTruthy();
    expect(within(screen.getByTestId('copy-1')).getByText('Invite email sent.')).toBeTruthy();
    expect(mocks.get).toHaveBeenCalledTimes(1);
    expect(onFinished).toHaveBeenCalledTimes(1);
  });

  it('settles the row when the server no longer has the group', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const onFinished = vi.fn();
    mocks.post.mockResolvedValue({ data: batch() });
    mocks.get.mockRejectedValue(Object.assign(new Error('Not found'), { status: 404 }));
    renderRow({ onFinished });
    await userEvent.setup({ advanceTimers: vi.advanceTimersByTime }).click(screen.getByRole('button', { name: 'Invite Sample One' }));
    await screen.findByText(/Sending the invite to Sample One/);
    await act(async () => { await vi.advanceTimersByTimeAsync(3_100); });
    expect(await screen.findByText('Check this person’s app status.')).toBeTruthy();
    expect(onFinished).toHaveBeenCalledTimes(1);
    await act(async () => { await vi.advanceTimersByTimeAsync(10_000); });
    expect(mocks.get).toHaveBeenCalledTimes(1);
  });

  it('stops saying Sending when the status can’t be read for about 2 minutes, and offers a check', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const onFinished = vi.fn();
    mocks.post.mockResolvedValue({ data: batch() });
    mocks.get.mockRejectedValue(Object.assign(new Error('Network down'), { status: 503 }));
    renderRow({ onFinished });
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    await user.click(screen.getByRole('button', { name: 'Invite Sample One' }));
    await screen.findByText(/Sending the invite to Sample One/);
    await act(async () => { await vi.advanceTimersByTimeAsync(110_000); });
    expect(screen.getByText(/Sending the invite to Sample One/)).toBeTruthy();
    await act(async () => { await vi.advanceTimersByTimeAsync(11_000); });
    expect(screen.queryByText(/Sending the invite/)).toBeNull();
    expect(screen.getByText('We couldn’t confirm this was sent. Refresh the page to check.')).toBeTruthy();
    const polls = mocks.get.mock.calls.length;
    await act(async () => { await vi.advanceTimersByTimeAsync(60_000); });
    expect(mocks.get).toHaveBeenCalledTimes(polls);

    // A check that still fails keeps the message and the button.
    await user.click(screen.getByRole('button', { name: 'Check again whether the invite to Sample One was sent' }));
    await waitFor(() => expect(mocks.get).toHaveBeenCalledTimes(polls + 1));
    expect(await screen.findByText('We couldn’t confirm this was sent. Refresh the page to check.')).toBeTruthy();

    mocks.get.mockResolvedValue({ data: batch({ state: 'finished', done: 1, sent: 1, results: [{ id: 21, name: 'Sample One', outcome: 'sent' }] }) });
    await user.click(screen.getByRole('button', { name: 'Check again whether the invite to Sample One was sent' }));
    expect(await screen.findByText('Invite email sent.')).toBeTruthy();
    expect(onFinished).toHaveBeenCalledTimes(1);
  });

  it('keeps saying Sending while the group can be read and is still going out', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    mocks.post.mockResolvedValue({ data: batch() });
    mocks.get.mockResolvedValue({ data: batch() });
    renderRow();
    await userEvent.setup({ advanceTimers: vi.advanceTimersByTime }).click(screen.getByRole('button', { name: 'Invite Sample One' }));
    await screen.findByText(/Sending the invite to Sample One/);
    await act(async () => { await vi.advanceTimersByTimeAsync(150_000); });
    expect(screen.getByText(/Sending the invite to Sample One/)).toBeTruthy();
    expect(screen.queryByText(/couldn’t confirm/)).toBeNull();
  });

  it('starts one invite for two quick taps', async () => {
    let resolve: (value: { data: InviteBatch }) => void = () => {};
    mocks.post.mockImplementation(() => new Promise((done) => { resolve = done; }));
    renderRow({ audience: 'admin' });
    const button = screen.getByRole('button', { name: 'Invite Sample One' });
    // Both taps land before React re-renders the busy button.
    act(() => { button.click(); button.click(); });
    await act(async () => { resolve({ data: batch() }); });
    expect(mocks.post).toHaveBeenCalledTimes(1);
    expect(mocks.post.mock.calls[0][0]).toBe('/admin/employee_app_rollout/7/invite');
  });

  it('replays the same request key when the first try failed', async () => {
    mocks.post.mockRejectedValueOnce(new Error('Network error')).mockResolvedValueOnce({ data: batch() });
    const user = userEvent.setup();
    renderRow();
    await user.click(screen.getByRole('button', { name: 'Invite Sample One' }));
    expect((await screen.findByRole('alert')).textContent).toBe('Network error');
    await user.click(screen.getByRole('button', { name: 'Invite Sample One' }));
    await screen.findByText(/Sending the invite to Sample One/);
    expect(mocks.post.mock.calls[1][1].request_key).toBe(mocks.post.mock.calls[0][1].request_key);
  });

  it('shows the server’s reason when the invite is refused', async () => {
    mocks.post.mockResolvedValue({ data: batch({ state: 'finished', done: 1, problems: 1,
      results: [{ id: 21, name: 'Sample One', outcome: 'error', message: 'This employee already has an invite. Resend it instead.' }] }) });
    const user = userEvent.setup();
    renderRow();
    await user.click(screen.getByRole('button', { name: 'Invite Sample One' }));
    const status = await screen.findByRole('status');
    expect(status.textContent).toBe('This employee already has an invite. Resend it instead.');
    expect(status.className).toContain('text-danger-700');
  });

  it('shows the switch-off refusal from the server and sends nothing else', async () => {
    mocks.post.mockRejectedValue(new Error("The employee app isn't turned on for this company."));
    const user = userEvent.setup();
    renderRow();
    await user.click(screen.getByRole('button', { name: 'Invite Sample One' }));
    expect((await screen.findByRole('alert')).textContent).toBe("The employee app isn't turned on for this company.");
    expect(mocks.get).not.toHaveBeenCalled();
  });

  it('waits while another group of invites is going out', () => {
    renderRow({ disabled: true });
    expect((screen.getByRole('button', { name: 'Invite Sample One' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('says when the email couldn’t go out', async () => {
    mocks.post.mockResolvedValue({ data: batch({ state: 'finished', done: 1, problems: 1,
      results: [{ id: 21, name: 'Sample One', outcome: 'failed' }] }) });
    const user = userEvent.setup();
    renderRow();
    await user.click(screen.getByRole('button', { name: 'Invite Sample One' }));
    await waitFor(() => expect(screen.getByRole('status').textContent).toBe('Invite created, but the email could not be sent. Resend it from the employee record.'));
  });
});
