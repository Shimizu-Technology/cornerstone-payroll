// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import { ApiError } from '@/services/api';
import type { TaxReturnSummary } from '@/services/tax-practice';
import { TaxReturns } from './TaxReturns';

const mocks = vi.hoisted(() => ({
  api: { listReturns: vi.fn(), listWorkflowStages: vi.fn(), getClient: vi.fn(), listClients: vi.fn(), createReturn: vi.fn() },
}));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks.api }));

const context = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'employee' as const };

const summary = (overrides: Partial<TaxReturnSummary> = {}): TaxReturnSummary => ({
  id: 71, tax_client_id: 5, client_display_name: 'Sample Taxpayer', tax_year: 2026, return_type: 'individual', form_type: '1040',
  jurisdiction: 'guam', due_on: '2027-04-15', stage: { id: 1, name: 'In Preparation', color: null, is_terminal: false },
  assigned_to: { id: 3, name: 'Example Preparer' }, filed_at: null, signature_status: 'requested', payment_status: 'unpaid',
  balance_due_cents: 25000, ...overrides,
});

function Where() {
  const location = useLocation();
  return <output data-testid="where">{location.pathname}{location.search}</output>;
}

function renderList(path = '/tax/returns') {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <TaxPracticeContextProvider value={context}>
        <Routes>
          <Route path="/tax/returns" element={<><TaxReturns /><Where /></>} />
          <Route path="/tax/returns/:returnId" element={<Where />} />
        </Routes>
      </TaxPracticeContextProvider>
    </MemoryRouter>,
  );
}

