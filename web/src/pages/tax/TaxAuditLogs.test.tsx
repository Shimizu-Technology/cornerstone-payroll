// @vitest-environment jsdom

import { act, cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import { TaxAdminRoute } from '@/components/tax/TaxPracticeShell';
import { ApiError } from '@/services/api';
import type { TaxAuditEntry } from '@/services/tax-practice-work';
import { TaxAuditLogs } from './TaxAuditLogs';

const mocks = vi.hoisted(() => ({
  api: { listAuditLogs: vi.fn(), exportAuditLogs: vi.fn() },
  saveBlob: vi.fn(),
}));
vi.mock('@/services/tax-practice-work', () => ({ taxWorkApi: mocks.api }));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: { context: vi.fn() } }));
vi.mock('@/lib/save-blob', () => ({ saveBlob: mocks.saveBlob }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { id: 3, role: 'org_admin' }, signOut: vi.fn(), refreshUser: vi.fn() }) }));

const context = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4 };

const entry = (overrides: Partial<TaxAuditEntry>): TaxAuditEntry => ({
  id: 1, occurred_at: '2026-12-08T00:15:00.000Z', occurred_at_chst: '2026-12-08T10:15:00+10:00', event_category: 'read',
  action: 'api/v1/tax_practice/clients#show', outcome: 'success', http_status: 200, actor_type: 'staff', actor_user_id: 5,
  actor_name: 'Example Preparer', resource_type: 'TaxClient', resource_id: '11', tax_client_id: 11, tax_client_name: 'Example Trading LLC',
  reason: null, request_id: 'req-1', ip_address: '203.0.113.5', user_agent: 'Example Browser', metadata: { result_count: 1 }, ...overrides,
});

function renderPage(role: 'admin' | 'employee', path = '/tax/audit-logs') {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <TaxPracticeContextProvider value={{ ...context, tax_role: role }}>
        <TaxAdminRoute><TaxAuditLogs /></TaxAdminRoute>
      </TaxPracticeContextProvider>
    </MemoryRouter>,
  );
}

beforeEach(() => {
  vi.resetAllMocks();
  mocks.api.listAuditLogs.mockResolvedValue({
    entries: [
      entry({}),
      entry({ id: 2, action: 'api/v1/tax_practice/tax_returns#index', outcome: 'denied', http_status: 403, event_category: 'security', reason: 'Tax admin role required', tax_client_id: null, tax_client_name: null }),
    ],
    nextCursor: 'c1', hasMore: true,
  });
});
afterEach(cleanup);

