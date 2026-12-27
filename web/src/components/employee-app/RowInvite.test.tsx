// @vitest-environment jsdom

import { act, cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { InviteBatch } from '@/services/employee-app-rollout-api';
import { RowInvite } from './RowInvite';

const mocks = vi.hoisted(() => ({ get: vi.fn(), post: vi.fn() }));
vi.mock('@/services/api', () => ({ apiClient: { get: mocks.get, post: mocks.post } }));

const batch = (overrides: Partial<InviteBatch> = {}): InviteBatch => ({
  id: 90, operation: 'invite', state: 'running', total: 1, done: 0, sent: 0, problems: 0,
  started_at: '2026-12-21T01:00:00Z', finished_at: null, started_by: 'Sample Manager', results: [], ...overrides,
});

function renderRow(props: Partial<Parameters<typeof RowInvite>[0]> = {}) {
  render(<RowInvite personId={21} personName="Sample One" companyId={7} audience="client" {...props} />);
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
    expect(await screen.findByText('Invite queued for Sample One. The email goes out in a minute or so.')).toBeTruthy();
    expect(screen.queryByText(/sent/i)).toBeNull();
    expect(mocks.post).toHaveBeenCalledWith('/client/employee_app_rollout/7/invite',
      { employee_ids: [21], delivery: 'email', request_key: expect.any(String) }, { companyId: 7 });

    await act(async () => { await vi.advanceTimersByTimeAsync(3_100); });
    expect(await screen.findByText('Invite email sent.')).toBeTruthy();
    expect(mocks.get).toHaveBeenCalledWith('/client/employee_app_rollout/7/batches/90', undefined, expect.objectContaining({ companyId: 7 }));
    expect(onFinished).toHaveBeenCalledTimes(1);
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
    await screen.findByText(/Invite queued for Sample One/);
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