beforeEach(() => {
  vi.resetAllMocks();
  sessionStorage.clear();
  mocks.api.listReturns.mockResolvedValue({ items: [summary()], page: 1, perPage: 50, total: 1 });
  mocks.api.listWorkflowStages.mockResolvedValue([
    { id: 1, name: 'In Preparation', slug: 'in_preparation', description: null, color: null, position: 0, notify_client: false, is_active: true, requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none', platform_default_key: null },
  ]);
  mocks.api.listClients.mockResolvedValue({ items: [], page: 1, perPage: 8, total: 0 });
  mocks.api.getClient.mockResolvedValue({ id: 5, display_name: 'Sample Taxpayer' });
});
afterEach(cleanup);

describe('Returns pipeline', () => {
  it('reads every filter from the URL, so back and reload land on the same list', async () => {
    renderList('/tax/returns?year=2026&stage=1&type=notice&agency=guam&payment=unpaid&assigned=me&client=5&page=2');
    await screen.findByRole('table', { name: 'Returns' });
    expect(mocks.api.listReturns).toHaveBeenCalledWith({
      q: '', tax_year: 2026, tax_workflow_stage_id: 1, return_type: 'notice', jurisdiction: 'guam', payment_status: 'unpaid',
      assigned_to_id: 3, tax_client_id: 5, page: 2, per_page: 50,
    }, expect.any(AbortSignal));
    expect(sessionStorage.getItem('tax-practice:3:1:return-list-search')).toBe('?year=2026&stage=1&type=notice&agency=guam&payment=unpaid&assigned=me&client=5&page=2');
  });

  it('labels due dates as Guam time and keeps the table header and first column sticky', async () => {
    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    expect(within(table).getByText('Due (Guam, ChST)')).toBeTruthy();
    expect(within(table).getByText('Apr 15, 2027')).toBeTruthy();
    expect(table.className).toContain('[&_thead_th]:sticky');
    expect(within(table).getAllByRole('columnheader')[0].className).toContain('sticky');
    expect(within(table).getAllByRole('cell')[0].className).toContain('sticky');
  });

  it('changes a filter in the URL and clears back to page one', async () => {
    renderList('/tax/returns?page=3');
    await screen.findByRole('table', { name: 'Returns' });
    await userEvent.selectOptions(screen.getByLabelText('Type'), 'notice');
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/returns?type=notice'));
    await userEvent.click(screen.getByRole('radio', { name: 'Assigned to me' }));
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/returns?type=notice&assigned=me'));
    await userEvent.click(screen.getByRole('button', { name: /Clear filters/ }));
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/returns'));
  });

  it('links each return to its page and its client', async () => {
    mocks.api.getClient.mockResolvedValue({ id: 5, display_name: 'Sample Taxpayer' });
    renderList('/tax/returns?client=5');
    const links = await screen.findAllByRole('link', { name: /Sample Taxpayer/ });
    expect(links.some((link) => link.getAttribute('href') === '/tax/returns/71')).toBe(true);
    expect(links.some((link) => link.getAttribute('href') === '/tax/clients/5/returns')).toBe(true);
  });

  it('opens the new notice response form with the routing cue from the URL', async () => {
    renderList('/tax/returns?new=notice');
    const dialog = await screen.findByRole('dialog', { name: 'New notice response' });
    expect(within(dialog).getByRole('region', { name: 'Where this notice belongs' })).toBeTruthy();
    expect(within(dialog).getByLabelText('Kind of notice')).toBeTruthy();
  });

  it('keeps the new-return draft across a reload', async () => {
    const first = renderList('/tax/returns?new=return');
    const dialog = await screen.findByRole('dialog', { name: 'New tax return' });
    await userEvent.type(within(dialog).getByLabelText('Form (optional)'), '1040');
    first.unmount();
    renderList('/tax/returns?new=return');
    const restored = await screen.findByRole('dialog', { name: 'New tax return' });
    expect(within(restored).getByText(/We kept the return you were creating/)).toBeTruthy();
    expect((within(restored).getByLabelText('Form (optional)') as HTMLInputElement).value).toBe('1040');
  });

  it('never carries one client’s saved draft over to another client', async () => {
    sessionStorage.setItem('tax-practice:3:1:new-return-draft', JSON.stringify({
      tax_client_id: 4, client_name: 'Other Sample Client', tax_year: '2024', return_type: 'notice', form_type: '1120',
      notes: 'Private note about client A', notice_number: 'CP-A-001', payroll_notice_reference: 'AGENCY-A-7',
    }));
    renderList('/tax/returns?client=5&new=return');
    const dialog = await screen.findByRole('dialog', { name: 'New tax return' });
    expect(within(dialog).queryByText(/We kept the return you were creating/)).toBeNull();
    expect(await within(dialog).findByText('Sample Taxpayer')).toBeTruthy();
    expect((within(dialog).getByLabelText('Form (optional)') as HTMLInputElement).value).toBe('');
    expect((within(dialog).getByLabelText('Notes for your team (optional)') as HTMLTextAreaElement).value).toBe('');
    expect((within(dialog).getByLabelText('Tax year') as HTMLInputElement).value).not.toBe('2024');
    expect(within(dialog).queryByLabelText('Notice number (optional)')).toBeNull();
    expect(sessionStorage.getItem('tax-practice:3:1:new-return-draft') ?? '').not.toContain('client A');
  });

  it('keeps a saved draft for the same client', async () => {
    sessionStorage.setItem('tax-practice:3:1:new-return-draft', JSON.stringify({ tax_client_id: 5, client_name: 'Sample Taxpayer', form_type: '1040-SR' }));
    renderList('/tax/returns?client=5&new=return');
    const dialog = await screen.findByRole('dialog', { name: 'New tax return' });
    expect(within(dialog).getByText(/We kept the return you were creating/)).toBeTruthy();
    expect((within(dialog).getByLabelText('Form (optional)') as HTMLInputElement).value).toBe('1040-SR');
  });

  it('asks for the client before creating, and explains a duplicate return plainly', async () => {
    mocks.api.listClients.mockResolvedValue({ items: [{ id: 5, display_name: 'Sample Taxpayer' }], page: 1, perPage: 8, total: 1 });
    mocks.api.createReturn.mockRejectedValue(new ApiError('Validation failed', 422, undefined, { code: 'tax_return_duplicate' }));
    renderList('/tax/returns?new=return');
    const dialog = await screen.findByRole('dialog', { name: 'New tax return' });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Create return' }));
    expect(await within(dialog).findByText('Choose the client this return is for.')).toBeTruthy();
    await userEvent.click(await within(dialog).findByRole('button', { name: 'Sample Taxpayer' }));
    await userEvent.clear(within(dialog).getByLabelText('Tax year'));
    await userEvent.type(within(dialog).getByLabelText('Tax year'), '2026');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Create return' }));
    expect(await within(dialog).findByText(/already has a 2026 individual return/)).toBeTruthy();
    expect(mocks.api.createReturn).toHaveBeenCalledWith(expect.objectContaining({ tax_client_id: 5, tax_year: 2026, return_type: 'individual', jurisdiction: 'guam' }));
  });

  it('explains a failed load with a way to try again', async () => {
    mocks.api.listReturns.mockRejectedValue(new ApiError('Offline', 0));
    renderList();
    expect(await screen.findByText(/Returns couldn’t be loaded/)).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Try again' })).toBeTruthy();
  });
});
