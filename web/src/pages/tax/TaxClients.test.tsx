// @vitest-environment jsdom

import { act, cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import { clientListReturnKey, clientListReturnPath, newClientDraftKey } from '@/lib/tax-practice';
import type { TaxClientSummary } from '@/services/tax-practice';
import { TaxClients } from './TaxClients';

const mocks = vi.hoisted(() => ({ listClients: vi.fn(), createClient: vi.fn(), listReturns: vi.fn() }));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks }));

const context = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'admin' as const };

const client = (overrides: Partial<TaxClientSummary> = {}): TaxClientSummary => ({
  id: 11, client_type: 'individual', display_name: 'Sample Taxpayer', first_name: 'Sample', last_name: 'Taxpayer', business_name: null,
  email: 'sample@example.com', phone: null, filing_status: 'single', system_kind: null, internal: false, archived: false,
  archived_at: null, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-02T00:00:00Z', ...overrides,
});

function Where() {
  const location = useLocation();
  return <p data-testid="where">{`${location.pathname}${location.search}`}</p>;
}

function renderList(path = '/tax/clients', role: 'admin' | 'employee' = 'admin', userId = 3) {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <TaxPracticeContextProvider value={{ ...context, tax_role: role, user_id: userId }}>
        <Routes>
          <Route path="/tax/clients" element={<><TaxClients /><Where /></>} />
          <Route path="/tax/clients/:clientId" element={<Where />} />
        </Routes>
      </TaxPracticeContextProvider>
    </MemoryRouter>,
  );
}

beforeEach(() => {
  vi.resetAllMocks();
  sessionStorage.clear();
  mocks.listClients.mockResolvedValue({ items: [client(), client({ id: 12, client_type: 'business', display_name: 'Example Trading LLC', business_name: 'Example Trading LLC', first_name: null, last_name: null, filing_status: null })], page: 1, perPage: 50, total: 2 });
  mocks.listReturns.mockResolvedValue({ items: [], page: 1, perPage: 100, total: 0 });
});
afterEach(cleanup);

