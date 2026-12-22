// @vitest-environment jsdom

import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { PortalInviteBatch } from '@/services/tax-portal-invites';
import { PortalInviteProgress } from './PortalInviteProgress';

// The progress card refreshes the client list as results arrive, including
// for a batch that finishes before its first poll.

const mocks = vi.hoisted(() => ({ latest: vi.fn(), show: vi.fn() }));
vi.mock('@/services/tax-portal-invites', () => ({
  portalInvitesApi: { latest: mocks.latest, show: mocks.show },
}));

const batch = (overrides: Partial<PortalInviteBatch> = {}): PortalInviteBatch => ({
  id: 7, kind: 'bulk', state: 'running', total: 3, done: 0, sent: 0, skipped: 0, failed: 0, reasons: {}, resend_pending: false,
  started_at: '2026-12-22T00:00:00Z', finished_at: null, stopped_reason: null, started_by: 'Front Desk', ...overrides,
});

function renderProgress(props: Parameters<typeof PortalInviteProgress>[0]) {
  return render(<MemoryRouter><PortalInviteProgress {...props} /></MemoryRouter>);
}

beforeEach(() => {
  vi.resetAllMocks();
  sessionStorage.clear();
});

afterEach(cleanup);

describe('PortalInviteProgress', () => {
  it('refreshes the list when a batch it just started has already finished at the first poll', async () => {
    mocks.latest.mockResolvedValue({ batch: batch({ state: 'finished', done: 3, sent: 3 }), readiness: { ready: true } });
    const onChanged = vi.fn();
    renderProgress({ started: batch(), onChanged });

    expect(await screen.findByText('Portal invites sent')).toBeTruthy();
    await waitFor(() => expect(onChanged).toHaveBeenCalledTimes(1));
  });

  it('leaves the list alone on its first look, then refreshes for a newer batch even when its count matches', async () => {
    mocks.latest.mockResolvedValueOnce({ batch: batch({ id: 7, state: 'finished', done: 3, sent: 3 }), readiness: { ready: true } });
    const onChanged = vi.fn();
    const view = renderProgress({ onChanged });
    expect(await screen.findByText('Portal invites sent')).toBeTruthy();
    expect(onChanged).not.toHaveBeenCalled();

    mocks.latest.mockResolvedValueOnce({ batch: batch({ id: 9, state: 'finished', done: 3, sent: 3 }), readiness: { ready: true } });
    view.rerender(<MemoryRouter><PortalInviteProgress started={batch({ id: 9 })} onChanged={onChanged} /></MemoryRouter>);
    await waitFor(() => expect(onChanged).toHaveBeenCalledTimes(1));
  });

  it('refreshes for a replayed start that had already made progress', async () => {
    // A repeated request key returns the batch it started, part done.
    mocks.latest.mockResolvedValue({ batch: batch({ id: 8, state: 'finished', done: 3, sent: 3 }), readiness: { ready: true } });
    const onChanged = vi.fn();
    renderProgress({ started: batch({ id: 8, state: 'running', done: 3, sent: 3 }), onChanged });
    await waitFor(() => expect(onChanged).toHaveBeenCalledTimes(1));
  });

  it('filters results with pressed toggle buttons', async () => {
    mocks.latest.mockResolvedValue({ batch: batch({ state: 'finished', done: 1, sent: 1 }), readiness: { ready: true } });
    mocks.show.mockResolvedValue({ batch: batch(), results: [], meta: { total: 0, page: 1, per_page: 100 } });
    renderProgress({});
    await userEvent.click(await screen.findByRole('button', { name: 'See results' }));

    const all = await screen.findByRole('button', { name: 'All' });
    expect(all.getAttribute('aria-pressed')).toBe('true');
    expect(screen.queryByRole('tablist')).toBeNull();
    await userEvent.click(screen.getByRole('button', { name: 'Skipped' }));
    expect(screen.getByRole('button', { name: 'Skipped' }).getAttribute('aria-pressed')).toBe('true');
    await waitFor(() => expect(mocks.show).toHaveBeenLastCalledWith(7, { outcome: 'skipped', page: 1 }, expect.anything()));
  });
});
