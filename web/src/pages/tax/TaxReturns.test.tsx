// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import { ApiError } from '@/services/api';
import type { TaxReturnSummary } from '@/services/tax-practice';
import { TaxReturns } from './TaxReturns';

const mocks = vi.hoisted(() => ({
  api: {
    listReturns: vi.fn(), listWorkflowStages: vi.fn(), getClient: vi.fn(), listClients: vi.fn(), createReturn: vi.fn(),
    updateReturn: vi.fn(), transitionReturn: vi.fn(), listStaffMembers: vi.fn(), bulkUpdateReturns: vi.fn(), getBulkRun: vi.fn(),
  },
}));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks.api }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: null }) }));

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
          <Route path="/tax/returns/:returnId/:tab?" element={<Where />} />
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
    { id: 2, name: 'In Review', slug: 'in_review', description: null, color: null, position: 10, notify_client: false, is_active: true, requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none', platform_default_key: 'in_review' },
    { id: 3, name: 'Filing', slug: 'filing', description: null, color: null, position: 20, notify_client: false, is_active: true, requires_signature_before_entry: true, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none', platform_default_key: 'filing' },
    { id: 4, name: 'Complete', slug: 'complete', description: null, color: null, position: 30, notify_client: false, is_active: true, requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: true, portal_action_kind: 'none', platform_default_key: 'complete' },
  ]);
  mocks.api.listClients.mockResolvedValue({ items: [], page: 1, perPage: 8, total: 0 });
  mocks.api.getClient.mockResolvedValue({ id: 5, display_name: 'Sample Taxpayer' });
});
afterEach(cleanup);

// The list reloads from the server after an inline edit: make the server keep it.
function serverNowHas(...items: TaxReturnSummary[]): void {
  mocks.api.listReturns.mockResolvedValue({ items, page: 1, perPage: 50, total: items.length });
}