describe('Tax client list', () => {
  it('reads search, type, status and page from the URL so back and reload keep them', async () => {
    renderList('/tax/clients?q=sample&type=business&status=archived&page=2');
    await screen.findAllByText('Example Trading LLC');
    expect(mocks.listClients).toHaveBeenCalledWith(
      { q: 'sample', client_type: 'business', archived: 'archived', page: 2, per_page: 50 }, expect.any(AbortSignal));
    expect((screen.getByRole('searchbox', { name: 'Search clients' }) as HTMLInputElement).value).toBe('sample');
    expect(screen.getByRole('button', { name: 'Archived' }).getAttribute('aria-pressed')).toBe('true');
    expect(screen.getByLabelText('1 active')).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: /More filters/ }));
    expect((screen.getByLabelText('Client type') as HTMLSelectElement).value).toBe('business');
    expect(sessionStorage.getItem(clientListReturnKey(context))).toBe('?q=sample&type=business&status=archived&page=2');
    expect(clientListReturnPath(context)).toBe('/tax/clients?q=sample&type=business&status=archived&page=2');
  });

  it('writes filter changes to the URL and resets the page', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    try {
      renderList('/tax/clients?page=3');
      await screen.findAllByText('Sample Taxpayer');
      await user.click(screen.getByRole('button', { name: /More filters/ }));
      await user.selectOptions(screen.getByLabelText('Client type'), 'individual');
      await waitFor(() => {
        expect(screen.getByTestId('where').textContent).toBe('/tax/clients?type=individual');
        expect(mocks.listClients).toHaveBeenLastCalledWith(expect.objectContaining({ q: '', client_type: 'individual', page: 1 }), expect.any(AbortSignal));
      });
      await user.type(screen.getByRole('searchbox', { name: 'Search clients' }), 'tax');
      await act(async () => {
        vi.advanceTimersByTime(300);
      });
      await waitFor(() => {
        expect(screen.getByTestId('where').textContent).toBe('/tax/clients?type=individual&q=tax');
        expect(mocks.listClients).toHaveBeenLastCalledWith(expect.objectContaining({ q: 'tax', client_type: 'individual', page: 1 }), expect.any(AbortSignal));
      });
    } finally {
      vi.useRealTimers();
    }
  });

  it('never searches for a tax number or puts one in the address, and says why', async () => {
    renderList('/tax/clients?status=archived');
    await screen.findAllByText('Sample Taxpayer');
    await userEvent.type(screen.getByRole('searchbox', { name: 'Search clients' }), '12-3456789');
    expect(await screen.findByText('You can’t search by tax number. Use a name, phone or letter number.')).toBeTruthy();
    await act(async () => { await new Promise((resolve) => { setTimeout(resolve, 350); }); });
    expect(screen.getByTestId('where').textContent).toBe('/tax/clients?status=archived');
    expect(mocks.listClients.mock.calls.every(([filters]) => !/\d/.test(filters.q))).toBe(true);
  });

  it('links each client to its own page, uses the updated search placeholder, and shows the Latest return stage badge from the server', async () => {
    mocks.listClients.mockResolvedValue({
      items: [
        client({
          archived: true,
          latest_return: {
            id: 71, tax_year: 2026, return_type: 'individual', due_on: '2026-04-15', late: true,
            stage: { id: 2, name: 'In Review', slug: 'in_review', color: null, is_terminal: false, portal_action_kind: 'none' },
          },
        }),
        client({ id: 13, display_name: 'Internal firm work', internal: true, client_type: 'business', latest_return: null }),
      ],
      page: 1, perPage: 50, total: 2,
    });
    renderList();
    expect(screen.getByPlaceholderText('Search by name, business, email or phone')).toBeTruthy();
    const table = await screen.findByRole('table', { name: 'Tax clients' });
    expect(within(table).getByRole('columnheader', { name: 'Latest return' })).toBeTruthy();
    expect(await within(table).findByText('In Review')).toBeTruthy();
    expect(within(table).getByText('Late')).toBeTruthy();
    expect(within(table).getByRole('link', { name: /2026/ }).getAttribute('href')).toBe('/tax/returns/71');
    // The list never loads returns to work out each client's status.
    expect(mocks.listReturns).not.toHaveBeenCalled();
    expect(within(table).getByRole('link', { name: /Sample Taxpayer/ }).getAttribute('href')).toBe('/tax/clients/11');
    expect(within(table).getByText('Archived')).toBeTruthy();
    expect(within(table).getByText('Firm’s own work')).toBeTruthy();
  });

  it('separates a first-run empty list from a search with no matches', async () => {
    mocks.listClients.mockResolvedValue({ items: [], page: 1, perPage: 50, total: 0 });
    const first = renderList();
    expect(await screen.findByRole('heading', { name: 'No tax clients yet' })).toBeTruthy();
    expect(screen.getAllByRole('button', { name: /Import from a spreadsheet/ }).length).toBe(1);
    first.unmount();
    renderList('/tax/clients?q=nobody');
    expect(await screen.findByRole('heading', { name: 'No clients match' })).toBeTruthy();
    await userEvent.click(screen.getAllByRole('button', { name: /Clear filters/ })[0]);
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/clients'));
  });

  it('hides the spreadsheet import from Tax staff', async () => {
    renderList('/tax/clients', 'employee');
    await screen.findAllByText('Sample Taxpayer');
    expect(screen.queryByRole('link', { name: /Import from a spreadsheet/ })).toBeNull();
  });

  it('offers page 1 when the page in the URL is past the end of the list', async () => {
    mocks.listClients.mockResolvedValue({ items: [], page: 9, perPage: 50, total: 2 });
    renderList('/tax/clients?page=9');
    expect(await screen.findByRole('heading', { name: 'This page is past the end of the list' })).toBeTruthy();
    expect(screen.queryByRole('heading', { name: 'No tax clients yet' })).toBeNull();
    await userEvent.click(screen.getByRole('button', { name: 'Back to page 1' }));
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/clients'));
  });

  it('offers a retry when the list fails to load', async () => {
    mocks.listClients.mockRejectedValueOnce(new Error('offline'));
    renderList();
    expect(await screen.findByText(/couldn’t be loaded/)).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findAllByText('Sample Taxpayer')).toBeTruthy();
  });
});

