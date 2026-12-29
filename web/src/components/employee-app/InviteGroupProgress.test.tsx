// @vitest-environment jsdom

import { act, cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { useState } from 'react';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { InviteBatch } from '@/services/employee-app-rollout-api';
import { InviteGroupProgress } from './InviteGroupProgress';
import { RowInvite } from './RowInvite';
import { useRowInvites } from './useRowInvites';

const mocks = vi.hoisted(() => ({ get: vi.fn(), post: vi.fn() }));
vi.mock('@/services/api', () => ({ apiClient: { get: mocks.get, post: mocks.post } }));

const batch = (overrides: Partial<InviteBatch> = {}): InviteBatch => ({
  id: 90, operation: 'invite', state: 'running', total: 1, done: 0, sent: 0, problems: 0,
  started_at: '2026-12-21T01:00:00Z', finished_at: null, started_by: 'Sample Manager', results: [], ...overrides,
});
const sent = () => batch({ state: 'finished', done: 1, sent: 1, results: [{ id: 21, name: 'Sample One', outcome: 'sent' }] });

// The rollout page: a row invite, and the "Sending invites" panel for the group it started.
function Page() {
  const [group, setGroup] = useState<InviteBatch | null>(null);
  const invites = useRowInvites({ companyId: 7, audience: 'client', onStarted: setGroup });
  return (
    <MemoryRouter>
      <div data-testid="row"><RowInvite personId={21} personName="Sample One" invites={invites} disabled={false} /></div>
      {group && <div data-testid="panel"><InviteGroupProgress batch={group} companyId={7} audience="client"
        recordPath={(id) => `/people/${id}`} onFinished={() => {}} onHide={() => setGroup(null)} /></div>}
    </MemoryRouter>
  );
}

describe('InviteGroupProgress', () => {
  afterEach(() => { cleanup(); vi.resetAllMocks(); vi.useRealTimers(); });

  it('says it couldn’t confirm the invites when the row does, never Sending beside it', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    mocks.post.mockResolvedValue({ data: batch() });
    mocks.get.mockRejectedValue(Object.assign(new Error('Network down'), { status: 503 }));
    render(<Page />);
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    await user.click(screen.getByRole('button', { name: 'Invite Sample One' }));
    const panel = await screen.findByTestId('panel');
    expect(within(panel).getByRole('heading', { name: 'Sending invites' })).toBeTruthy();

    await act(async () => { await vi.advanceTimersByTimeAsync(110_000); });
    expect(within(panel).getByRole('heading', { name: 'Sending invites' })).toBeTruthy();
    expect(within(screen.getByTestId('row')).getByText(/Sending the invite/)).toBeTruthy();

    await act(async () => { await vi.advanceTimersByTimeAsync(11_000); });
    expect(within(screen.getByTestId('row')).getByText('We couldn’t confirm this was sent. Refresh the page to check.')).toBeTruthy();
    expect(within(panel).queryByText(/Sending invites|keep going/)).toBeNull();
    expect(within(panel).getByRole('heading', { name: 'We couldn’t confirm these invites' })).toBeTruthy();
    expect(within(panel).getByText('We couldn’t confirm these were sent. Refresh the page to check.')).toBeTruthy();
    const polls = mocks.get.mock.calls.length;
    await act(async () => { await vi.advanceTimersByTimeAsync(60_000); });
    expect(mocks.get).toHaveBeenCalledTimes(polls);

    // A check that still fails keeps the message; one that reads the group shows it.
    await user.click(within(panel).getByRole('button', { name: 'Check again' }));
    await waitFor(() => expect(mocks.get).toHaveBeenCalledTimes(polls + 1));
    expect(within(panel).getByRole('heading', { name: 'We couldn’t confirm these invites' })).toBeTruthy();
    mocks.get.mockResolvedValue({ data: sent() });
    await user.click(within(panel).getByRole('button', { name: 'Check again' }));
    expect(await within(panel).findByRole('heading', { name: 'Invites finished' })).toBeTruthy();
  });

  it('drops a late answer about an earlier group once another group shows', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const held: (() => void)[] = [];
    mocks.get.mockRejectedValue(Object.assign(new Error('Network down'), { status: 503 }));
    const calls = { onFinished: vi.fn(), onRead: vi.fn(), onGone: vi.fn(), onHide: vi.fn() };
    const panel = (shown: InviteBatch) => <MemoryRouter><InviteGroupProgress batch={shown} companyId={7} audience="client" recordPath={(id) => `/people/${id}`} {...calls} /></MemoryRouter>;
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    for (const late of [() => Promise.resolve({ data: sent() }), () => Promise.reject(Object.assign(new Error('Not found'), { status: 404 }))]) {
      const { rerender } = render(panel(batch()));
      await act(async () => { await vi.advanceTimersByTimeAsync(121_000); });
      mocks.get.mockImplementationOnce(async () => { await new Promise<void>((resolve) => { held.push(resolve); }); return late(); });
      await user.click(screen.getByRole('button', { name: 'Check again' }));
      rerender(panel(batch({ id: 91, total: 4, done: 2, sent: 2 })));
      await act(async () => { held.pop()!(); await vi.advanceTimersByTimeAsync(50); });
      expect(screen.getByRole('heading', { name: 'Sending invites' })).toBeTruthy();
      expect(screen.getByRole('progressbar').getAttribute('aria-valuemax')).toBe('4');
      cleanup();
    }
    expect(calls.onRead).not.toHaveBeenCalled();
    expect(calls.onFinished).not.toHaveBeenCalled();
    expect(calls.onGone).not.toHaveBeenCalled();
  });

  it('keeps saying Sending while the group can be read', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    mocks.get.mockResolvedValue({ data: batch() });
    render(<MemoryRouter><InviteGroupProgress batch={batch()} companyId={7} audience="client"
      recordPath={(id) => `/people/${id}`} onFinished={() => {}} onHide={() => {}} /></MemoryRouter>);
    await act(async () => { await vi.advanceTimersByTimeAsync(150_000); });
    expect(screen.getByRole('heading', { name: 'Sending invites' })).toBeTruthy();
    expect(screen.queryByText(/couldn’t confirm/)).toBeNull();
  });
});
