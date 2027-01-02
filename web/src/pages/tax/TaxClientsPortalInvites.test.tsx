// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import { ApiError } from '@/services/api';
import type { TaxClientSummary } from '@/services/tax-practice';
import type { PortalInviteBatch } from '@/services/tax-portal-invites';
import { TaxClients } from './TaxClients';

// Portal invites at scale on the Clients page: the portal status column and
// filter, picking clients, the invite dialog and the progress card.

const mocks = vi.hoisted(() => ({
  listClients: vi.fn(), listReturns: vi.fn(), createClient: vi.fn(),
  preview: vi.fn(), start: vi.fn(), latest: vi.fn(), show: vi.fn(),
}));
vi.mock('@/services/tax-practice', () => ({
  taxPracticeApi: { listClients: mocks.listClients, listReturns: mocks.listReturns, createClient: mocks.createClient },
}));
vi.mock('@/services/tax-portal-invites', () => ({
  portalInvitesApi: { preview: mocks.preview, start: mocks.start, latest: mocks.latest, show: mocks.show },
}));

const context = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'admin' as const };

const client = (overrides: Partial<TaxClientSummary> = {}): TaxClientSummary => ({
  id: 11, client_type: 'individual', display_name: 'Sample Taxpayer', first_name: 'Sample', last_name: 'Taxpayer', business_name: null,
  email: 'sample@example.com', phone: null, filing_status: 'single', system_kind: null, internal: false, archived: false,
  archived_at: null, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-02T00:00:00Z',
  portal: { status: 'not_invited', invited_at: null, invite_expires_at: null, joined_at: null }, ...overrides,
});

const batch = (overrides: Partial<PortalInviteBatch> = {}): PortalInviteBatch => ({
  id: 7, kind: 'bulk', state: 'running', total: 2, done: 0, sent: 0, skipped: 0, failed: 0, reasons: {}, resend_pending: false,
  started_at: '2026-12-22T00:00:00Z', finished_at: null, stopped_reason: null, started_by: 'Front Desk', ...overrides,
});

function Where() {
  const location = useLocation();
  return <p data-testid="where">{`${location.pathname}${location.search}`}</p>;
}

function renderList(path = '/tax/clients', role: 'admin' | 'employee' = 'admin') {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <TaxPracticeContextProvider value={{ ...context, tax_role: role }}>
        <Routes>
          <Route path="/tax/clients" element={<><TaxClients /><Where /></>} />
        </Routes>
      </TaxPracticeContextProvider>
    </MemoryRouter>,
  );
}

beforeEach(() => {
  vi.resetAllMocks();
  sessionStorage.clear();
  mocks.listClients.mockResolvedValue({
    items: [
      client(),
      client({ id: 12, display_name: 'Waiting Client', portal: { status: 'invited', invited_at: '2026-12-20T00:00:00Z', invite_expires_at: '2027-01-03T00:00:00Z', joined_at: null } }),
      client({ id: 13, display_name: 'Joined Client', portal: { status: 'joined', invited_at: null, invite_expires_at: null, joined_at: '2026-12-21T00:00:00Z' } }),
    ],
    page: 1, perPage: 50, total: 3,
  });
  mocks.listReturns.mockResolvedValue({ items: [], page: 1, perPage: 100, total: 0 });
  mocks.latest.mockResolvedValue({ batch: null, readiness: { ready: true } });
});
afterEach(cleanup);

/** The on-screen copy of a text the page also announces. */
function visibleText(text: string): HTMLElement {
  return screen.getAllByText(text).find((element) => !element.classList.contains('sr-only')) as HTMLElement;
}

