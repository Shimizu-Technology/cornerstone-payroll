// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import { ApiError } from '@/services/api';
import type { TaxReturnChipCounts, TaxReturnSummary } from '@/services/tax-practice';
import { TaxReturns } from './TaxReturns';

const mocks = vi.hoisted(() => ({
  api: {
    listReturns: vi.fn(), listWorkflowStages: vi.fn(), getClient: vi.fn(), listClients: vi.fn(), createReturn: vi.fn(), startReturn: vi.fn(),
    updateReturn: vi.fn(), moveReturn: vi.fn(), previewClientEmail: vi.fn(), listStaffMembers: vi.fn(), bulkUpdateReturns: vi.fn(), getBulkRun: vi.fn(),
  },
}));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks.api }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: null }) }));

const context = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'employee' as const };

const summary = (overrides: Partial<TaxReturnSummary> = {}): TaxReturnSummary => ({
  id: 71, tax_client_id: 5, client_display_name: 'Sample Taxpayer', tax_year: 2026, return_type: 'individual', form_type: '1040',
  jurisdiction: 'guam', due_on: '2027-04-15', stage: { id: 1, name: 'In Preparation', color: null, is_terminal: false },
  assigned_to: { id: 3, name: 'Example Preparer' }, filed_at: null, signature_status: 'requested', payment_status: 'unpaid',
  balance_due_cents: 25000, late: false,
  next_step: { key: 'prepare', waiting_on: 'us', text: 'Prepare the return', detail: 'Example Preparer is preparing it.' }, ...overrides,
});

const counts = (overrides: Partial<TaxReturnChipCounts> = {}): TaxReturnChipCounts => ({
  open: 12, late: 3, due_three_weeks: 4, mine: 5, to_review: 0, nobody: 2, unpaid: 6, finished: 0,
  by_stage: [{ stage_id: 1, count: 7 }, { stage_id: 3, count: 1 }], ...overrides,
});
const chip = (name: string) => within(screen.getByRole('group', { name: 'Which returns to show' })).getByRole('button', { name });

const emptyFilters = {
  q: undefined, tax_year: undefined, tax_workflow_stage_id: undefined, return_type: undefined, jurisdiction: undefined, payment_status: undefined,
  assigned_to_id: undefined, tax_client_id: undefined, due: undefined, balance: undefined, quick: undefined, review: undefined,
  reviewed_by_id: undefined, counts: true, page: 1, per_page: 50,
};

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
          <Route path="/tax/letters" element={<Where />} />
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

// A move nobody was asked about tells the server not to email the client.
const NO_EMAIL = { skipClientEmail: true, realSkipReason: true };
const moved = (item: TaxReturnSummary) => ({ return: item, previous_stage_id: 1, client_email: null });

// The list reloads from the server after an inline edit: make the server keep it.
function serverNowHas(...items: TaxReturnSummary[]): void {
  mocks.api.listReturns.mockResolvedValue({ items, page: 1, perPage: 50, total: items.length });
}