describe('Adding a tax client', () => {
  it('opens from the URL, checks required names, and saves once even when tapped twice', async () => {
    let resolve: (value: unknown) => void = () => undefined;
    mocks.createClient.mockReturnValue(new Promise((done) => { resolve = done; }));
    renderList('/tax/clients?new=1');
    const dialog = await screen.findByRole('dialog', { name: 'Add a tax client' });
    expect(within(dialog).getByText(/doesn’t keep Social Security numbers. Enter the number in your tax software/)).toBeTruthy();
    await userEvent.click(within(dialog).getByRole('button', { name: 'Add client' }));
    expect(within(dialog).getByText('Enter a first name.')).toBeTruthy();
    expect(mocks.createClient).not.toHaveBeenCalled();

    await userEvent.type(within(dialog).getByLabelText('First name'), 'Sample');
    await userEvent.type(within(dialog).getByLabelText('Last name'), 'Taxpayer');
    const save = within(dialog).getByRole('button', { name: 'Add client' });
    await userEvent.click(save);
    await userEvent.click(save);
    expect(mocks.createClient).toHaveBeenCalledTimes(1);
    expect(mocks.createClient.mock.calls[0][0]).toMatchObject({ client_type: 'individual', first_name: 'Sample', last_name: 'Taxpayer', notification_preference: 'email', is_new_client: true });
    expect(mocks.createClient.mock.calls[0][0]).not.toHaveProperty('bank_account_number');
    resolve({ ...client({ id: 21 }), contacts: [], dependents: [], service_types: [] });
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/clients/21'));
    expect(sessionStorage.getItem(newClientDraftKey(context))).toBeNull();
  });

  it('keeps an unsaved draft across a reload and lets the user discard it', async () => {
    const first = renderList('/tax/clients?new=1');
    const dialog = await screen.findByRole('dialog', { name: 'Add a tax client' });
    await userEvent.click(within(dialog).getByRole('radio', { name: 'Business' }));
    await userEvent.type(within(dialog).getByLabelText('Business name'), 'Example Trading LLC');
    first.unmount();

    renderList('/tax/clients?new=1');
    const restored = await screen.findByRole('dialog', { name: 'Add a tax client' });
    expect(within(restored).getByText(/We kept the client you were adding/)).toBeTruthy();
    expect((within(restored).getByLabelText('Business name') as HTMLInputElement).value).toBe('Example Trading LLC');
    await userEvent.click(within(restored).getByRole('button', { name: 'Discard draft' }));
    expect(sessionStorage.getItem(newClientDraftKey(context))).toBeNull();
    expect(within(restored).getByRole('radio', { name: 'Individual' }).getAttribute('aria-checked')).toBe('true');
  });

  it('never shows one user’s draft to another user on the same computer', async () => {
    const first = renderList('/tax/clients?new=1');
    const dialog = await screen.findByRole('dialog', { name: 'Add a tax client' });
    await userEvent.type(within(dialog).getByLabelText('First name'), 'Sample');
    first.unmount();

    renderList('/tax/clients?new=1', 'admin', 9);
    const other = await screen.findByRole('dialog', { name: 'Add a tax client' });
    expect(within(other).queryByText(/We kept the client you were adding/)).toBeNull();
    expect((within(other).getByLabelText('First name') as HTMLInputElement).value).toBe('');
  });

  it('shows the server’s field errors in plain words and saves nothing', async () => {
    const { ApiError } = await import('@/services/api');
    mocks.createClient.mockRejectedValue(new ApiError('Validation failed', 422, undefined, { error: 'Validation failed', errors: ['Email is invalid'] }));
    renderList('/tax/clients?new=1');
    const dialog = await screen.findByRole('dialog', { name: 'Add a tax client' });
    await userEvent.type(within(dialog).getByLabelText('First name'), 'Sample');
    await userEvent.type(within(dialog).getByLabelText('Last name'), 'Taxpayer');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Add client' }));
    expect(await within(dialog).findByText('Email is invalid. Nothing was saved.')).toBeTruthy();
  });
});