describe('Portal invites on the Clients page', () => {
  it('shows each client’s portal status and filters by it on the server', async () => {
    renderList('/tax/clients?portal=expired');
    const table = await screen.findByRole('table', { name: 'Tax clients' });
    expect(within(table).getByRole('columnheader', { name: 'Portal' })).toBeTruthy();
    expect(within(table).getByText('Not invited')).toBeTruthy();
    expect(within(table).getByText('Invited Dec 20')).toBeTruthy();
    expect(within(table).getByText('Joined')).toBeTruthy();
    expect(mocks.listClients).toHaveBeenCalledWith(expect.objectContaining({ portal_status: 'expired' }), expect.any(AbortSignal));

    await userEvent.click(screen.getByRole('button', { name: /^Filters/ }));
    await userEvent.selectOptions(screen.getByLabelText('Portal'), 'joined');
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/clients?portal=joined'));
  });

  it('lets a Tax admin pick clients, preview the send and start it, then follows its progress', async () => {
    mocks.preview.mockResolvedValue({
      preview: { total: 2, ready: 1, no_email: 0, has_access: 0, invite_pending: 1, archived: 0, internal: 0, not_found: 0 },
      readiness: { ready: true },
    });
    mocks.start.mockResolvedValue(batch());
    mocks.latest.mockResolvedValueOnce({ batch: null, readiness: { ready: true } })
      .mockResolvedValue({ batch: batch({ state: 'finished', done: 2, sent: 1, skipped: 1 }), readiness: { ready: true } });
    renderList();
    const table = await screen.findByRole('table', { name: 'Tax clients' });
    await userEvent.click(within(table).getByRole('checkbox', { name: 'Pick Sample Taxpayer' }));
    await userEvent.click(within(table).getByRole('checkbox', { name: 'Pick Waiting Client' }));
    expect(visibleText('2 clients picked')).toBeTruthy();

    const bar = visibleText('2 clients picked').parentElement as HTMLElement;
    await userEvent.click(within(bar).getByRole('button', { name: 'Invite to portal' }));
    const dialog = await screen.findByRole('dialog');
    expect(await within(dialog).findByText('1 invite will go out.')).toBeTruthy();
    expect(within(dialog).getByText('Skipped: 1 has an invite waiting.')).toBeTruthy();
    expect(mocks.preview).toHaveBeenLastCalledWith({ tax_client_ids: [11, 12], resend_pending: false }, expect.any(AbortSignal));

    await userEvent.click(within(dialog).getByRole('checkbox', { name: /Also resend invites/ }));
    await waitFor(() => expect(mocks.preview).toHaveBeenLastCalledWith({ tax_client_ids: [11, 12], resend_pending: true }, expect.any(AbortSignal)));
    await userEvent.click(within(dialog).getByRole('button', { name: 'Send 1 invite' }));

    expect(mocks.start).toHaveBeenCalledWith({ tax_client_ids: [11, 12], resend_pending: true }, expect.any(String));
    expect(await screen.findByRole('heading', { name: 'Portal invites sent' })).toBeTruthy();
    expect(screen.getByText(/1 sent · 1 skipped · 0 couldn’t send/)).toBeTruthy();
    expect(screen.queryAllByText('2 clients picked')).toHaveLength(0);
  });

  it('invites everyone matching the filters, and blocks sending while client emails are held', async () => {
    mocks.preview.mockResolvedValue({
      preview: { total: 40, ready: 40, no_email: 0, has_access: 0, invite_pending: 0, archived: 0, internal: 0, not_found: 0 },
      readiness: { ready: false, code: 'email_held', message: 'Client emails are on hold for your firm, so invites can’t be emailed yet.' },
    });
    renderList('/tax/clients?q=smith&type=individual');
    await screen.findByRole('table', { name: 'Tax clients' });
    await userEvent.click(screen.getByRole('button', { name: 'More' }));
    await userEvent.click(screen.getByRole('menuitem', { name: 'Invite to portal' }));
    const dialog = await screen.findByRole('dialog');
    expect((within(dialog).getByRole('radio', { name: /Everyone in this list/ }) as HTMLInputElement).checked).toBe(true);
    expect(await within(dialog).findByText(/Client emails are on hold/)).toBeTruthy();
    expect(mocks.preview).toHaveBeenCalledWith({ filter: { q: 'smith', client_type: 'individual', portal_status: undefined }, resend_pending: false }, expect.any(AbortSignal));
    expect((within(dialog).getByRole('button', { name: 'Send 40 invites' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('marks the page checkbox as mixed for a partial pick and announces each change to the selection', async () => {
    renderList();
    const table = await screen.findByRole('table', { name: 'Tax clients' });
    const pageBox = within(table).getByRole('checkbox', { name: 'Pick every client on this page' }) as HTMLInputElement;
    const announcer = screen.getAllByText((_, element) => element?.getAttribute('aria-live') === 'polite' && element.classList.contains('sr-only'))
      .find((element) => element.tagName === 'P') as HTMLElement;
    expect(announcer.textContent).toBe('');

    await userEvent.click(within(table).getByRole('checkbox', { name: 'Pick Sample Taxpayer' }));
    expect(pageBox.indeterminate).toBe(true);
    expect(pageBox.getAttribute('aria-checked')).toBe('mixed');
    expect(announcer.textContent).toBe('1 client picked');

    await userEvent.click(pageBox);
    expect(pageBox.indeterminate).toBe(false);
    expect(pageBox.checked).toBe(true);
    expect(announcer.textContent).toBe('3 clients picked');
  });

  it('retries a send that hit a server error with the same request key, and a refused one with a new key', async () => {
    mocks.preview.mockResolvedValue({
      preview: { total: 1, ready: 1, no_email: 0, has_access: 0, invite_pending: 0, archived: 0, internal: 0, not_found: 0 },
      readiness: { ready: true },
    });
    mocks.start.mockRejectedValueOnce(new ApiError('Server error', 503))
      .mockRejectedValueOnce(new ApiError('Busy', 409, undefined, { code: 'already_running', error: 'Busy' }))
      .mockResolvedValue(batch());
    renderList();
    const table = await screen.findByRole('table', { name: 'Tax clients' });
    await userEvent.click(within(table).getByRole('checkbox', { name: 'Pick Sample Taxpayer' }));
    await userEvent.click(within(visibleText('1 client picked').parentElement as HTMLElement).getByRole('button', { name: 'Invite to portal' }));
    const dialog = await screen.findByRole('dialog');
    const send = await within(dialog).findByRole('button', { name: 'Send 1 invite' });

    await userEvent.click(send);
    await waitFor(() => expect(mocks.start).toHaveBeenCalledTimes(1));
    await userEvent.click(await within(dialog).findByRole('button', { name: 'Send 1 invite' }));
    await waitFor(() => expect(mocks.start).toHaveBeenCalledTimes(2));
    expect(await within(dialog).findByText(/already going out/)).toBeTruthy();
    await userEvent.click(within(dialog).getByRole('button', { name: 'Send 1 invite' }));
    await waitFor(() => expect(mocks.start).toHaveBeenCalledTimes(3));

    const keys = mocks.start.mock.calls.map((call) => call[1] as string);
    expect(keys[1]).toBe(keys[0]);
    expect(keys[2]).not.toBe(keys[1]);
  });

  it('keeps the request key, and the preview, when the list refreshes between a server error and the retry', async () => {
    mocks.preview.mockResolvedValue({
      preview: { total: 1, ready: 1, no_email: 0, has_access: 0, invite_pending: 0, archived: 0, internal: 0, not_found: 0 },
      readiness: { ready: true },
    });
    mocks.start.mockRejectedValueOnce(new ApiError('Server error', 503)).mockResolvedValue(batch());
    // An earlier group is still sending: its next poll reports progress, and
    // the progress card refreshes the list, re-rendering the page under the open dialog.
    mocks.latest.mockResolvedValueOnce({ batch: batch({ id: 5, done: 0 }), readiness: { ready: true } })
      .mockResolvedValue({ batch: batch({ id: 5, done: 1 }), readiness: { ready: true } });
    vi.useFakeTimers({ shouldAdvanceTime: true });
    try {
      renderList();
      const table = await screen.findByRole('table', { name: 'Tax clients' });
      await screen.findByText('Sending portal invites');
      await userEvent.click(within(table).getByRole('checkbox', { name: 'Pick Sample Taxpayer' }));
      await userEvent.click(within(visibleText('1 client picked').parentElement as HTMLElement).getByRole('button', { name: 'Invite to portal' }));
      const dialog = await screen.findByRole('dialog');
      await userEvent.click(await within(dialog).findByRole('button', { name: 'Send 1 invite' }));
      await waitFor(() => expect(mocks.start).toHaveBeenCalledTimes(1));
      const previews = mocks.preview.mock.calls.length;
      expect(mocks.listClients).toHaveBeenCalledTimes(1);

      vi.advanceTimersByTime(3000);
      await waitFor(() => expect(mocks.listClients).toHaveBeenCalledTimes(2));
      await screen.findByRole('table', { name: 'Tax clients' });
      await userEvent.click(await within(dialog).findByRole('button', { name: 'Send 1 invite' }));
      await waitFor(() => expect(mocks.start).toHaveBeenCalledTimes(2));

      expect(mocks.start.mock.calls[1][1]).toBe(mocks.start.mock.calls[0][1]);
      expect(mocks.start.mock.calls[1][0]).toEqual({ tax_client_ids: [11], resend_pending: false });
      expect(mocks.preview.mock.calls.length).toBe(previews);
    } finally {
      vi.useRealTimers();
    }
  });

  it('shows no picking or inviting to a Tax employee', async () => {
    renderList('/tax/clients', 'employee');
    const table = await screen.findByRole('table', { name: 'Tax clients' });
    expect(within(table).queryByRole('checkbox')).toBeNull();
    expect(screen.queryByRole('button', { name: 'More' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Pick several' })).toBeNull();
    expect(mocks.latest).not.toHaveBeenCalled();
  });
});