describe('Returns pipeline', () => {
  it('reads every filter from the URL, so back and reload land on the same list', async () => {
    renderList('/tax/returns?year=2026&stage=1&type=notice&agency=guam&payment=unpaid&assigned=me&client=5&state=all&page=2');
    await screen.findByRole('table', { name: 'Returns' });
    expect(mocks.api.listReturns).toHaveBeenCalledWith({
      tax_year: 2026, tax_workflow_stage_id: 1, return_type: 'notice', jurisdiction: 'guam', payment_status: 'unpaid',
      assigned_to_id: 3, tax_client_id: 5, state: 'all', page: 2, per_page: 50,
    }, expect.any(AbortSignal));
    expect(sessionStorage.getItem('tax-practice:3:1:return-list-search')).toBe('?year=2026&stage=1&type=notice&agency=guam&payment=unpaid&assigned=me&client=5&state=all&page=2');
  });

  it('mentions Guam time once in the subtitle, keeps the table header clean and sticky', async () => {
    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    expect(screen.getByText(/All dates and times are Guam time\./)).toBeTruthy();
    expect(within(table).getByRole('columnheader', { name: 'Due' })).toBeTruthy();
    expect(within(table).getByText('Apr 15, 2027')).toBeTruthy();
    expect(document.body.textContent).not.toContain('ChST');
    expect(table.className).toContain('[&_thead_th]:sticky');
    expect(within(table).getAllByRole('columnheader')[0].className).toContain('sticky');
    expect(within(table).getAllByRole('cell')[0].className).toContain('sticky');
  });

  it('changes a filter in the URL and clears back to page one', async () => {
    renderList('/tax/returns?state=all&page=3');
    await screen.findByRole('table', { name: 'Returns' });
    // The six dropdowns sit behind More filters so the chip row stays one line on a phone.
    expect(screen.queryByLabelText('Type')).toBeNull();
    await userEvent.click(screen.getByRole('button', { name: /More filters/ }));
    await userEvent.selectOptions(screen.getByLabelText('Type'), 'notice');
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/returns?state=all&type=notice'));
    await userEvent.click(screen.getByRole('button', { name: 'Assigned to me' }));
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/returns?state=all&type=notice&assigned=me'));
    await userEvent.click(screen.getByRole('button', { name: /More filters/ }));
    expect(screen.getByLabelText('1 active')).toBeTruthy();
    expect(screen.getByRole('group', { name: 'Quick return filters' }).className).toContain('flex-nowrap');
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

  it('opens Documents after creating a notice response so staff can read the letter before setting its due date', async () => {
    mocks.api.createReturn.mockResolvedValue(summary({ return_type: 'notice', due_on: null }));
    renderList('/tax/returns?new=notice&client=5');
    const dialog = await screen.findByRole('dialog', { name: 'New notice response' });
    expect(within(dialog).queryByLabelText('Due date')).toBeNull();
    await userEvent.click(within(dialog).getByRole('button', { name: 'Create notice response' }));
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/returns/71/documents'));
    expect(mocks.api.createReturn).toHaveBeenCalledWith(expect.objectContaining({ return_type: 'notice', due_on: null }));
  });

  it('keeps the due date already entered before switching a new return to a notice', async () => {
    mocks.api.createReturn.mockResolvedValue(summary({ return_type: 'notice', due_on: '2027-04-15' }));
    renderList('/tax/returns?new=return&client=5');
    const dialog = await screen.findByRole('dialog', { name: 'New tax return' });
    fireEvent.change(within(dialog).getByLabelText('Due date'), { target: { value: '2027-04-15' } });
    await userEvent.selectOptions(within(dialog).getByLabelText('Type'), 'notice');
    expect(within(dialog).getByText(/keep the due date you entered/)).toBeTruthy();
    await userEvent.click(within(dialog).getByRole('button', { name: 'Create notice response' }));
    expect(mocks.api.createReturn).toHaveBeenCalledWith(expect.objectContaining({ return_type: 'notice', due_on: '2027-04-15' }));
  });

  it('titles the dialog New notice response even when a saved return draft is restored', async () => {
    sessionStorage.setItem('tax-practice:3:1:new-return-draft', JSON.stringify({ return_type: 'individual', form_type: '1040' }));
    renderList('/tax/returns?new=notice');
    const dialog = await screen.findByRole('dialog', { name: 'New notice response' });
    expect(within(dialog).getByLabelText('Kind of notice')).toBeTruthy();
    expect(screen.queryByRole('dialog', { name: 'New tax return' })).toBeNull();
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

  it('supports 1-click inline Stage and Preparer edits and reverts cleanly if signature gate refuses', async () => {
    const inReview = { id: 2, name: 'In Review', color: null, is_terminal: false };
    mocks.api.transitionReturn
      .mockImplementationOnce(async () => {
        serverNowHas(summary({ stage: inReview, reviewed_by: { id: 4, name: 'Example Checker' } }));
        return { ...summary(), stage: inReview };
      })
      .mockRejectedValueOnce(new ApiError('Signature required', 422, undefined, { code: 'signature_required_before_filing' }));
    mocks.api.updateReturn.mockImplementation(async () => {
      serverNowHas(summary({ stage: inReview, assigned_to: null, reviewed_by: { id: 4, name: 'Example Checker' } }));
      return { ...summary(), assigned_to: null };
    });
    mocks.api.listReturns.mockResolvedValue({ items: [summary({ reviewed_by: { id: 4, name: 'Example Checker' } })], page: 1, perPage: 50, total: 1 });

    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    const stageSelect = within(table).getByLabelText('Stage for Sample Taxpayer 2026') as HTMLSelectElement;
    expect(stageSelect.value).toBe('1');

    await userEvent.selectOptions(stageSelect, '2');
    await waitFor(() => expect(mocks.api.transitionReturn).toHaveBeenCalledWith(71, 2));
    expect(stageSelect.value).toBe('2');

    // Moving to Filing without signature is refused and select reverts cleanly to stage 2
    await userEvent.selectOptions(stageSelect, '3');
    expect(await screen.findByText(/needs the taxpayer’s signature marked Signed or Waived before moving to Filing/)).toBeTruthy();
    expect(stageSelect.value).toBe('2');

    const preparerSelect = within(table).getByLabelText('Preparer for Sample Taxpayer 2026') as HTMLSelectElement;
    await userEvent.selectOptions(preparerSelect, '');
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, { assigned_to_id: null }));
    expect(preparerSelect.value).toBe('');
  });

  it('sends Waiting for my review, Late and Finished to the server, and hides finished returns by default', async () => {
    const lateReview = summary({ id: 71, client_display_name: 'Late Review Client', due_on: '2025-04-15', stage: { id: 2, name: 'In Review', slug: 'in_review', color: null, is_terminal: false }, reviewed_by: { id: 3, name: 'Sample Checker' } });
    const onTrack = summary({ id: 72, client_display_name: 'On Track Client', due_on: '2029-04-15', stage: { id: 1, name: 'In Preparation', slug: 'in_preparation', color: null, is_terminal: false }, reviewed_by: { id: 9, name: 'Other Checker' } });
    const complete = summary({ id: 73, client_display_name: 'Complete Client', due_on: '2025-04-15', stage: { id: 4, name: 'Complete', slug: 'complete', color: null, is_terminal: true } });
    mocks.api.listReturns.mockImplementation((filters: { state?: string; review?: string; per_page?: number }) => {
      const items = filters.state === 'finished' ? [complete] : filters.review === 'me' ? [lateReview] : [lateReview, onTrack];
      return Promise.resolve({ items, page: 1, perPage: filters.per_page ?? 50, total: items.length });
    });
    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    expect(mocks.api.listReturns).toHaveBeenCalledWith(expect.objectContaining({ state: 'open', page: 1, per_page: 50 }), expect.any(AbortSignal));
    expect(within(table).queryByText('Complete Client')).toBeNull();
    expect(within(table).getByText('Late Review Client')).toBeTruthy();
    expect(within(table).getByText('Late')).toBeTruthy();
    expect(await screen.findByRole('button', { name: 'Show 1 finished' })).toBeTruthy();

    await userEvent.click(screen.getByRole('button', { name: /Waiting for my review/ }));
    await waitFor(() => expect(within(table).queryByText('On Track Client')).toBeNull());
    expect(mocks.api.listReturns).toHaveBeenCalledWith(expect.objectContaining({ state: 'open', review: 'me' }), expect.any(AbortSignal));

    await userEvent.click(screen.getByRole('button', { name: /Clear filters/ }));
    await userEvent.click(screen.getByRole('button', { name: 'Finished' }));
    await waitFor(() => expect(within(screen.getByRole('table', { name: 'Returns' })).getByText('Complete Client')).toBeTruthy());
    expect(within(screen.getByRole('table', { name: 'Returns' })).queryByText('On Track Client')).toBeNull();
  });

  it('allows setting Reviewer right when creating a new return', async () => {
    mocks.api.listClients.mockResolvedValue({ items: [{ id: 5, display_name: 'Sample Taxpayer' }], page: 1, perPage: 8, total: 1 });
    mocks.api.createReturn.mockResolvedValue(summary({ id: 99 }));
    renderList('/tax/returns?new=return');
    const dialog = await screen.findByRole('dialog', { name: 'New tax return' });
    await userEvent.click(await within(dialog).findByRole('button', { name: 'Sample Taxpayer' }));
    await userEvent.selectOptions(within(dialog).getByLabelText('Reviewer'), '3');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Create return' }));
    await waitFor(() => expect(mocks.api.createReturn).toHaveBeenCalledWith(expect.objectContaining({
      tax_client_id: 5, reviewed_by_id: 3,
    })));
  });

  it('pages past 1,000 returns with the server’s total, one request per page', async () => {
    const items = Array.from({ length: 50 }, (_, index) => summary({ id: 1000 + index, client_display_name: `Late Client ${index}`, due_on: '2025-04-15' }));
    mocks.api.listReturns.mockResolvedValue({ items, page: 2, perPage: 50, total: 1240 });

    renderList('/tax/returns?due=late&review=me&page=2');
    const table = await screen.findByRole('table', { name: 'Returns' });
    expect(within(table).getByText('Late Client 0')).toBeTruthy();
    expect(screen.getByText('51–100 of 1240')).toBeTruthy();
    expect(mocks.api.listReturns).toHaveBeenCalledTimes(1);
    expect(mocks.api.listReturns).toHaveBeenCalledWith(
      expect.objectContaining({ due: 'late', review: 'me', state: 'open', page: 2, per_page: 50 }), expect.any(AbortSignal),
    );
  });

  it('changes the chosen returns in one bulk request and lists the ones that couldn’t change', async () => {
    mocks.api.listReturns.mockResolvedValue({
      items: [summary({ id: 71, client_display_name: 'First Taxpayer' }), summary({ id: 72, client_display_name: 'Second Taxpayer' })],
      page: 1, perPage: 50, total: 2,
    });
    mocks.api.listStaffMembers.mockResolvedValue([{ id: 3, name: 'Example Preparer' }, { id: 8, name: 'Colleague Checker' }]);
    mocks.api.bulkUpdateReturns.mockResolvedValue({
      status: 'done', bulk_action: 'move_stage', total: 2, processed: 2, changed: 1, unchanged: 0, failed: 1,
      results: [
        { id: 71, outcome: 'changed' },
        { id: 72, outcome: 'failed', code: 'signature_required_before_filing', message: 'Needs the taxpayer’s signature marked Signed or Waived first.' },
      ],
    });
    renderList('/tax/returns?state=all');
    const table = await screen.findByRole('table', { name: 'Returns' });
    await userEvent.click(within(table).getByLabelText(/^Select First Taxpayer 2026/));
    await userEvent.click(within(table).getByLabelText(/^Select Second Taxpayer 2026/));
    const bar = screen.getByRole('region', { name: 'Change selected returns' });
    expect(within(bar).getByText('Selected 2 of 2')).toBeTruthy();

    await userEvent.selectOptions(within(bar).getByLabelText('Change'), 'move_stage');
    await userEvent.selectOptions(within(bar).getByLabelText('Stage'), '3');
    await userEvent.click(within(bar).getByRole('button', { name: 'Apply to 2' }));

    await waitFor(() => expect(mocks.api.bulkUpdateReturns).toHaveBeenCalledWith('move_stage', '3', { ids: [71, 72] }));
    expect(await screen.findByText('Move to Filing: 1 changed, 1 couldn’t change.')).toBeTruthy();
    const failures = screen.getByRole('list', { name: 'Returns that couldn’t change' });
    expect(within(failures).getByRole('link', { name: /^Second Taxpayer 2026/ }).getAttribute('href')).toBe('/tax/returns/72');
    expect(failures.textContent).toContain('Signed or Waived');
    expect(screen.queryByRole('region', { name: 'Change selected returns' })).toBeNull();
  });

  it('selects every matching return after a confirmation and follows a queued change to the end', async () => {
    const items = Array.from({ length: 50 }, (_, index) => summary({ id: 2000 + index, client_display_name: `Open Client ${index}` }));
    mocks.api.listReturns.mockResolvedValue({ items, page: 1, perPage: 50, total: 1240 });
    mocks.api.bulkUpdateReturns.mockResolvedValue({
      token: 'a'.repeat(32), status: 'queued', bulk_action: 'set_priority', total: 1240, processed: 0, changed: 0, unchanged: 0, failed: 0, results: [],
    });
    mocks.api.getBulkRun.mockResolvedValue({
      token: 'a'.repeat(32), status: 'done', bulk_action: 'set_priority', total: 1240, processed: 1240, changed: 1240, unchanged: 0, failed: 0, results: [],
    });
    renderList('/tax/returns?year=2026');
    const table = await screen.findByRole('table', { name: 'Returns' });
    await userEvent.click(within(table).getByLabelText('Select every return on this page'));
    const bar = screen.getByRole('region', { name: 'Change selected returns' });
    expect(within(bar).getByText('Selected 50 of 1240')).toBeTruthy();
    await userEvent.click(within(bar).getByRole('button', { name: 'Select all 1240' }));
    expect(within(bar).getByText('All 1240 selected')).toBeTruthy();

    await userEvent.selectOptions(within(bar).getByLabelText('Change'), 'set_priority');
    await userEvent.selectOptions(within(bar).getByLabelText('Priority'), 'urgent');
    await userEvent.click(within(bar).getByRole('button', { name: 'Apply to 1240' }));
    const dialog = await screen.findByRole('dialog', { name: 'Change 1240 returns?' });
    expect(mocks.api.bulkUpdateReturns).not.toHaveBeenCalled();
    await userEvent.click(within(dialog).getByRole('button', { name: 'Change 1240' }));

    await waitFor(() => expect(mocks.api.bulkUpdateReturns).toHaveBeenCalledWith('set_priority', 'urgent', {
      filters: expect.objectContaining({ tax_year: 2026, state: 'open' }), expected_total: 1240,
    }));
    expect(await screen.findByText('Set priority to Urgent: 1240 changed.', undefined, { timeout: 4000 })).toBeTruthy();
    expect(mocks.api.getBulkRun).toHaveBeenCalledWith('a'.repeat(32), expect.any(AbortSignal));
  });

  it('keeps every row checked on any page while all matching are selected, and never inverts a tap', async () => {
    const items = Array.from({ length: 50 }, (_, index) => summary({ id: 3000 + index, client_display_name: `Page Two ${index}` }));
    mocks.api.listReturns.mockResolvedValue({ items, page: 2, perPage: 50, total: 1240 });
    renderList('/tax/returns?page=2');
    const table = await screen.findByRole('table', { name: 'Returns' });
    await userEvent.click(within(table).getByLabelText('Select every return on this page'));
    const bar = screen.getByRole('region', { name: 'Change selected returns' });
    await userEvent.click(within(bar).getByRole('button', { name: 'Select all 1240' }));
    const pageBox = within(table).getByLabelText('Select every return on this page') as HTMLInputElement;
    expect(pageBox.checked).toBe(true);
    expect(pageBox.indeterminate).toBe(false);
    const row = within(table).getByLabelText(/^Select Page Two 3 /) as HTMLInputElement;
    expect(row.checked).toBe(true);

    await userEvent.click(row);
    expect((within(table).getByLabelText(/^Select Page Two 3 /) as HTMLInputElement).checked).toBe(false);
    expect((within(table).getByLabelText(/^Select Page Two 4 /) as HTMLInputElement).checked).toBe(true);
    expect(within(bar).getByText('Selected 49 of 1240')).toBeTruthy();
    expect(screen.getByText('Now only the returns on this page are selected.')).toBeTruthy();
  });

  it('gives each checkbox its own name, even for two returns of the same client and year', async () => {
    mocks.api.listReturns.mockResolvedValue({
      items: [summary({ id: 71 }), summary({ id: 72, return_type: 'business', form_type: '1120' })], page: 1, perPage: 50, total: 2,
    });
    renderList('/tax/returns');
    const table = await screen.findByRole('table', { name: 'Returns' });
    const names = within(table).getAllByRole('checkbox').map((box) => box.getAttribute('aria-label'));
    expect(new Set(names).size).toBe(names.length);
  });

  it('locks selection while a new list loads', async () => {
    let finishLoad: (value: unknown) => void = () => undefined;
    mocks.api.listReturns.mockImplementation((filters: { due?: string }) => (filters.due === 'late'
      ? new Promise((resolve) => { finishLoad = resolve; })
      : Promise.resolve({ items: [summary()], page: 1, perPage: 50, total: 1 })));
    renderList('/tax/returns');
    const table = await screen.findByRole('table', { name: 'Returns' });
    await userEvent.click(within(table).getByLabelText(/^Select Sample Taxpayer 2026/));
    expect(screen.getByRole('region', { name: 'Change selected returns' })).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Late' }));
    // The filters changed: the old selection is gone and nothing can be picked until the new rows arrive.
    expect(screen.queryByRole('region', { name: 'Change selected returns' })).toBeNull();
    expect((within(table).getByLabelText(/^Select Sample Taxpayer 2026/) as HTMLInputElement).disabled).toBe(true);
    await act(async () => { finishLoad({ items: [summary()], page: 1, perPage: 50, total: 1 }); });
    await waitFor(() => expect((within(table).getByLabelText(/^Select Sample Taxpayer 2026/) as HTMLInputElement).disabled).toBe(false));
  });

  it('says the result is unconfirmed, not that nothing changed, when following a queued change fails', async () => {
    const items = Array.from({ length: 50 }, (_, index) => summary({ id: 4000 + index, client_display_name: `Queued ${index}` }));
    mocks.api.listReturns.mockResolvedValue({ items, page: 1, perPage: 50, total: 1240 });
    mocks.api.bulkUpdateReturns.mockResolvedValue({
      token: 'b'.repeat(32), status: 'queued', bulk_action: 'set_priority', total: 1240, processed: 0, changed: 0, unchanged: 0, failed: 0, results: [],
    });
    mocks.api.getBulkRun.mockRejectedValueOnce(new ApiError('Network down', 0)).mockResolvedValueOnce({
      token: 'b'.repeat(32), status: 'done', bulk_action: 'set_priority', total: 1240, processed: 1240, changed: 1240, unchanged: 0, failed: 0, results: [], remaining_ids: [],
    });
    renderList('/tax/returns');
    const table = await screen.findByRole('table', { name: 'Returns' });
    await userEvent.click(within(table).getByLabelText('Select every return on this page'));
    const bar = screen.getByRole('region', { name: 'Change selected returns' });
    await userEvent.click(within(bar).getByRole('button', { name: 'Select all 1240' }));
    await userEvent.selectOptions(within(bar).getByLabelText('Change'), 'set_priority');
    await userEvent.selectOptions(within(bar).getByLabelText('Priority'), 'urgent');
    await userEvent.click(within(bar).getByRole('button', { name: 'Apply to 1240' }));
    await userEvent.click(within(await screen.findByRole('dialog', { name: 'Change 1240 returns?' })).getByRole('button', { name: 'Change 1240' }));

    expect(await screen.findByText(/We couldn’t confirm the result\. It may still be running in the background/, undefined, { timeout: 4000 })).toBeTruthy();
    expect(screen.queryByText(/Nothing was changed/)).toBeNull();
    // The first run may still be going: no second change can start, and the report stays.
    expect(screen.queryByRole('button', { name: 'Dismiss' })).toBeNull();
    await userEvent.click(within(table).getByLabelText(/^Select Queued 1 /));
    const lockedBar = screen.getByRole('region', { name: 'Change selected returns' });
    expect(within(lockedBar).getByText('Check on your earlier change before starting another.')).toBeTruthy();
    expect((within(lockedBar).getByLabelText('Change') as HTMLSelectElement).disabled).toBe(true);
    expect(mocks.api.bulkUpdateReturns).toHaveBeenCalledTimes(1);

    await userEvent.click(screen.getByRole('button', { name: 'Check again' }));
    expect(await screen.findByText('Set priority to Urgent: 1240 changed.')).toBeTruthy();
    // Once the check shows it ended, changes can start again.
    const freeBar = screen.getByRole('region', { name: 'Change selected returns' });
    await waitFor(() => expect((within(freeBar).getByLabelText('Change') as HTMLSelectElement).disabled).toBe(false));
    expect(within(freeBar).queryByText('Check on your earlier change before starting another.')).toBeNull();
    expect(mocks.api.getBulkRun).toHaveBeenLastCalledWith('b'.repeat(32), expect.any(AbortSignal));
  });

  it('holds new changes while the server says an earlier one is still running', async () => {
    mocks.api.listReturns.mockResolvedValue({ items: [summary({ id: 71, client_display_name: 'First Taxpayer' })], page: 1, perPage: 50, total: 1 });
    mocks.api.bulkUpdateReturns.mockRejectedValue(new ApiError('Still running', 409, undefined, {
      code: 'bulk_run_active',
      run: { token: 'c'.repeat(32), status: 'running', bulk_action: 'set_priority', total: 300, processed: 50, changed: 50, unchanged: 0, failed: 0, results: [] },
    }));
    mocks.api.getBulkRun.mockResolvedValue({
      token: 'c'.repeat(32), status: 'done', bulk_action: 'set_priority', total: 300, processed: 300, changed: 300, unchanged: 0, failed: 0, results: [], remaining_ids: [],
    });
    renderList('/tax/returns');
    const table = await screen.findByRole('table', { name: 'Returns' });
    await userEvent.click(within(table).getByLabelText(/^Select First Taxpayer 2026/));
    const bar = screen.getByRole('region', { name: 'Change selected returns' });
    await userEvent.selectOptions(within(bar).getByLabelText('Change'), 'set_priority');
    await userEvent.selectOptions(within(bar).getByLabelText('Priority'), 'urgent');
    await userEvent.click(within(bar).getByRole('button', { name: 'Apply to 1' }));

    expect(await screen.findByText(/Your earlier change to several returns is still running/)).toBeTruthy();
    expect(within(bar).getByRole('button', { name: 'Apply to 1' }).hasAttribute('disabled')).toBe(true);
    await userEvent.click(screen.getByRole('button', { name: 'Check again' }));
    expect(await screen.findByText('Your earlier change: 300 changed.')).toBeTruthy();
    expect(mocks.api.getBulkRun).toHaveBeenCalledWith('c'.repeat(32), expect.any(AbortSignal));
    expect(mocks.api.bulkUpdateReturns).toHaveBeenCalledTimes(1);
  });

  it('stops following a long change after a while and leaves Check again, with new changes held', async () => {
    const items = Array.from({ length: 50 }, (_, index) => summary({ id: 5000 + index, client_display_name: `Long ${index}` }));
    mocks.api.listReturns.mockResolvedValue({ items, page: 1, perPage: 50, total: 1240 });
    const running = { token: 'd'.repeat(32), status: 'running' as const, bulk_action: 'set_priority' as const, total: 1240, processed: 10, changed: 10, unchanged: 0, failed: 0, results: [] };
    mocks.api.bulkUpdateReturns.mockResolvedValue({ ...running, status: 'queued', processed: 0, changed: 0 });
    const realNow = Date.now.bind(Date);
    let skipped = 0;
    const now = vi.spyOn(Date, 'now').mockImplementation(() => realNow() + skipped);
    // Each check finds it still running, and the clock jumps past the 10-minute follow window.
    mocks.api.getBulkRun.mockImplementation(async () => { skipped = 11 * 60_000; return running; });
    try {
      renderList('/tax/returns');
      const table = await screen.findByRole('table', { name: 'Returns' });
      await userEvent.click(within(table).getByLabelText('Select every return on this page'));
      const bar = screen.getByRole('region', { name: 'Change selected returns' });
      await userEvent.click(within(bar).getByRole('button', { name: 'Select all 1240' }));
      await userEvent.selectOptions(within(bar).getByLabelText('Change'), 'set_priority');
      await userEvent.selectOptions(within(bar).getByLabelText('Priority'), 'urgent');
      await userEvent.click(within(bar).getByRole('button', { name: 'Apply to 1240' }));
      await userEvent.click(within(await screen.findByRole('dialog', { name: 'Change 1240 returns?' })).getByRole('button', { name: 'Change 1240' }));

      expect(await screen.findByText('This change is still running in the background. Check again in a few minutes.', undefined, { timeout: 4000 })).toBeTruthy();
      expect(mocks.api.getBulkRun).toHaveBeenCalledTimes(1);
      expect(screen.getByRole('button', { name: 'Check again' })).toBeTruthy();
      await userEvent.click(within(table).getByLabelText(/^Select Long 1 /));
      expect((within(screen.getByRole('region', { name: 'Change selected returns' })).getByLabelText('Change') as HTMLSelectElement).disabled).toBe(true);
    } finally {
      now.mockRestore();
    }
  });

  it('drops a return from the selection once it is moved from its row', async () => {
    const inReview = { id: 2, name: 'In Review', color: null, is_terminal: false };
    mocks.api.listReturns.mockResolvedValue({
      items: [summary({ id: 71, client_display_name: 'First Taxpayer', reviewed_by: { id: 4, name: 'Example Checker' } }), summary({ id: 72, client_display_name: 'Second Taxpayer' })],
      page: 1, perPage: 50, total: 2,
    });
    mocks.api.transitionReturn.mockImplementation(async () => {
      serverNowHas(summary({ id: 71, client_display_name: 'First Taxpayer', stage: inReview, reviewed_by: { id: 4, name: 'Example Checker' } }), summary({ id: 72, client_display_name: 'Second Taxpayer' }));
      return { ...summary({ id: 71 }), stage: inReview };
    });
    renderList('/tax/returns');
    const table = await screen.findByRole('table', { name: 'Returns' });
    await userEvent.click(within(table).getByLabelText(/^Select First Taxpayer 2026/));
    await userEvent.click(within(table).getByLabelText(/^Select Second Taxpayer 2026/));
    await userEvent.selectOptions(within(table).getByLabelText('Stage for First Taxpayer 2026'), '2');

    await waitFor(() => expect(mocks.api.transitionReturn).toHaveBeenCalledWith(71, 2));
    await waitFor(() => expect((within(table).getByLabelText(/^Select First Taxpayer 2026/) as HTMLInputElement).checked).toBe(false));
    expect((within(table).getByLabelText(/^Select Second Taxpayer 2026/) as HTMLInputElement).checked).toBe(true);
    expect(within(screen.getByRole('region', { name: 'Change selected returns' })).getByText('Selected 1 of 2')).toBeTruthy();
  });

  it('drops a return from the selection once its preparer is changed from its row, so the count matches the list', async () => {
    mocks.api.listStaffMembers.mockResolvedValue([{ id: 3, name: 'Example Preparer' }, { id: 8, name: 'Colleague Checker' }]);
    mocks.api.listReturns.mockResolvedValue({
      items: [summary({ id: 71, client_display_name: 'First Taxpayer' }), summary({ id: 72, client_display_name: 'Second Taxpayer' })],
      page: 1, perPage: 50, total: 2,
    });
    mocks.api.updateReturn.mockImplementation(async () => {
      // The list is filtered to Example Preparer: the reassigned return leaves it.
      serverNowHas(summary({ id: 72, client_display_name: 'Second Taxpayer' }));
      return { ...summary({ id: 71, client_display_name: 'First Taxpayer' }), assigned_to: { id: 8, name: 'Colleague Checker' } };
    });
    renderList('/tax/returns?assigned=me');
    const table = await screen.findByRole('table', { name: 'Returns' });
    await userEvent.click(within(table).getByLabelText(/^Select First Taxpayer 2026/));
    await userEvent.click(within(table).getByLabelText(/^Select Second Taxpayer 2026/));
    const preparer = within(table).getByLabelText('Preparer for First Taxpayer 2026');
    await waitFor(() => expect(within(preparer).getByRole('option', { name: 'Colleague Checker' })).toBeTruthy());
    await userEvent.selectOptions(preparer, '8');

    await waitFor(() => expect(within(table).queryByText('First Taxpayer')).toBeNull());
    expect(within(screen.getByRole('region', { name: 'Change selected returns' })).getByText('Selected 1 of 1')).toBeTruthy();
  });

  it('says Nothing was changed only when the server refused the change', async () => {
    mocks.api.listReturns.mockResolvedValue({ items: [summary({ id: 71, client_display_name: 'First Taxpayer' })], page: 1, perPage: 50, total: 1 });
    mocks.api.bulkUpdateReturns.mockRejectedValueOnce(new ApiError('Server error', 500))
      .mockRejectedValueOnce(new ApiError('Choose a priority', 422, undefined, { code: 'bulk_value_invalid', error: 'Choose a priority' }));
    renderList('/tax/returns');
    const table = await screen.findByRole('table', { name: 'Returns' });
    const apply = async () => {
      await userEvent.click(within(table).getByLabelText(/^Select First Taxpayer 2026/));
      const bar = screen.getByRole('region', { name: 'Change selected returns' });
      await userEvent.selectOptions(within(bar).getByLabelText('Change'), 'set_priority');
      await userEvent.selectOptions(within(bar).getByLabelText('Priority'), 'urgent');
      await userEvent.click(within(bar).getByRole('button', { name: 'Apply to 1' }));
    };
    await apply();
    expect(await screen.findByText('We couldn’t confirm the result. Check the returns list before trying again.')).toBeTruthy();
    await waitFor(() => expect((within(table).getByLabelText(/^Select First Taxpayer 2026/) as HTMLInputElement).disabled).toBe(false));
    await apply();
    expect(await screen.findByText(/Nothing was changed\./)).toBeTruthy();
  });

  it('offers to select the returns a stopped change didn’t reach', async () => {
    const items = [71, 72, 73].map((id, index) => summary({ id, client_display_name: `Stopped ${index}` }));
    mocks.api.listReturns.mockResolvedValue({ items, page: 1, perPage: 50, total: 3 });
    mocks.api.bulkUpdateReturns.mockResolvedValue({
      status: 'failed', error: 'stopped', bulk_action: 'set_priority', total: 3, processed: 1, changed: 1, unchanged: 0, failed: 0,
      results: [{ id: 71, outcome: 'changed' }], remaining_ids: [72, 73],
    });
    renderList('/tax/returns');
    const table = await screen.findByRole('table', { name: 'Returns' });
    await userEvent.click(within(table).getByLabelText('Select every return on this page'));
    const bar = screen.getByRole('region', { name: 'Change selected returns' });
    await userEvent.selectOptions(within(bar).getByLabelText('Change'), 'set_priority');
    await userEvent.selectOptions(within(bar).getByLabelText('Priority'), 'urgent');
    await userEvent.click(within(bar).getByRole('button', { name: 'Apply to 3' }));
    expect(await screen.findByText(/The change stopped before it finished\./)).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Select the 2 that didn’t change' }));
    await waitFor(() => expect((within(table).getByLabelText(/^Select Stopped 1 /) as HTMLInputElement).checked).toBe(true));
    expect((within(table).getByLabelText(/^Select Stopped 2 /) as HTMLInputElement).checked).toBe(true);
    expect((within(table).getByLabelText(/^Select Stopped 0 /) as HTMLInputElement).checked).toBe(false);
    expect(within(screen.getByRole('region', { name: 'Change selected returns' })).getByText('Selected 2 of 3')).toBeTruthy();
  });

  it('disables all row inline dropdowns while a save is in flight and removes a row moved out of an active stage filter', async () => {
    let finishMove: (value: unknown) => void = () => undefined;
    mocks.api.listReturns.mockResolvedValue({
      items: [
        summary({ id: 71, client_display_name: 'First Taxpayer', stage: { id: 1, name: 'In Preparation', color: null, is_terminal: false }, reviewed_by: { id: 4, name: 'Example Checker' } }),
        summary({ id: 72, client_display_name: 'Second Taxpayer', stage: { id: 1, name: 'In Preparation', color: null, is_terminal: false }, reviewed_by: { id: 4, name: 'Example Checker' } }),
      ],
      page: 1,
      perPage: 100,
      total: 2,
    });
    mocks.api.transitionReturn.mockImplementation(() => new Promise((resolve) => { finishMove = resolve; }));

    renderList('/tax/returns?stage=1');
    const table = await screen.findByRole('table', { name: 'Returns' });
    const firstStage = within(table).getByLabelText('Stage for First Taxpayer 2026') as HTMLSelectElement;
    const secondStage = within(table).getByLabelText('Stage for Second Taxpayer 2026') as HTMLSelectElement;
    const secondPreparer = within(table).getByLabelText('Preparer for Second Taxpayer 2026') as HTMLSelectElement;

    const movePromise = userEvent.selectOptions(firstStage, '2');
    await waitFor(() => {
      expect(firstStage.disabled).toBe(true);
      expect(secondStage.disabled).toBe(true);
      expect(secondPreparer.disabled).toBe(true);
    });

    // The server's stage-1 list no longer has the moved return.
    serverNowHas(summary({ id: 72, client_display_name: 'Second Taxpayer', stage: { id: 1, name: 'In Preparation', color: null, is_terminal: false }, reviewed_by: { id: 4, name: 'Example Checker' } }));
    finishMove({ ...summary({ id: 71, client_display_name: 'First Taxpayer' }), stage: { id: 2, name: 'In Review', color: null, is_terminal: false } });
    await movePromise;

    await waitFor(() => {
      expect(within(table).queryByText('First Taxpayer')).toBeNull();
      expect(within(table).getByText('Second Taxpayer')).toBeTruthy();
      expect(secondStage.disabled).toBe(false);
    });
  });

  it('asks who should review when a return with no reviewer is moved to In Review from the list', async () => {
    mocks.api.listStaffMembers.mockResolvedValue([{ id: 3, name: 'Example Preparer' }, { id: 4, name: 'Example Checker' }]);
    const inReview = { id: 2, name: 'In Review', color: null, is_terminal: false };
    mocks.api.transitionReturn.mockResolvedValue({ ...summary(), stage: inReview });
    mocks.api.updateReturn.mockImplementation(async () => {
      serverNowHas(summary({ stage: inReview, reviewed_by: { id: 4, name: 'Example Checker' } }));
      return { ...summary(), stage: inReview, reviewed_by: { id: 4, name: 'Example Checker' } };
    });

    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    const stageSelect = within(table).getByLabelText('Stage for Sample Taxpayer 2026') as HTMLSelectElement;
    await userEvent.selectOptions(stageSelect, '2');

    const dialog = await screen.findByRole('dialog', { name: 'Who should review this return?' });
    expect(mocks.api.transitionReturn).not.toHaveBeenCalled();
    expect(stageSelect.value).toBe('1');
    await waitFor(() => expect(within(dialog).getByRole('option', { name: 'Example Checker' })).toBeTruthy());
    await userEvent.selectOptions(within(dialog).getByLabelText('Reviewer (optional)'), '4');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Send to In Review' }));

    await waitFor(() => expect(mocks.api.transitionReturn).toHaveBeenCalledWith(71, 2));
    expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, { reviewed_by_id: 4 });
    expect(await screen.findByText('Sent Sample Taxpayer to In Review for Example Checker.')).toBeTruthy();
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(stageSelect.value).toBe('2');
    expect(within(table).getByRole('cell', { name: 'Example Checker' })).toBeTruthy();
  });

  it('sends to In Review without a reviewer when none is chosen, and changes nothing on Cancel', async () => {
    mocks.api.transitionReturn.mockResolvedValue({ ...summary(), stage: { id: 2, name: 'In Review', color: null, is_terminal: false } });

    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    const stageSelect = within(table).getByLabelText('Stage for Sample Taxpayer 2026') as HTMLSelectElement;

    await userEvent.selectOptions(stageSelect, '2');
    await userEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(mocks.api.transitionReturn).not.toHaveBeenCalled();
    expect(stageSelect.value).toBe('1');

    await userEvent.selectOptions(stageSelect, '2');
    await userEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Send to In Review' }));
    await waitFor(() => expect(mocks.api.transitionReturn).toHaveBeenCalledWith(71, 2));
    expect(mocks.api.updateReturn).not.toHaveBeenCalled();
    expect(await screen.findByText('Sample Taxpayer moved to In Review.')).toBeTruthy();
  });

  it('shows who prepares and who reviews each return on the phone cards', async () => {
    mocks.api.listReturns.mockResolvedValue({
      items: [
        summary({ id: 71, client_display_name: 'First Taxpayer', reviewed_by: { id: 4, name: 'Example Checker' } }),
        summary({ id: 72, client_display_name: 'Second Taxpayer', assigned_to: null, reviewed_by: null }),
      ],
      page: 1,
      perPage: 50,
      total: 2,
    });
    renderList();
    const cards = await screen.findByRole('list', { name: 'Returns' });
    const people = within(cards).getAllByTestId('return-card-people').map((line) => line.textContent);
    expect(people).toEqual([
      'Preparer: Example Preparer · Reviewer: Example Checker',
      'Preparer: Nobody yet · Reviewer: Nobody yet',
    ]);
  });

  it('keeps the move when the reviewer can’t be saved, and links to the return to pick one', async () => {
    mocks.api.listStaffMembers.mockResolvedValue([{ id: 4, name: 'Example Checker' }]);
    const inReview = { id: 2, name: 'In Review', color: null, is_terminal: false };
    mocks.api.transitionReturn.mockImplementation(async () => {
      serverNowHas(summary({ stage: inReview }));
      return { ...summary(), stage: inReview };
    });
    mocks.api.updateReturn.mockRejectedValue(new ApiError('Reviewer is not on the Tax team', 422));

    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    const stageSelect = within(table).getByLabelText('Stage for Sample Taxpayer 2026') as HTMLSelectElement;
    await userEvent.selectOptions(stageSelect, '2');
    const dialog = await screen.findByRole('dialog', { name: 'Who should review this return?' });
    await waitFor(() => expect(within(dialog).getByRole('option', { name: 'Example Checker' })).toBeTruthy());
    await userEvent.selectOptions(within(dialog).getByLabelText('Reviewer (optional)'), '4');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Send to In Review' }));

    expect(await screen.findByText(/Sample Taxpayer moved to In Review, but the reviewer couldn’t be assigned/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open return' }).getAttribute('href')).toBe('/tax/returns/71');
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(stageSelect.value).toBe('2');
    expect(within(table).queryByRole('cell', { name: 'Example Checker' })).toBeNull();
  });

  it('uses the practice’s own name for its In Review stage in the prompt and the message', async () => {
    mocks.api.listWorkflowStages.mockResolvedValue([
      { id: 1, name: 'In Preparation', slug: 'in_preparation', description: null, color: null, position: 0, notify_client: false, is_active: true, requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none', platform_default_key: null },
      { id: 2, name: 'Partner QA', slug: 'partner_qa', description: null, color: null, position: 10, notify_client: false, is_active: true, requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none', platform_default_key: 'in_review' },
    ]);
    mocks.api.listStaffMembers.mockResolvedValue([{ id: 4, name: 'Example Checker' }]);
    mocks.api.transitionReturn.mockResolvedValue({ ...summary(), stage: { id: 2, name: 'Partner QA', color: null, is_terminal: false } });
    mocks.api.updateReturn.mockResolvedValue({ ...summary(), stage: { id: 2, name: 'Partner QA', color: null, is_terminal: false }, reviewed_by: { id: 4, name: 'Example Checker' } });

    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    await userEvent.selectOptions(within(table).getByLabelText('Stage for Sample Taxpayer 2026'), '2');
    const dialog = await screen.findByRole('dialog', { name: 'Who should review this return?' });
    expect(within(dialog).getByText(/is moving to Partner QA\./)).toBeTruthy();
    await waitFor(() => expect(within(dialog).getByRole('option', { name: 'Example Checker' })).toBeTruthy());
    await userEvent.selectOptions(within(dialog).getByLabelText('Reviewer (optional)'), '4');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Send to Partner QA' }));

    expect(await screen.findByText('Sent Sample Taxpayer to Partner QA for Example Checker.')).toBeTruthy();
    expect(mocks.api.transitionReturn).toHaveBeenCalledWith(71, 2);
  });

  it('sends a return to review once even when Send is tapped twice quickly', async () => {
    let finishMove: (value: unknown) => void = () => undefined;
    mocks.api.transitionReturn.mockImplementation(() => new Promise((resolve) => { finishMove = resolve; }));

    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    await userEvent.selectOptions(within(table).getByLabelText('Stage for Sample Taxpayer 2026'), '2');
    const send = within(await screen.findByRole('dialog')).getByRole('button', { name: 'Send to In Review' });
    act(() => {
      send.click();
      send.click();
    });
    finishMove({ ...summary(), stage: { id: 2, name: 'In Review', color: null, is_terminal: false } });

    expect(await screen.findByText('Sample Taxpayer moved to In Review.')).toBeTruthy();
    expect(mocks.api.transitionReturn).toHaveBeenCalledTimes(1);
  });
});