describe('Returns pipeline', () => {
  it('reads every filter from the URL, so back and reload land on the same list', async () => {
    renderList('/tax/returns?year=2026&stage=1&type=individual&agency=guam&payment=unpaid&assigned=me&client=5&state=all&page=2');
    await screen.findByRole('table', { name: 'Returns' });
    expect(mocks.api.listReturns).toHaveBeenCalledWith({
      tax_year: 2026, tax_workflow_stage_id: 1, return_type: 'individual', jurisdiction: 'guam', payment_status: 'unpaid',
      assigned_to_id: 3, tax_client_id: 5, state: 'all', counts: true, page: 2, per_page: 50,
    }, expect.any(AbortSignal));
    expect(sessionStorage.getItem('tax-practice:3:1:return-list-search')).toBe('?year=2026&stage=1&type=individual&agency=guam&payment=unpaid&assigned=me&client=5&state=all&page=2');
    expect(sessionStorage.getItem('tax-practice:3:1:return-origin')).toBe('/tax/returns?year=2026&stage=1&type=individual&agency=guam&payment=unpaid&assigned=me&client=5&state=all&page=2');
  });

  it('shows one line per return: client, return, next step, status, person and due date', async () => {
    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    expect(within(table).getAllByRole('columnheader').slice(1).map((cell) => cell.textContent)).toEqual(['Client', 'Return', 'Next step', 'Status', 'Assigned to', 'Due']);
    const row = within(table).getAllByRole('row')[1];
    expect(within(row).getByRole('link', { name: 'Sample Taxpayer' }).getAttribute('href')).toBe('/tax/returns/71');
    expect(within(row).getByText('2026 1040')).toBeTruthy();
    expect(within(row).getByText('Prepare the return')).toBeTruthy();
    expect(within(row).getByText('Apr 15, 2027')).toBeTruthy();
    expect(within(row).queryByText(/Late/)).toBeNull();
    expect(screen.getByText(/Dates are Guam time\./)).toBeTruthy();
    expect(document.body.textContent).not.toContain('ChST');
  });

  it('says Late in words from the server’s answer, not from the due date alone', async () => {
    mocks.api.listReturns.mockResolvedValue({
      items: [summary({ id: 71, due_on: '2026-04-15', late: true }), summary({ id: 72, client_display_name: 'Filed Taxpayer', due_on: '2026-04-15', late: false })],
      page: 1, perPage: 50, total: 2,
    });
    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    const [, late, filed] = within(table).getAllByRole('row');
    expect(within(late).getByText('Late · Apr 15, 2026')).toBeTruthy();
    expect(within(filed).getByText('Apr 15, 2026')).toBeTruthy();
  });

  it('calls a letter a letter', async () => {
    mocks.api.listReturns.mockResolvedValue({ items: [summary({ return_type: 'notice', form_type: 'general' })], page: 1, perPage: 50, total: 1 });
    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    expect(within(table).getByText('2026 Letter')).toBeTruthy();
    expect(within(table).getByLabelText('Status for Sample Taxpayer, 2026 Letter')).toBeTruthy();
  });

  it('shows a count on every chip and picks one piece of work at a time', async () => {
    mocks.api.listReturns.mockResolvedValue({ items: [summary()], page: 1, perPage: 50, total: 1, counts: counts() });
    renderList('/tax/returns?year=2026&page=3');
    await screen.findByRole('table', { name: 'Returns' });
    const where = () => screen.getByTestId('where').textContent;
    const row = screen.getByRole('group', { name: 'Which returns to show' });
    expect(row.className).toContain('flex-nowrap');
    await waitFor(() => expect(within(row).getAllByRole('button').filter((button) => button.hasAttribute('aria-pressed')).map((button) => button.textContent)).toEqual([
      'All open 12', 'Late 3', 'Due in 3 weeks 4', 'Mine 5', 'To review 0', 'Nobody has it 2', 'Owes us 6',
      'In Preparation 7', 'In Review 0', 'Filing 1', 'Complete 0',
    ]));
    expect(chip('All open 12').getAttribute('aria-pressed')).toBe('true');

    for (const [name, search, filters] of [
      ['Late 3', '?year=2026&due=late', { due: 'late', state: 'open' }],
      ['Due in 3 weeks 4', '?year=2026&due=three_weeks', { due: 'three_weeks', state: 'open' }],
      ['Mine 5', '?year=2026&assigned=me', { assigned_to_id: 3, state: 'open' }],
      ['To review 0', '?year=2026&review=me', { review: 'me', state: 'open' }],
      ['Nobody has it 2', '?year=2026&assigned=none', { assigned_to_id: 'none', state: 'open' }],
      ['Owes us 6', '?year=2026&balance=unpaid&state=all', { balance: 'unpaid', state: 'all' }],
    ] as const) {
      await userEvent.click(chip(name));
      await waitFor(() => expect(where()).toBe(`/tax/returns${search}`));
      expect(chip(name).getAttribute('aria-pressed')).toBe('true');
      expect(chip('All open 12').getAttribute('aria-pressed')).toBe('false');
      await waitFor(() => expect(mocks.api.listReturns).toHaveBeenLastCalledWith({ ...emptyFilters, tax_year: 2026, ...filters }, expect.any(AbortSignal)));
    }

    // A stage narrows the work already picked, and a second tap lets go of it.
    await userEvent.click(chip('Filing 1'));
    await waitFor(() => expect(where()).toBe('/tax/returns?year=2026&balance=unpaid&state=all&stage=3'));
    await userEvent.click(chip('Filing 1'));
    await waitFor(() => expect(where()).toBe('/tax/returns?year=2026&balance=unpaid&state=all'));
    await userEvent.click(chip('All open 12'));
    await waitFor(() => expect(where()).toBe('/tax/returns?year=2026'));
  });

  it('keeps older links that mix filters working, and shows no count that would not match the list', async () => {
    mocks.api.listReturns.mockResolvedValue({ items: [summary()], page: 1, perPage: 50, total: 1, counts: counts() });
    renderList('/tax/returns?due=late&assigned=me&quick=in_review');
    await screen.findByRole('table', { name: 'Returns' });
    expect(mocks.api.listReturns).toHaveBeenCalledWith(expect.objectContaining({ due: 'late', assigned_to_id: 3, quick: 'in_review' }), expect.any(AbortSignal));
    expect(chip('Late').getAttribute('aria-pressed')).toBe('true');
    expect(chip('Mine').getAttribute('aria-pressed')).toBe('true');
    await userEvent.click(screen.getByRole('button', { name: 'Remove filter: In review' }));
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/returns?due=late&assigned=me'));
    await userEvent.click(chip('Late'));
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/returns?due=late'));
    expect(chip('Late 3')).toBeTruthy();
  });

  it('still opens Tax Home’s link for returns due this week', async () => {
    renderList('/tax/returns?due=week');
    await screen.findByRole('table', { name: 'Returns' });
    expect(mocks.api.listReturns).toHaveBeenCalledWith(expect.objectContaining({ due: 'week', state: 'open' }), expect.any(AbortSignal));
    expect(screen.getByRole('button', { name: 'Remove filter: Due in 7 days' })).toBeTruthy();
  });

  it('shows a stage that was turned off only while returns are still in it', async () => {
    const [first] = await mocks.api.listWorkflowStages();
    mocks.api.listWorkflowStages.mockResolvedValue([first, { ...first, id: 8, name: 'Old Stage', is_active: false }, { ...first, id: 9, name: 'Empty Old Stage', is_active: false }]);
    mocks.api.listReturns.mockResolvedValue({
      items: [summary({ stage: { id: 8, name: 'Old Stage', color: null, is_terminal: false } })], page: 1, perPage: 50, total: 1,
      counts: counts({ by_stage: [{ stage_id: 8, count: 1 }] }),
    });
    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    await waitFor(() => expect(chip('Old Stage (turned off) 1')).toBeTruthy());
    expect(screen.queryByText(/Empty Old Stage/)).toBeNull();
    const picker = within(table).getByLabelText('Status for Sample Taxpayer, 2026 1040') as HTMLSelectElement;
    expect(picker.selectedOptions[0].textContent).toBe('Old Stage');
  });

  it('says plainly when a chip has nothing in it', async () => {
    mocks.api.listReturns.mockResolvedValue({ items: [], page: 1, perPage: 50, total: 0, counts: counts({ to_review: 0 }) });
    renderList('/tax/returns?review=me');
    expect(await screen.findByRole('heading', { name: 'Nothing is waiting for your review' })).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Show all open returns' }));
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/returns'));
  });

  it('offers the finished returns a search also matches', async () => {
    mocks.api.listReturns.mockResolvedValue({ items: [], page: 1, perPage: 50, total: 0, counts: counts({ open: 0, finished: 2 }) });
    renderList('/tax/returns?q=sample');
    expect(await screen.findByRole('heading', { name: 'No open returns match' })).toBeTruthy();
    expect(screen.getByText('2 finished returns do.')).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Show 2 finished' }));
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/returns?q=sample&state=finished'));
  });

  it('keeps the plain review refusal and links to the return', async () => {
    mocks.api.listReturns.mockResolvedValue({ items: [summary({ reviewed_by: { id: 4, name: 'Example Checker' } })], page: 1, perPage: 50, total: 1 });
    mocks.api.moveReturn.mockRejectedValue(new ApiError('A reviewer needs to approve this first.', 422, undefined, { code: 'tax_review_required' }));
    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    const picker = within(table).getByLabelText('Status for Sample Taxpayer, 2026 1040') as HTMLSelectElement;
    await userEvent.selectOptions(picker, '3');
    expect(await screen.findByText('A reviewer needs to approve this first. Sample Taxpayer stayed in In Preparation.')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open return' }).getAttribute('href')).toBe('/tax/returns/71');
    expect(picker.value).toBe('1');
  });

  it('puts the new next step on the row as soon as a change is saved', async () => {
    const assigned = summary({ assigned_to: null, next_step: { key: 'start', waiting_on: 'us', text: 'Papers are all in, start it', detail: '' } });
    mocks.api.updateReturn.mockImplementation(async () => { mocks.api.listReturns.mockReturnValue(new Promise(() => undefined)); return assigned; });
    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    await userEvent.selectOptions(within(table).getByLabelText('Person assigned to Sample Taxpayer, 2026 1040'), '');
    expect(await within(table).findByText('Papers are all in, start it')).toBeTruthy();
    expect(await screen.findByText('Nobody is assigned to Sample Taxpayer now.')).toBeTruthy();
  });

  it('keeps the less used filters behind More filters, and clears them all at once', async () => {
    renderList('/tax/returns?state=all&page=3');
    await screen.findByRole('table', { name: 'Returns' });
    expect(screen.queryByLabelText('Type')).toBeNull();
    await userEvent.click(screen.getByRole('button', { name: 'More filters, 1 active' }));
    expect((screen.getByLabelText('Open or finished') as HTMLSelectElement).value).toBe('all');
    await userEvent.selectOptions(screen.getByLabelText('Type'), 'individual');
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/returns?state=all&type=individual'));
    await userEvent.selectOptions(screen.getByLabelText('Open or finished'), 'finished');
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/returns?state=finished&type=individual'));
    await userEvent.click(screen.getByRole('button', { name: 'More filters, 2 active' }));
    expect(screen.queryByLabelText('Type')).toBeNull();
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

  it('never searches for a tax number or keeps one in the address, and says why', async () => {
    renderList('/tax/returns?q=Mina+123-45-6789');
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/returns'));
    const box = screen.getByRole('searchbox', { name: 'Search returns' }) as HTMLInputElement;
    expect(box.value).toBe('Mina 123-45-6789');
    expect(JSON.stringify(sessionStorage)).not.toContain('6789');
    expect(await screen.findByText('You can’t search by tax number. Use a name, phone or letter number.')).toBeTruthy();
    await userEvent.clear(box);
    await userEvent.type(box, 'Mina');
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/returns?q=Mina'));
    expect(screen.queryByText(/search by tax number/)).toBeNull();
    await userEvent.type(box, ' 12-34567');
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/returns'));
    expect(box.value).toBe('Mina 12-34567');
    expect(new Set(mocks.api.listReturns.mock.calls.map(([filters]) => filters.q))).toEqual(new Set([undefined, 'Mina']));
  });

  it('takes a tax number out of a shared link at once, with no pause to leave it behind', () => {
    renderList('/tax/returns?q=Mina+123-45-6789&year=2026');
    expect(screen.getByTestId('where').textContent).toBe('/tax/returns?year=2026');
    expect(JSON.stringify(sessionStorage)).not.toContain('6789');
  });

  it('redirects old letter list and creation links, keeping the client filter', async () => {
    const view = renderList('/tax/returns?client=5&type=notice&year=2026');
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/letters?client=5'));
    expect(mocks.api.listReturns).not.toHaveBeenCalled();
    view.unmount();
    renderList('/tax/returns?client=5&new=notice');
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/letters?client=5&new=1'));
  });

  it('opens the new return for the client whose page it came from, and then the return it started', async () => {
    mocks.api.getClient.mockResolvedValue({ id: 5, display_name: 'Sample Taxpayer', client_type: 'individual' });
    mocks.api.startReturn.mockResolvedValue({ return: summary({ id: 99 }), client: {}, document_requests: [], client_email: null, repeated: false });
    renderList('/tax/returns?client=5&new=return');
    const dialog = await screen.findByRole('dialog', { name: 'New return' });
    expect(await within(dialog).findByText('Sample Taxpayer')).toBeTruthy();
    expect(within(dialog).getByRole('radio', { name: 'A client we have' }).getAttribute('aria-checked')).toBe('true');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Start the return' }));
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/returns/99'));
    expect(mocks.api.startReturn).toHaveBeenCalledWith(expect.objectContaining({ tax_client_id: 5 }));
    expect(mocks.api.createReturn).not.toHaveBeenCalled();
  });

  it('explains a failed load with a way to try again', async () => {
    mocks.api.listReturns.mockRejectedValue(new ApiError('Offline', 0));
    renderList();
    expect(await screen.findByText(/Returns couldn’t be loaded/)).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Try again' })).toBeTruthy();
  });

  it('supports 1-click inline Stage and Preparer edits and reverts cleanly if signature gate refuses', async () => {
    const inReview = { id: 2, name: 'In Review', color: null, is_terminal: false };
    mocks.api.moveReturn
      .mockImplementationOnce(async () => {
        serverNowHas(summary({ stage: inReview, reviewed_by: { id: 4, name: 'Example Checker' } }));
        return moved({ ...summary(), stage: inReview });
      })
      .mockRejectedValueOnce(new ApiError('Signature required', 422, undefined, { code: 'signature_required_before_filing' }));
    mocks.api.updateReturn.mockImplementation(async () => {
      serverNowHas(summary({ stage: inReview, assigned_to: null, reviewed_by: { id: 4, name: 'Example Checker' } }));
      return { ...summary(), assigned_to: null };
    });
    mocks.api.listReturns.mockResolvedValue({ items: [summary({ reviewed_by: { id: 4, name: 'Example Checker' } })], page: 1, perPage: 50, total: 1 });

    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    const stageSelect = within(table).getByLabelText('Status for Sample Taxpayer, 2026 1040') as HTMLSelectElement;
    expect(stageSelect.value).toBe('1');

    await userEvent.selectOptions(stageSelect, '2');
    await waitFor(() => expect(mocks.api.moveReturn).toHaveBeenCalledWith(71, 2, NO_EMAIL));
    expect(stageSelect.value).toBe('2');

    // Moving to Filing without signature is refused and select reverts cleanly to stage 2
    await userEvent.selectOptions(stageSelect, '3');
    expect(await screen.findByText(/needs the taxpayer’s signature marked Signed or Waived before moving to Filing/)).toBeTruthy();
    expect(stageSelect.value).toBe('2');

    const preparerSelect = within(table).getByLabelText('Person assigned to Sample Taxpayer, 2026 1040') as HTMLSelectElement;
    await userEvent.selectOptions(preparerSelect, '');
    await waitFor(() => expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, { assigned_to_id: null }));
    expect(preparerSelect.value).toBe('');
  });

  it('hides finished returns until asked, and the link’s count is the list it opens', async () => {
    const complete = summary({ id: 73, client_display_name: 'Complete Client', stage: { id: 4, name: 'Complete', color: null, is_terminal: true } });
    mocks.api.listReturns.mockImplementation((filters: { state?: string }) => Promise.resolve({
      items: filters.state === 'finished' ? [complete] : [summary()], page: 1, perPage: 50, total: 1, counts: counts({ open: 1, finished: 1 }),
    }));
    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    expect(within(table).queryByText('Complete Client')).toBeNull();
    await userEvent.click(await screen.findByRole('button', { name: 'Show 1 finished' }));
    await waitFor(() => expect(within(screen.getByRole('table', { name: 'Returns' })).getByText('Complete Client')).toBeTruthy());
    expect(mocks.api.listReturns).toHaveBeenLastCalledWith(expect.objectContaining({ state: 'finished' }), expect.any(AbortSignal));
    await userEvent.click(screen.getByRole('button', { name: 'Remove filter: Finished' }));
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('/tax/returns'));
  });

  it('offers the people on the Tax team as preparer and reviewer on a new return', async () => {
    serverNowHas(summary({ reviewed_by: { id: 4, name: 'Example Checker' } }));
    renderList('/tax/returns?new=return');
    const dialog = await screen.findByRole('dialog', { name: 'New return' });
    for (const label of ['Assigned to', 'Reviewer']) {
      expect(await within(within(dialog).getByLabelText(label)).findByRole('option', { name: 'Example Checker' })).toBeTruthy();
    }
  });

  it('pages past 1,000 returns with the server’s total, one request per page', async () => {
    const items = Array.from({ length: 50 }, (_, index) => summary({ id: 1000 + index, client_display_name: `Late Client ${index}`, due_on: '2025-04-15', late: true }));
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
    mocks.api.moveReturn.mockImplementation(async () => {
      serverNowHas(summary({ id: 71, client_display_name: 'First Taxpayer', stage: inReview, reviewed_by: { id: 4, name: 'Example Checker' } }), summary({ id: 72, client_display_name: 'Second Taxpayer' }));
      return moved({ ...summary({ id: 71 }), stage: inReview });
    });
    renderList('/tax/returns');
    const table = await screen.findByRole('table', { name: 'Returns' });
    await userEvent.click(within(table).getByLabelText(/^Select First Taxpayer 2026/));
    await userEvent.click(within(table).getByLabelText(/^Select Second Taxpayer 2026/));
    await userEvent.selectOptions(within(table).getByLabelText('Status for First Taxpayer, 2026 1040'), '2');

    await waitFor(() => expect(mocks.api.moveReturn).toHaveBeenCalledWith(71, 2, NO_EMAIL));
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
    const preparer = within(table).getByLabelText('Person assigned to First Taxpayer, 2026 1040');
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
    mocks.api.moveReturn.mockImplementation(() => new Promise((resolve) => { finishMove = resolve; }));

    renderList('/tax/returns?stage=1');
    const table = await screen.findByRole('table', { name: 'Returns' });
    const firstStage = within(table).getByLabelText('Status for First Taxpayer, 2026 1040') as HTMLSelectElement;
    const secondStage = within(table).getByLabelText('Status for Second Taxpayer, 2026 1040') as HTMLSelectElement;
    const secondPreparer = within(table).getByLabelText('Person assigned to Second Taxpayer, 2026 1040') as HTMLSelectElement;

    const movePromise = userEvent.selectOptions(firstStage, '2');
    await waitFor(() => {
      expect(firstStage.disabled).toBe(true);
      expect(secondStage.disabled).toBe(true);
      expect(secondPreparer.disabled).toBe(true);
    });

    // The server's stage-1 list no longer has the moved return.
    serverNowHas(summary({ id: 72, client_display_name: 'Second Taxpayer', stage: { id: 1, name: 'In Preparation', color: null, is_terminal: false }, reviewed_by: { id: 4, name: 'Example Checker' } }));
    finishMove(moved({ ...summary({ id: 71, client_display_name: 'First Taxpayer' }), stage: { id: 2, name: 'In Review', color: null, is_terminal: false } }));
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
    mocks.api.moveReturn.mockResolvedValue(moved({ ...summary(), stage: inReview }));
    mocks.api.updateReturn.mockImplementation(async () => {
      serverNowHas(summary({ stage: inReview, reviewed_by: { id: 4, name: 'Example Checker' } }));
      return { ...summary(), stage: inReview, reviewed_by: { id: 4, name: 'Example Checker' } };
    });

    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    const stageSelect = within(table).getByLabelText('Status for Sample Taxpayer, 2026 1040') as HTMLSelectElement;
    await userEvent.selectOptions(stageSelect, '2');

    const dialog = await screen.findByRole('dialog', { name: 'Who should review this return?' });
    expect(mocks.api.moveReturn).not.toHaveBeenCalled();
    expect(stageSelect.value).toBe('1');
    await waitFor(() => expect(within(dialog).getByRole('option', { name: 'Example Checker' })).toBeTruthy());
    await userEvent.selectOptions(within(dialog).getByLabelText('Reviewer (optional)'), '4');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Send to In Review' }));

    await waitFor(() => expect(mocks.api.moveReturn).toHaveBeenCalledWith(71, 2, NO_EMAIL));
    expect(mocks.api.updateReturn).toHaveBeenCalledWith(71, { reviewed_by_id: 4 });
    expect(await screen.findByText('Sent Sample Taxpayer to In Review for Example Checker.')).toBeTruthy();
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(stageSelect.value).toBe('2');
  });

  it('sends to In Review without a reviewer when none is chosen, and changes nothing on Cancel', async () => {
    mocks.api.moveReturn.mockResolvedValue(moved({ ...summary(), stage: { id: 2, name: 'In Review', color: null, is_terminal: false } }));

    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    const stageSelect = within(table).getByLabelText('Status for Sample Taxpayer, 2026 1040') as HTMLSelectElement;

    await userEvent.selectOptions(stageSelect, '2');
    await userEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(mocks.api.moveReturn).not.toHaveBeenCalled();
    expect(stageSelect.value).toBe('1');

    await userEvent.selectOptions(stageSelect, '2');
    await userEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Send to In Review' }));
    await waitFor(() => expect(mocks.api.moveReturn).toHaveBeenCalledWith(71, 2, NO_EMAIL));
    expect(mocks.api.updateReturn).not.toHaveBeenCalled();
    expect(await screen.findByText('Sample Taxpayer moved to In Review.')).toBeTruthy();
  });

  it('gives the phone cards the same facts and pickers, and the client’s name opens the return', async () => {
    mocks.api.listReturns.mockResolvedValue({ items: [summary({ due_on: '2026-04-15', late: true })], page: 1, perPage: 50, total: 1 });
    renderList();
    const card = within(await screen.findByRole('list', { name: 'Returns' })).getByRole('listitem');
    expect(within(card).getByRole('link').textContent).toBe('Sample Taxpayer');
    expect(within(card).getByRole('link').getAttribute('href')).toBe('/tax/returns/71');
    expect(within(card).getByText('Prepare the return')).toBeTruthy();
    expect(within(card).getByText('2026 1040')).toBeTruthy();
    expect(within(card).getByText('Late · Apr 15, 2026')).toBeTruthy();
    expect((await within(card).findByLabelText('Status for Sample Taxpayer, 2026 1040') as HTMLSelectElement).value).toBe('1');
    expect((within(card).getByLabelText('Person assigned to Sample Taxpayer, 2026 1040') as HTMLSelectElement).value).toBe('3');
  });

  it('keeps the move when the reviewer can’t be saved, and links to the return to pick one', async () => {
    mocks.api.listStaffMembers.mockResolvedValue([{ id: 4, name: 'Example Checker' }]);
    const inReview = { id: 2, name: 'In Review', color: null, is_terminal: false };
    mocks.api.moveReturn.mockImplementation(async () => {
      serverNowHas(summary({ stage: inReview }));
      return moved({ ...summary(), stage: inReview });
    });
    mocks.api.updateReturn.mockRejectedValue(new ApiError('Reviewer is not on the Tax team', 422));

    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    const stageSelect = within(table).getByLabelText('Status for Sample Taxpayer, 2026 1040') as HTMLSelectElement;
    await userEvent.selectOptions(stageSelect, '2');
    const dialog = await screen.findByRole('dialog', { name: 'Who should review this return?' });
    await waitFor(() => expect(within(dialog).getByRole('option', { name: 'Example Checker' })).toBeTruthy());
    await userEvent.selectOptions(within(dialog).getByLabelText('Reviewer (optional)'), '4');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Send to In Review' }));

    expect(await screen.findByText(/Sample Taxpayer moved to In Review, but the reviewer couldn’t be assigned/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open return' }).getAttribute('href')).toBe('/tax/returns/71');
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(stageSelect.value).toBe('2');
  });

  it('uses the practice’s own name for its In Review stage in the prompt and the message', async () => {
    mocks.api.listWorkflowStages.mockResolvedValue([
      { id: 1, name: 'In Preparation', slug: 'in_preparation', description: null, color: null, position: 0, notify_client: false, is_active: true, requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none', platform_default_key: null },
      { id: 2, name: 'Partner QA', slug: 'partner_qa', description: null, color: null, position: 10, notify_client: false, is_active: true, requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none', platform_default_key: 'in_review' },
    ]);
    mocks.api.listStaffMembers.mockResolvedValue([{ id: 4, name: 'Example Checker' }]);
    mocks.api.moveReturn.mockResolvedValue(moved({ ...summary(), stage: { id: 2, name: 'Partner QA', color: null, is_terminal: false } }));
    mocks.api.updateReturn.mockResolvedValue({ ...summary(), stage: { id: 2, name: 'Partner QA', color: null, is_terminal: false }, reviewed_by: { id: 4, name: 'Example Checker' } });

    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    await userEvent.selectOptions(within(table).getByLabelText('Status for Sample Taxpayer, 2026 1040'), '2');
    const dialog = await screen.findByRole('dialog', { name: 'Who should review this return?' });
    expect(within(dialog).getByText(/is moving to Partner QA\./)).toBeTruthy();
    await waitFor(() => expect(within(dialog).getByRole('option', { name: 'Example Checker' })).toBeTruthy());
    await userEvent.selectOptions(within(dialog).getByLabelText('Reviewer (optional)'), '4');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Send to Partner QA' }));

    expect(await screen.findByText('Sent Sample Taxpayer to Partner QA for Example Checker.')).toBeTruthy();
    expect(mocks.api.moveReturn).toHaveBeenCalledWith(71, 2, NO_EMAIL);
  });

  it('asks who reviews it for the stage the server says is the review, when the firm made its own', async () => {
    const base = { description: null, color: null, notify_client: false, requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none' };
    mocks.api.listWorkflowStages.mockResolvedValue([
      { ...base, id: 1, name: 'In Preparation', slug: 'in_preparation', position: 0, is_active: true, platform_default_key: 'in_preparation', is_review_stage: false },
      { ...base, id: 2, name: 'In Review', slug: 'in_review', position: 10, is_active: false, platform_default_key: 'in_review', is_review_stage: false },
      { ...base, id: 3, name: 'Partner check', slug: 'partner_check', position: 11, is_active: true, platform_default_key: null, is_review_stage: true },
    ]);
    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    await userEvent.selectOptions(within(table).getByLabelText('Status for Sample Taxpayer, 2026 1040'), '3');
    expect(await screen.findByRole('dialog', { name: 'Who should review this return?' })).toBeTruthy();
    expect(mocks.api.moveReturn).not.toHaveBeenCalled();
  });

  it('sends a return to review once even when Send is tapped twice quickly', async () => {
    let finishMove: (value: unknown) => void = () => undefined;
    mocks.api.moveReturn.mockImplementation(() => new Promise((resolve) => { finishMove = resolve; }));

    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    await userEvent.selectOptions(within(table).getByLabelText('Status for Sample Taxpayer, 2026 1040'), '2');
    const send = within(await screen.findByRole('dialog')).getByRole('button', { name: 'Send to In Review' });
    act(() => {
      send.click();
      send.click();
    });
    finishMove(moved({ ...summary(), stage: { id: 2, name: 'In Review', color: null, is_terminal: false } }));

    expect(await screen.findByText('Sample Taxpayer moved to In Review.')).toBeTruthy();
    expect(mocks.api.moveReturn).toHaveBeenCalledTimes(1);
  });
});

describe('staying current', () => {
  const ben = summary({ id: 72, tax_client_id: 6, client_display_name: 'Cruz, Ben' });
  const ana = summary({ id: 73, tax_client_id: 7, client_display_name: 'Ada, Ana' });
  const page = (...items: TaxReturnSummary[]) => ({ items, page: 1, perPage: 50, total: items.length, counts: counts() });
  const names = () => within(screen.getByRole('table', { name: 'Returns' })).getAllByRole('row').slice(1).map((row) => within(row).getAllByRole('link')[0].textContent);
  const status = (name: string) => within(screen.getByRole('table', { name: 'Returns' })).getByLabelText(`Status for ${name}, 2026 1040`);
  const reviewed = { id: 2, name: 'In Review', color: null, is_terminal: false };
  async function aMinute(ms = 60_000) {
    await act(async () => { await vi.advanceTimersByTimeAsync(ms); });
  }
  beforeEach(() => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    mocks.api.listReturns.mockResolvedValue(page(summary(), ben));
  });
  afterEach(() => { vi.useRealTimers(); });

  it('shows somebody else’s change within a minute, in one request marked as a refresh', async () => {
    renderList('/tax/returns?due=late');
    await screen.findByRole('table', { name: 'Returns' });
    mocks.api.listReturns.mockClear();
    mocks.api.listReturns.mockResolvedValue(page(ana, summary({ stage: reviewed })));
    await aMinute();
    expect(mocks.api.listReturns).toHaveBeenCalledTimes(1);
    expect(mocks.api.listReturns).toHaveBeenCalledWith({ ...emptyFilters, due: 'late', state: 'open', refresh: true }, expect.any(AbortSignal));
    expect(names()).toEqual(['Ada, Ana', 'Sample Taxpayer']);
    expect((status('Sample Taxpayer') as HTMLInputElement).value).toBe('2');
  });

  it('changes rows where they stand while a picker is in use, and keeps the picker and the order', async () => {
    renderList();
    await screen.findByRole('table', { name: 'Returns' });
    const picker = status('Sample Taxpayer');
    act(() => picker.focus());
    mocks.api.listReturns.mockResolvedValue(page(ana, { ...ben, stage: reviewed }, summary({ stage: reviewed })));
    await aMinute();
    expect(names()).toEqual(['Sample Taxpayer', 'Cruz, Ben']);
    expect(document.activeElement).toBe(picker);
    expect((picker as HTMLInputElement).value).toBe('1');
    expect((status('Cruz, Ben') as HTMLInputElement).value).toBe('2');
    expect(screen.getByText('The list changed while you were using it.')).toBeTruthy();

    // Done with it: the newest order shows by itself.
    act(() => picker.blur());
    await aMinute(0);
    expect(names()).toEqual(['Ada, Ana', 'Cruz, Ben', 'Sample Taxpayer']);
    expect(screen.queryByText('The list changed while you were using it.')).toBeNull();
  });

  it('keeps a corrected name for when the picker in its row is let go', async () => {
    renderList();
    await screen.findByRole('table', { name: 'Returns' });
    const picker = status('Sample Taxpayer');
    act(() => picker.focus());
    mocks.api.listReturns.mockResolvedValue(page(summary({ client_display_name: 'Sample-Reyes Taxpayer' }), ben));
    await aMinute();
    expect(names()).toEqual(['Sample Taxpayer', 'Cruz, Ben']);
    expect(document.activeElement).toBe(picker);
    act(() => picker.blur());
    await aMinute(0);
    expect(names()).toEqual(['Sample-Reyes Taxpayer', 'Cruz, Ben']);
  });

  it('leaves chosen returns where they are until asked', async () => {
    renderList();
    await screen.findByRole('table', { name: 'Returns' });
    fireEvent.click(within(screen.getByRole('table', { name: 'Returns' })).getByLabelText('Select Cruz, Ben 2026 Individual · Form 1040'));
    mocks.api.listReturns.mockResolvedValue(page(ben, ana));
    await aMinute(75_000);
    expect(names()).toEqual(['Sample Taxpayer', 'Cruz, Ben']);
    fireEvent.click(screen.getByRole('button', { name: 'Show the latest' }));
    expect(names()).toEqual(['Cruz, Ben', 'Ada, Ana']);
    expect((within(screen.getByRole('table', { name: 'Returns' })).getByLabelText('Select Cruz, Ben 2026 Individual · Form 1040') as HTMLInputElement).checked).toBe(true);
  });

  it('keeps the old total until the new list shows, then unticks returns that left it', async () => {
    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    const tick = (name: string) => fireEvent.click(within(table).getByLabelText(`Select ${name} 2026 Individual · Form 1040`));
    tick('Sample Taxpayer');
    tick('Cruz, Ben');
    mocks.api.listReturns.mockResolvedValue(page(ben));
    await aMinute(75_000);
    expect(names()).toEqual(['Sample Taxpayer', 'Cruz, Ben']);
    expect(screen.getByText(/1–2 of 2/)).toBeTruthy();
    expect(screen.getByText('Selected 2 of 2')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Show the latest' }));
    expect(names()).toEqual(['Cruz, Ben']);
    expect(screen.getByText(/1–1 of 1/)).toBeTruthy();
    expect(screen.getByText('A return you’d selected left this page, so it isn’t selected now.')).toBeTruthy();
    expect(screen.getByText('Selected 1 of 1')).toBeTruthy();
  });

  it('unticks a return that left while the list couldn’t load', async () => {
    renderList();
    const table = await screen.findByRole('table', { name: 'Returns' });
    fireEvent.click(within(table).getByLabelText('Select Cruz, Ben 2026 Individual · Form 1040'));
    mocks.api.updateReturn.mockResolvedValue({ ...summary(), assigned_to: null });
    mocks.api.listReturns.mockRejectedValueOnce(new ApiError('Down', 503));
    await act(async () => { fireEvent.change(within(table).getByLabelText('Person assigned to Sample Taxpayer, 2026 1040'), { target: { value: '' } }); });
    mocks.api.listReturns.mockResolvedValue(page(summary({ assigned_to: null }), ana));
    fireEvent.click(await screen.findByRole('button', { name: 'Try again' }));
    await screen.findByRole('table', { name: 'Returns' });
    expect(names()).toEqual(['Sample Taxpayer', 'Ada, Ana']);
    expect(screen.queryByText(/^Selected/)).toBeNull();
    expect(screen.getByText('A return you’d selected left this page, so it isn’t selected now.')).toBeTruthy();
  });

  it('never undoes a change that is being saved', async () => {
    renderList();
    await screen.findByRole('table', { name: 'Returns' });
    let finish: (value: unknown) => void = () => undefined;
    mocks.api.moveReturn.mockReturnValue(new Promise((resolve) => { finish = resolve; }));
    mocks.api.listReturns.mockClear();
    fireEvent.change(status('Cruz, Ben'), { target: { value: '4' } });
    await aMinute(150_000);
    expect(mocks.api.listReturns).not.toHaveBeenCalled();
    await act(async () => { finish(moved({ ...ben, stage: { id: 4, name: 'Complete', color: null, is_terminal: true } })); });
    expect(mocks.api.listReturns).toHaveBeenCalledTimes(1);
  });

  it('drops an answer that was asked for before a change was saved', async () => {
    renderList();
    await screen.findByRole('table', { name: 'Returns' });
    let late: (value: unknown) => void = () => undefined;
    mocks.api.listReturns.mockReturnValueOnce(new Promise((resolve) => { late = resolve; }));
    await aMinute();
    mocks.api.updateReturn.mockResolvedValue({ ...ben, assigned_to: null });
    mocks.api.listReturns.mockResolvedValue(page(summary(), { ...ben, assigned_to: null }));
    const person = within(screen.getByRole('table', { name: 'Returns' })).getByLabelText('Person assigned to Cruz, Ben, 2026 1040');
    await act(async () => { fireEvent.change(person, { target: { value: '' } }); });
    await act(async () => { late(page(summary(), ben)); });
    expect((within(screen.getByRole('table', { name: 'Returns' })).getByLabelText('Person assigned to Cruz, Ben, 2026 1040') as HTMLInputElement).value).toBe('');
  });

  it('keeps the list and says it may be out of date when a refresh fails', async () => {
    renderList();
    await screen.findByRole('table', { name: 'Returns' });
    mocks.api.listReturns.mockRejectedValue(new ApiError('Down', 503));
    await aMinute();
    expect(screen.getByText('We couldn’t check for changes, so this list may be out of date. We’ll keep trying.')).toBeTruthy();
    expect(names()).toEqual(['Sample Taxpayer', 'Cruz, Ben']);
    mocks.api.listReturns.mockResolvedValue(page(ben));
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Check now' })); });
    await aMinute(0);
    expect(names()).toEqual(['Cruz, Ben']);
    expect(screen.queryByText(/may be out of date/)).toBeNull();
  });

  it('takes the list off the screen when access has ended', async () => {
    renderList();
    await screen.findByRole('table', { name: 'Returns' });
    mocks.api.listReturns.mockRejectedValue(new ApiError('Forbidden', 403));
    await aMinute();
    expect(await screen.findByText('Returns couldn’t be loaded. Check your connection and try again.')).toBeTruthy();
    expect(screen.queryByText('Cruz, Ben')).toBeNull();
  });

  it('doesn’t ask while the tab is hidden', async () => {
    renderList();
    await screen.findByRole('table', { name: 'Returns' });
    mocks.api.listReturns.mockClear();
    const hidden = vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('hidden');
    await aMinute(300_000);
    expect(mocks.api.listReturns).not.toHaveBeenCalled();
    hidden.mockReturnValue('visible');
    await act(async () => { document.dispatchEvent(new Event('visibilitychange')); });
    expect(mocks.api.listReturns).toHaveBeenCalledTimes(1);
    hidden.mockRestore();
  });
});