describe('Tax audit log', () => {
  it('shows a Tax employee an admin-only notice and never asks the server', () => {
    renderPage('employee');
    expect(screen.getByRole('heading', { name: 'This page is for Tax admins' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Export/ })).toBeNull();
    expect(mocks.api.listAuditLogs).not.toHaveBeenCalled();
    expect(mocks.api.exportAuditLogs).not.toHaveBeenCalled();
  });

  it('lists entries in Guam time, filters to refused attempts in the URL and loads more by cursor', async () => {
    renderPage('admin');
    const table = await screen.findByRole('table', { name: 'Audit entries' });
    expect(within(table).getByRole('columnheader', { name: 'When' })).toBeTruthy();
    expect(within(table).getAllByText('Dec 8, 2026, 10:15 AM')).toHaveLength(2);
    expect(within(table).getByText('Viewed returns list')).toBeTruthy();
    expect(within(table).getByText('Opened a client')).toBeTruthy();
    expect(within(table).queryByText(/·/)).toBeNull();
    expect(within(table).getAllByText('Refused').length).toBe(1);

    await userEvent.click(screen.getByRole('button', { name: 'Refused attempts' }));
    await waitFor(() => expect(mocks.api.listAuditLogs).toHaveBeenLastCalledWith(expect.objectContaining({ outcome: 'denied' }), null, expect.anything()));

    mocks.api.listAuditLogs.mockResolvedValueOnce({ entries: [entry({ id: 3, action: 'api/v1/tax_practice/clients#index' })], nextCursor: null, hasMore: false });
    await userEvent.click(await screen.findByRole('button', { name: 'Load more' }));
    await waitFor(() => expect(mocks.api.listAuditLogs).toHaveBeenLastCalledWith(expect.objectContaining({ outcome: 'denied' }), 'c1', expect.any(AbortSignal)));
    expect(await screen.findByText('3 entries shown, newest first.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Load more' })).toBeNull();
  });

  it('drops a "Load more" page still in flight when the filters change, keeping the new list and its cursor', async () => {
    renderPage('admin');
    await screen.findByRole('table', { name: 'Audit entries' });

    let finishMore: (page: unknown) => void = () => undefined;
    mocks.api.listAuditLogs
      .mockImplementationOnce(() => new Promise((resolve) => { finishMore = resolve; }))
      .mockResolvedValueOnce({ entries: [entry({ id: 7, action: 'api/v1/tax_practice/returns#show', outcome: 'denied' })], nextCursor: 'c2', hasMore: true });
    await userEvent.click(screen.getByRole('button', { name: 'Load more' }));
    await waitFor(() => expect(mocks.api.listAuditLogs).toHaveBeenLastCalledWith(expect.anything(), 'c1', expect.any(AbortSignal)));
    const staleSignal = mocks.api.listAuditLogs.mock.lastCall?.[2] as AbortSignal;

    await userEvent.click(screen.getByRole('button', { name: 'Refused attempts' }));
    expect(staleSignal.aborted).toBe(true);
    expect(await screen.findByText('1 entry shown, newest first.')).toBeTruthy();

    await act(async () => {
      finishMore({ entries: [entry({ id: 99, action: 'api/v1/tax_practice/stale_rows#index' })], nextCursor: 'stale', hasMore: true });
      await Promise.resolve();
    });
    expect(screen.queryAllByText('Viewed stale rows')).toHaveLength(0);
    expect(screen.getByText('1 entry shown, newest first.')).toBeTruthy();

    mocks.api.listAuditLogs.mockResolvedValueOnce({ entries: [], nextCursor: null, hasMore: false });
    await userEvent.click(screen.getByRole('button', { name: 'Load more' }));
    await waitFor(() => expect(mocks.api.listAuditLogs).toHaveBeenLastCalledWith(expect.objectContaining({ outcome: 'denied' }), 'c2', expect.any(AbortSignal)));
  });

  it('opens an entry’s details, including what was recorded', async () => {
    renderPage('admin');
    const table = await screen.findByRole('table', { name: 'Audit entries' });
    await userEvent.click(within(table).getAllByRole('button', { name: /Dec 8, 2026/ })[1]);
    const dialog = screen.getByRole('dialog', { name: 'Viewed returns list' });
    expect(within(dialog).getByText(/This attempt was refused. Tax admin role required/)).toBeTruthy();
    expect(within(dialog).getByText(/"result_count": 1/)).toBeTruthy();
  });

  it('searches by person, action or client in plain words and keeps the rest behind More filters', async () => {
    renderPage('admin');
    const table = await screen.findByRole('table', { name: 'Audit entries' });
    const search = screen.getByRole('searchbox', { name: 'Search the audit log' });
    expect(search.getAttribute('placeholder')).toBe('Search by person, action, or client');
    expect(screen.queryByPlaceholderText(/api\/v1/)).toBeNull();
    await userEvent.type(search, 'trading');
    expect(within(table).getByText('Opened a client')).toBeTruthy();
    expect(within(table).queryByText('Viewed returns list')).toBeNull();

    expect(screen.queryByLabelText('Kind')).toBeNull();
    await userEvent.click(screen.getByRole('button', { name: /More filters/ }));
    await userEvent.selectOptions(screen.getByLabelText('Part of Tax Practice'), 'Documents');
    await waitFor(() => expect(mocks.api.listAuditLogs).toHaveBeenLastCalledWith(
      expect.objectContaining({ action_prefix: 'api/v1/tax_practice/tax_return_documents' }), null, expect.anything(),
    ));
    await userEvent.click(screen.getByRole('button', { name: /More filters/ }));
    expect(screen.getByLabelText('1 active')).toBeTruthy();
  });

  it('downloads a CSV export as a file and says the export is on record', async () => {
    mocks.api.exportAuditLogs.mockResolvedValue({ blob: new Blob(['id\n1\n']), filename: 'tax-audit-log-20261208-1015-chst.csv' });
    renderPage('admin', '/tax/audit-logs?outcome=denied&from=2026-12-01&to=2026-12-08');
    await screen.findByRole('table', { name: 'Audit entries' });
    await userEvent.click(screen.getByRole('button', { name: 'Export CSV' }));
    await waitFor(() => {
      expect(mocks.api.exportAuditLogs).toHaveBeenCalledWith(
        expect.objectContaining({ outcome: 'denied', from: '2026-12-01', to: '2026-12-08' }), 'csv',
      );
      expect(mocks.saveBlob).toHaveBeenCalledWith(expect.any(Blob), 'tax-audit-log-20261208-1015-chst.csv');
    });
    expect(await screen.findByText(/The export itself is now in the audit log/)).toBeTruthy();
  });

  it('explains a refused or withheld export in plain English', async () => {
    mocks.api.exportAuditLogs.mockRejectedValueOnce(new ApiError('Too many', 422, undefined, { code: 'audit_export_too_large', limit: 5000 }));
    renderPage('admin');
    await screen.findByRole('table', { name: 'Audit entries' });
    await userEvent.click(screen.getByRole('button', { name: 'Export JSON' }));
    expect(await screen.findByText('More than 5,000 entries match. Narrow the dates or filters, then export again.')).toBeTruthy();

    mocks.api.exportAuditLogs.mockRejectedValueOnce(new ApiError('Unavailable', 503, undefined, { code: 'tax_audit_unavailable' }));
    await userEvent.click(screen.getByRole('button', { name: 'Export CSV' }));
    expect(await screen.findByText(/couldn’t be recorded in the audit log, so it wasn’t downloaded/)).toBeTruthy();
    expect(mocks.saveBlob).not.toHaveBeenCalled();
  });
});
