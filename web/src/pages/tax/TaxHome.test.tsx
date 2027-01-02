// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import { ApiError } from '@/services/api';
import type { TaxClientSummary, TaxHomeData, TaxNextUpItem, TaxReturnSummary, TaxWorkflowStage } from '@/services/tax-practice';
import type { DailyTask } from '@/services/tax-practice-work';
import { TaxHome } from './TaxHome';

const mocks = vi.hoisted(() => ({
  taxApi: {
    uploadDocument: vi.fn(), getHome: vi.fn(), listReturns: vi.fn(), listStaffMembers: vi.fn(), listWorkflowStages: vi.fn(), listClients: vi.fn(), startReturn: vi.fn(),
  },
  workApi: { updateDailyTask: vi.fn() },
  accessApi: { shareRequests: vi.fn() },
  whosWorking: vi.fn(),
  companies: [] as Record<string, unknown>[],
}));

vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks.taxApi }));
vi.mock('@/services/tax-practice-work', () => ({ taxWorkApi: mocks.workApi }));
vi.mock('@/services/tax-portal-access', () => ({ taxPortalAccessApi: mocks.accessApi }));
vi.mock('@/services/timekeeping-today', () => ({ getFirmWhosWorking: mocks.whosWorking }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: null }) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ companies: mocks.companies }) }));

const context = {
  organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 7, grant_id: 4, tax_role: 'admin' as const,
};
const STAGES = [{
  id: 1, name: 'Intake', slug: 'intake', description: null, color: '#3B82F6', position: 10, notify_client: false, is_active: true,
  requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none',
  platform_default_key: 'intake_received',
}] as unknown as TaxWorkflowStage[];

const taxReturn = (overrides: Partial<TaxReturnSummary>): TaxReturnSummary => ({
  id: 10, tax_client_id: 1, client_display_name: 'Toves, Mina', tax_year: 2026, return_type: 'individual', form_type: '1040', jurisdiction: 'both',
  due_on: '2027-04-15', late: false, filed_at: null, stage: { id: 1, name: 'Intake', color: null, is_terminal: false },
  next_step: { key: 'prepare', waiting_on: 'us', text: 'Prepare the return', detail: 'Joel has it.' }, ...overrides,
});
const item = (overrides: Partial<TaxReturnSummary>, extra: Partial<TaxNextUpItem> = {}): TaxNextUpItem =>
  ({ reason: 'own', new_paper: false, return: taxReturn(overrides), ...extra });
const task = (overrides: Partial<DailyTask>): DailyTask => ({
  id: 50, task_date: '2027-01-02', title: 'Call about the extension', description: null, priority: 'normal', status: 'in_progress', done: false, position: 1,
  due_on: null, assigned_to_id: 7, created_by_id: 7, completed_at: null, completed_by_id: null, tax_client_id: 1, tax_client_name: 'Toves, Mina',
  practice_service_type_id: null, tax_return_id: null, copied_from_id: null, created_at: '', updated_at: '', ...overrides,
});
const client = (overrides: Partial<TaxClientSummary>): TaxClientSummary => ({
  id: 1, client_type: 'individual', display_name: 'Toves, Mina', first_name: 'Mina', last_name: 'Toves', business_name: null, email: null, phone: '671-555-0142',
  filing_status: null, system_kind: null, internal: false, archived: false, archived_at: null, created_at: '', updated_at: '', ...overrides,
});

const FOUR = [
  item({ id: 11, client_display_name: 'Harbor Kitchen LLC', return_type: 'notice', form_type: 'Proposed changes', agency_name: 'IRS', notice_number: 'CP2000', due_on: '2027-01-05',
    next_step: { key: 'letter', waiting_on: 'us', text: 'Answer the letter', detail: 'Answer by Jan 5. Joel has it.' } }, { reason: 'letter' }),
  item({ id: 12, client_display_name: 'Cruz, Ben', late: true, due_on: '2026-10-15' }, { reason: 'late' }),
  item({ id: 13, client_display_name: 'Santos, Ray' }, { reason: 'new_paper', new_paper: true }),
  item({ id: 14, client_display_name: 'Ada, Joel' }),
];
function homeOf(overrides: Partial<TaxHomeData> = {}): TaxHomeData {
  return {
    today: '2027-01-02', counts: { total: 40, open: 30, late: 3, mine: 9, waiting_for_my_review: 0, due_soon: 2, due_thirty_days: 4, nobody: 6, unpaid: 5 },
    stages: [
      { stage_id: 5, name: 'Waiting on a pen', kind: 'sign', count: 4 }, { stage_id: 6, name: 'Send it in', kind: 'file', count: 2 },
      { stage_id: 7, name: 'Front desk', kind: 'pickup', count: 1 }, { stage_id: 8, name: 'By mail', kind: 'pickup', count: 0 },
    ],
    next_up: { total: 9, skipped: 0, items: FOUR }, tasks: [task({}), task({ id: 51, title: 'Scan the W-2', tax_client_id: null })], ...overrides,
  };
}

function Where() {
  const location = useLocation();
  return <p data-testid="where">{location.pathname}{location.search}</p>;
}

function renderHome() {
  return render(
    <MemoryRouter initialEntries={['/tax']}>
      <TaxPracticeContextProvider value={context}>
        <Where />
        <Routes><Route path="/tax" element={<TaxHome />} /><Route path="*" element={<p>Another page</p>} /></Routes>
      </TaxPracticeContextProvider>
    </MemoryRouter>,
  );
}
const where = () => screen.getByTestId('where').textContent;
const nextCard = () => screen.getByRole('region', { name: 'Your next one' });
/** A minute passes with the page open. */
async function aMinute(ms = 60_000) {
  await act(async () => { await vi.advanceTimersByTimeAsync(ms); });
}

beforeEach(() => {
  sessionStorage.clear();
  mocks.companies = [];
  Object.values(mocks.taxApi).forEach((mock) => mock.mockReset());
  mocks.workApi.updateDailyTask.mockReset();
  mocks.whosWorking.mockReset();
  mocks.taxApi.getHome.mockResolvedValue(homeOf());
  mocks.taxApi.listStaffMembers.mockResolvedValue([]);
  mocks.taxApi.listWorkflowStages.mockResolvedValue(STAGES);
  mocks.taxApi.listClients.mockResolvedValue({ items: [], page: 1, perPage: 5, total: 0 });
  mocks.taxApi.listReturns.mockResolvedValue({ items: [], page: 1, perPage: 5, total: 0 });
  mocks.accessApi.shareRequests.mockResolvedValue({ share_requests: [], can_invite: false });
});
afterEach(() => {
  cleanup();
  vi.useRealTimers();
});

describe('Who are you helping?', () => {
  it('finds someone by phone, shows what their open return needs, and opens the first with Enter', async () => {
    mocks.taxApi.listClients.mockResolvedValue({ items: [
      client({ open_return: taxReturn({ late: true }), open_return_count: 2 }), client({ id: 2, display_name: 'Toves, Ben', phone: null, archived: true, open_return: null, open_return_count: 0 }),
    ], page: 1, perPage: 5, total: 2 });
    mocks.taxApi.listReturns.mockResolvedValue({ items: [taxReturn({ id: 77 })], page: 1, perPage: 5, total: 1 });
    renderHome();
    const box = screen.getByRole('combobox', { name: 'Who are you helping?' });
    await userEvent.type(box, '0142');
    const found = await screen.findAllByRole('option');
    // Their return isn't listed a second time under it.
    expect(found).toHaveLength(2);
    expect(found[0].textContent).toContain('Toves, Mina 671-555-0142');
    expect(found[0].textContent).toContain('Late. 2026 1040: Prepare the return (and 1 more open)');
    expect(found[0].textContent).toContain('Intake');
    expect(found[1].textContent).toContain('No phone saved · Archived');
    expect(found[1].textContent).toContain('No returns yet');
    expect(mocks.taxApi.listClients).toHaveBeenCalledWith({ q: '0142', archived: 'all', per_page: 5, with_open_return: true }, expect.anything());
    expect(box.getAttribute('aria-activedescendant')).toBe(found[0].id);
    await userEvent.keyboard('{Enter}');
    expect(where()).toBe('/tax/clients/1');
  });

  it('names an open letter under its client the same way as the letter itself', async () => {
    const letter = { return_type: 'notice', jurisdiction: 'guam', next_step: { key: 'letter', waiting_on: 'us' as const, text: 'Answer the letter', detail: null } };
    mocks.taxApi.listClients.mockResolvedValue({ items: [
      client({ open_return: taxReturn({ ...letter, form_type: 'Proposed changes', agency_name: 'IRS', notice_number: 'CP2000' }), open_return_count: 1 }),
      client({ id: 2, display_name: 'Toves, Ben', open_return: taxReturn({ ...letter, form_type: 'Letter to read' }), open_return_count: 1 }),
    ], page: 1, perPage: 5, total: 2 });
    renderHome();
    await userEvent.type(screen.getByRole('combobox'), 'toves');
    const found = await screen.findAllByRole('option');
    expect(found[0].textContent).toContain('Letter CP2000 · IRS · Proposed changes: Answer the letter');
    expect(found[1].textContent).toContain('Letter · Guam (DRT): Answer the letter');
  });

  it('moves with the arrows, and opens the first one when Enter comes before the answer', async () => {
    const pair = { items: [client({}), client({ id: 2, display_name: 'Toves, Ben' })], page: 1, perPage: 5, total: 2 };
    mocks.taxApi.listClients.mockResolvedValue(pair);
    const view = renderHome();
    await userEvent.type(screen.getByRole('combobox'), 'toves');
    await screen.findAllByRole('option');
    await userEvent.keyboard('{ArrowDown}{ArrowDown}');
    expect(screen.getAllByRole('option')[1].getAttribute('aria-selected')).toBe('true');
    await userEvent.keyboard('{Enter}');
    expect(where()).toBe('/tax/clients/2');

    view.unmount();
    renderHome();
    await userEvent.type(screen.getByRole('combobox'), 'toves{Enter}');
    expect(where()).toBe('/tax');
    await waitFor(() => expect(where()).toBe('/tax/clients/1'));
  });

  it('doesn’t open anyone when the answer comes after they’ve gone on to something else', async () => {
    let answer: (value: unknown) => void = () => undefined;
    mocks.taxApi.listClients.mockReturnValue(new Promise((resolve) => { answer = resolve; }));
    renderHome();
    await screen.findByText('9 things to do');
    await userEvent.type(screen.getByRole('combobox'), 'toves{Enter}');
    await waitFor(() => expect(mocks.taxApi.listClients).toHaveBeenCalled());
    await userEvent.click(screen.getByRole('button', { name: 'A letter came in' }));
    expect(screen.getByRole('dialog')).toBeTruthy();
    await act(async () => { answer({ items: [client({})], page: 1, perPage: 5, total: 1 }); });
    expect(where()).toBe('/tax');
    expect(screen.getByRole('dialog')).toBeTruthy();
  });

  it('finds a letter by its number', async () => {
    mocks.taxApi.listReturns.mockResolvedValue({ items: [FOUR[0].return], page: 1, perPage: 5, total: 1 });
    renderHome();
    await userEvent.type(screen.getByRole('combobox'), 'CP2000');
    expect((await screen.findByRole('option')).textContent).toContain('Harbor Kitchen LLC Letter CP2000 · IRS · Proposed changesAnswer the letter');
    await userEvent.keyboard('{Enter}');
    expect(where()).toBe('/tax/returns/11');
  });

  it('says when nobody matches, and starts someone new with what was typed', async () => {
    sessionStorage.setItem('tax-practice:7:1:start-return-draft', JSON.stringify({ first_name: 'Somebody', last_name: 'Else' }));
    renderHome();
    await userEvent.type(screen.getByRole('combobox'), 'rosa quan');
    expect(await screen.findByText('Nobody matches “rosa quan”. Try the last name, or the end of their phone number.')).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Add “rosa quan” as someone new' }));
    const dialog = await screen.findByRole('dialog', { name: 'New return' });
    expect((within(dialog).getByLabelText('First name') as HTMLInputElement).value).toBe('Rosa');
    expect((within(dialog).getByLabelText('Last name') as HTMLInputElement).value).toBe('Quan');
  });

  it.each(['123-45-6789', '900 70 1234', '12-3456789', '123456789', 'Mina 123-45-6789'])('never searches for or keeps a tax number: %s', async (text) => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    renderHome();
    const box = screen.getByRole('combobox');
    const live = within(box.closest('div')?.parentElement as HTMLElement).getByRole('status');
    fireEvent.change(box, { target: { value: text } });
    fireEvent.keyDown(box, { key: 'Enter' });
    await aMinute(1_000);
    // The same live region as before anything was typed, so it's read out.
    expect(live.textContent).toBe('You can’t search by tax number. Use a name, phone or letter number.');
    expect(mocks.taxApi.listClients).not.toHaveBeenCalled();
    expect(mocks.taxApi.listReturns).not.toHaveBeenCalled();
    expect(screen.queryByRole('button', { name: /as someone new/ })).toBeNull();
    expect(JSON.stringify({ ...sessionStorage })).not.toMatch(/\d{4}/);
  });

  it('says when the search isn’t working, and tries again', async () => {
    mocks.taxApi.listClients.mockRejectedValueOnce(new Error('offline'));
    renderHome();
    await userEvent.type(screen.getByRole('combobox'), 'toves');
    expect(await screen.findByText('Search isn’t working right now. Check your connection and try again.')).toBeTruthy();
    mocks.taxApi.listClients.mockResolvedValue({ items: [client({})], page: 1, perPage: 5, total: 1 });
    await userEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect((await screen.findByRole('option')).textContent).toContain('Toves, Mina');
  });

  it('still looks for clients when the rest of the page can’t load', async () => {
    mocks.taxApi.getHome.mockRejectedValueOnce(new Error('offline'));
    mocks.taxApi.listClients.mockResolvedValue({ items: [client({})], page: 1, perPage: 5, total: 1 });
    renderHome();
    expect(await screen.findByText(/Your work couldn’t be loaded/)).toBeTruthy();
    await userEvent.type(screen.getByRole('combobox'), 'toves');
    expect(await screen.findByRole('option')).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByRole('region', { name: 'Your next one' })).toBeTruthy();
  });
});

describe('the line of counts', () => {
  it('opens the list each count stands for, by what a stage is', async () => {
    mocks.taxApi.getHome.mockResolvedValue(homeOf({ counts: { ...homeOf().counts, waiting_for_my_review: 2 } }));
    renderHome();
    const line = await screen.findByRole('group', { name: 'Jump to returns' });
    expect(within(line).getAllByRole('link').map((link) => [link.textContent, link.getAttribute('href')])).toEqual([
      ['Late 3', '/tax/returns?due=late'], ['Waiting for my review 2', '/tax/returns?review=me'], ['Mine 9', '/tax/returns?assigned=me'],
      ['Ready to sign 4', '/tax/returns?stage=5'], ['To file 2', '/tax/returns?stage=6'], ['Front desk 1', '/tax/returns?stage=7'], ['By mail 0', '/tax/returns?stage=8'],
    ]);
    expect(screen.getByRole('link', { name: '2 due in 7 days' }).getAttribute('href')).toBe('/tax/returns?due=week');
    expect(screen.getByRole('link', { name: '4 due in 30 days' }).getAttribute('href')).toBe('/tax/returns?due=month');
    expect(screen.getByRole('link', { name: '6 with no one assigned' }).getAttribute('href')).toBe('/tax/returns?assigned=none');
    expect(screen.getByRole('link', { name: '5 with an unpaid balance' }).getAttribute('href')).toBe('/tax/returns?balance=unpaid&state=all');
  });

  it('leaves out my reviews when there are none', async () => {
    renderHome();
    await screen.findByRole('group', { name: 'Jump to returns' });
    expect(screen.queryByText('Waiting for my review')).toBeNull();
  });
});

describe('your next one', () => {
  it('names it, says what it is and what to do, then the next three', async () => {
    renderHome();
    const card = await screen.findByRole('region', { name: 'Your next one' });
    expect(within(card).getByText('9 things to do')).toBeTruthy();
    expect(within(card).getByRole('heading', { level: 3 }).textContent).toContain('Harbor Kitchen LLC');
    expect(card.textContent).toContain('Letter CP2000 · IRS · Proposed changes');
    expect(card.textContent).toContain('Answer the letter. Answer by Jan 5. Joel has it.');
    expect(within(card).getByRole('link', { name: 'Open it' }).getAttribute('href')).toBe('/tax/returns/11');
    expect(within(card).getAllByRole('listitem').map((row) => row.textContent)).toEqual([
      'Then: Cruz, Ben, late. Prepare the return', 'Then: Santos, Ray, Prepare the return New paper', 'Then: Ada, Joel, Prepare the return',
    ]);
  });

  it('says what the letters after it are about, and nothing for one nobody has described', async () => {
    const letter = { return_type: 'notice', jurisdiction: 'guam', next_step: { key: 'letter', waiting_on: 'us' as const, text: 'Answer the letter', detail: null } };
    mocks.taxApi.getHome.mockResolvedValue(homeOf({ next_up: { total: 4, skipped: 0, items: [
      item({ ...letter, id: 20, form_type: 'Letter to read', notice_number: null, due_on: null }, { reason: 'letter' }),
      item({ ...letter, id: 21, form_type: 'Missing W-2', due_on: '2027-01-06' }, { reason: 'letter' }),
      item({ ...letter, id: 22, form_type: 'Missing W-2', due_on: '2026-12-20', late: true }, { reason: 'letter' }),
      item({ ...letter, id: 23, form_type: 'Letter to read', due_on: null }),
    ] } }));
    renderHome();
    const card = await screen.findByRole('region', { name: 'Your next one' });
    expect(within(card).getByText('Letter · Guam (DRT)')).toBeTruthy();
    expect(within(card).getAllByRole('listitem').map((row) => row.textContent)).toEqual([
      'Then: Toves, Mina, letter to answer by Jan 6, 2027 (Missing W-2)', 'Then: Toves, Mina, late. Letter (Missing W-2): Answer the letter',
      'Then: Toves, Mina, Letter: Answer the letter',
    ]);
  });

  it('skips one for this visit and this person only, and brings it back', async () => {
    renderHome();
    await screen.findByText('9 things to do');
    mocks.taxApi.getHome.mockResolvedValue(homeOf({ next_up: { total: 9, skipped: 1, items: [...FOUR.slice(1), item({ id: 15, client_display_name: 'Fifth, One' })] } }));
    await userEvent.click(screen.getByRole('button', { name: 'Skip for now' }));
    expect(within(nextCard()).getByRole('heading', { level: 3 }).textContent).toContain('Cruz, Ben');
    expect(nextCard().textContent).toContain('Late, was due');
    expect(await screen.findByText(/Fifth, One/)).toBeTruthy();
    expect(nextCard().textContent).toContain('1 skipped. Show it again');
    expect(mocks.taxApi.getHome).toHaveBeenLastCalledWith({ skip: [11], refresh: false }, expect.anything());
    expect(sessionStorage.getItem('tax-practice:7:1:home-skipped')).toBe('[11]');
    expect(localStorage).toHaveLength(0);

    mocks.taxApi.getHome.mockResolvedValue(homeOf());
    await userEvent.click(screen.getByRole('button', { name: 'Show it again' }));
    await waitFor(() => expect(within(nextCard()).getByRole('heading', { level: 3 }).textContent).toContain('Harbor Kitchen LLC'));
    expect(sessionStorage.getItem('tax-practice:7:1:home-skipped')).toBeNull();
  });

  it('drops an older skip’s answer, and stops asking when the page closes', async () => {
    const view = renderHome();
    await screen.findByText('9 things to do');
    const answers: ((value: TaxHomeData) => void)[] = [];
    mocks.taxApi.getHome.mockImplementation(() => new Promise((resolve) => { answers.push(resolve); }));
    fireEvent.click(screen.getByRole('button', { name: 'Skip for now' }));
    fireEvent.click(screen.getByRole('button', { name: 'Skip for now' }));
    const signals = mocks.taxApi.getHome.mock.calls.slice(-2).map((call) => call[1] as AbortSignal);
    expect(signals.map((signal) => signal.aborted)).toEqual([true, false]);
    await act(async () => { answers[1](homeOf({ next_up: { total: 9, skipped: 2, items: FOUR.slice(2) } })); });
    await act(async () => { answers[0](homeOf({ next_up: { total: 50, skipped: 1, items: FOUR.slice(1) } })); });
    expect(nextCard().textContent).toContain('9 things to do');
    fireEvent.click(screen.getByRole('button', { name: 'Skip for now' }));
    view.unmount();
    expect((mocks.taxApi.getHome.mock.lastCall?.[1] as AbortSignal).aborted).toBe(true);
  });

  it('takes the page down when a skip finds the login has ended', async () => {
    renderHome();
    await screen.findByText('9 things to do');
    mocks.taxApi.getHome.mockRejectedValue(new ApiError('Signed out', 401));
    fireEvent.click(screen.getByRole('button', { name: 'Skip for now' }));
    expect(await screen.findByText(/Your work couldn’t be loaded/)).toBeTruthy();
    expect(screen.queryByText('Cruz, Ben')).toBeNull();
  });

  it('reads out the next one and “nothing is waiting” in the same place', async () => {
    renderHome();
    const live = (await screen.findByRole('heading', { name: 'Harbor Kitchen LLC' })).closest('[aria-live]');
    mocks.taxApi.getHome.mockResolvedValue(homeOf({ next_up: { total: 1, skipped: 1, items: [] } }));
    fireEvent.click(screen.getByRole('button', { name: 'Skip for now' }));
    await waitFor(() => expect(live?.textContent).toContain('You’ve skipped everything'));
    expect(live?.isConnected).toBe(true);
  });

  it('says plainly when nothing waits, when all of it was skipped, and on a firm’s first day', async () => {
    mocks.taxApi.getHome.mockResolvedValueOnce(homeOf({ next_up: { total: 0, skipped: 0, items: [] } }));
    const view = renderHome();
    expect(await screen.findByText('Nothing is waiting for you right now.')).toBeTruthy();
    view.unmount();
    mocks.taxApi.getHome.mockResolvedValueOnce(homeOf({ next_up: { total: 2, skipped: 2, items: [] } }));
    const skippedAll = renderHome();
    expect(await screen.findByText('You’ve skipped everything that was waiting for you (2).')).toBeTruthy();
    skippedAll.unmount();
    const none = { total: 0, open: 0, late: 0, mine: 0, waiting_for_my_review: 0, due_soon: 0, nobody: 0, unpaid: 0 };
    mocks.taxApi.getHome.mockResolvedValueOnce(homeOf({ counts: none, stages: [], tasks: [], next_up: { total: 0, skipped: 0, items: [] } }));
    renderHome();
    expect(await screen.findByText(/No returns yet\./)).toBeTruthy();
    expect(screen.getByText('No tasks for you today.')).toBeTruthy();
  });
});

describe('today’s tasks', () => {
  it('ticks one off in place, and puts back what it was', async () => {
    renderHome();
    const box = await screen.findByRole('checkbox', { name: 'Call about the extension' });
    mocks.workApi.updateDailyTask.mockImplementation((id: number, input: { status: string }) => Promise.resolve(task({ id, status: input.status as DailyTask['status'], done: input.status === 'completed' })));
    await userEvent.click(box);
    expect((box as HTMLInputElement).checked).toBe(true);
    expect(mocks.workApi.updateDailyTask).toHaveBeenLastCalledWith(50, { status: 'completed' });
    await waitFor(() => expect(box.getAttribute('aria-busy')).toBeNull());
    await userEvent.click(box);
    expect((box as HTMLInputElement).checked).toBe(false);
    expect(mocks.workApi.updateDailyTask).toHaveBeenLastCalledWith(50, { status: 'in_progress' });
    expect(screen.getByRole('link', { name: 'Open client for Call about the extension' }).getAttribute('href')).toBe('/tax/clients/1');
    expect(screen.getByRole('link', { name: 'Everyone’s' }).getAttribute('href')).toBe('/tax/daily-tasks');
  });

  it('says how many there are when they don’t all fit, and where the rest are', async () => {
    mocks.taxApi.getHome.mockResolvedValue(homeOf({ task_total: 31 }));
    renderHome();
    const note = await screen.findByText(/Showing 2 of your 31 tasks/);
    expect(within(note).getByRole('link', { name: 'Daily tasks' }).getAttribute('href')).toBe('/tax/daily-tasks');
    cleanup();
    mocks.taxApi.getHome.mockResolvedValue(homeOf({ task_total: 2 }));
    renderHome();
    await screen.findByText('Scan the W-2');
    expect(screen.queryByText(/Showing/)).toBeNull();
  });

  it('saves a double press once', async () => {
    renderHome();
    const box = await screen.findByRole('checkbox', { name: 'Call about the extension' });
    mocks.workApi.updateDailyTask.mockReturnValue(new Promise(() => undefined));
    // Both before React draws the page again.
    act(() => { box.click(); box.click(); });
    expect(mocks.workApi.updateDailyTask).toHaveBeenCalledTimes(1);
  });

  it('puts the tick back when it wasn’t saved, and says so', async () => {
    renderHome();
    const box = await screen.findByRole('checkbox', { name: 'Scan the W-2' });
    mocks.workApi.updateDailyTask.mockRejectedValue(new ApiError('Offline', 0));
    await userEvent.click(box);
    expect(await screen.findByText('We couldn’t tell whether “Scan the W-2” was saved. Check your connection and try again.')).toBeTruthy();
    expect((box as HTMLInputElement).checked).toBe(false);
  });
});

describe('staying current', () => {
  beforeEach(() => { vi.useFakeTimers({ shouldAdvanceTime: true }); });

  const changed = () => homeOf({
    counts: { ...homeOf().counts, late: 4 }, next_up: { total: 10, skipped: 0, items: [item({ id: 20, client_display_name: 'New, First' }, { new_paper: true }), ...FOUR.slice(0, 3)] },
  });

  it('shows a change by someone else within a minute, in one request marked as a refresh', async () => {
    renderHome();
    await screen.findByText('9 things to do');
    expect(mocks.taxApi.getHome).toHaveBeenCalledTimes(1);
    mocks.taxApi.getHome.mockResolvedValue(changed());
    await aMinute();
    expect(mocks.taxApi.getHome).toHaveBeenCalledTimes(2);
    expect(mocks.taxApi.getHome).toHaveBeenLastCalledWith({ skip: [], refresh: true }, expect.anything());
    expect(within(nextCard()).getByRole('heading', { level: 3 }).textContent).toContain('New, First');
    expect(screen.getByRole('link', { name: 'Late 4' })).toBeTruthy();
  });

  it('holds the next one while the keyboard is on it, and shows the newest when asked', async () => {
    renderHome();
    const open = await screen.findByRole('link', { name: 'Open it' });
    // jsdom never says the keyboard put the focus there; a browser does.
    open.matches = (selector: string) => selector === ':focus-visible' || Element.prototype.matches.call(open, selector);
    act(() => { open.focus(); });
    mocks.taxApi.getHome.mockResolvedValue(changed());
    await aMinute();
    expect(within(nextCard()).getByRole('heading', { level: 3 }).textContent).toContain('Harbor Kitchen LLC');
    expect(document.activeElement).toBe(open);
    expect(screen.getByRole('link', { name: 'Late 4' })).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Show the latest' }));
    expect(within(nextCard()).getByRole('heading', { level: 3 }).textContent).toContain('New, First');
  });

  it('keeps the page and says it may be out of date when a refresh fails, then recovers', async () => {
    renderHome();
    await screen.findByText('9 things to do');
    mocks.taxApi.getHome.mockRejectedValue(new ApiError('Down', 503));
    await aMinute();
    expect(screen.getByText(/it may be out of date\. We’ll keep trying/)).toBeTruthy();
    expect(within(nextCard()).getByRole('heading', { level: 3 }).textContent).toContain('Harbor Kitchen LLC');
    mocks.taxApi.getHome.mockResolvedValue(homeOf());
    fireEvent.click(screen.getByRole('button', { name: 'Check now' }));
    await waitFor(() => expect(screen.queryByText(/it may be out of date/)).toBeNull());
  });

  it('takes everything off the page when access has ended', async () => {
    renderHome();
    await screen.findByText('9 things to do');
    mocks.taxApi.getHome.mockRejectedValue(new ApiError('Forbidden', 403));
    await aMinute();
    expect(await screen.findByText(/Your work couldn’t be loaded/)).toBeTruthy();
    expect(screen.queryByText('Harbor Kitchen LLC')).toBeNull();
  });

  it('shows a tick straight away on a list that is being held', async () => {
    renderHome();
    const box = await screen.findByRole('checkbox', { name: 'Call about the extension' }) as HTMLInputElement;
    box.matches = (selector: string) => selector === ':focus-visible' || Element.prototype.matches.call(box, selector);
    act(() => { box.focus(); });
    // Somebody else took this one off the list and added another.
    mocks.taxApi.getHome.mockResolvedValue(homeOf({ tasks: [task({ id: 51, title: 'Scan the W-2' }), task({ id: 52, title: 'New one' })] }));
    await aMinute();
    expect(screen.getByText(/Your tasks changed\./)).toBeTruthy();
    for (const [id, title] of [[50, 'Call about the extension'], [51, 'Scan the W-2']] as const) {
      mocks.workApi.updateDailyTask.mockResolvedValue(task({ id, title, status: 'completed', done: true }));
      const tick = screen.getByRole('checkbox', { name: title }) as HTMLInputElement;
      await act(async () => { fireEvent.click(tick); });
      expect(tick.checked).toBe(true);
    }
    expect(screen.queryByText('New one')).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Show the latest' }));
    expect((screen.getByRole('checkbox', { name: 'Scan the W-2' }) as HTMLInputElement).checked).toBe(true);
    expect(screen.getByText('New one')).toBeTruthy();
  });

  it('counts the tasks on screen while a change to them is being held', async () => {
    renderHome();
    const box = await screen.findByRole('checkbox', { name: 'Call about the extension' }) as HTMLInputElement;
    box.matches = (selector: string) => selector === ':focus-visible' || Element.prototype.matches.call(box, selector);
    act(() => { box.focus(); });
    mocks.taxApi.getHome.mockResolvedValue(homeOf({ task_total: 3, tasks: [...homeOf().tasks, task({ id: 52, title: 'New one' })] }));
    await aMinute();
    expect(screen.getByText(/Your tasks changed\./)).toBeTruthy();
    expect(screen.queryByText(/Showing 2 of/)).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Show the latest' }));
    expect(screen.getByText('New one')).toBeTruthy();
    expect(screen.queryByText(/Showing/)).toBeNull();
  });

  it('doesn’t call the page out of date for an older check that failed after a change made here', async () => {
    renderHome();
    await screen.findByText('9 things to do');
    let fail: (error: Error) => void = () => undefined;
    mocks.taxApi.getHome.mockImplementationOnce(() => new Promise((_, reject) => { fail = reject; }));
    await aMinute();
    fireEvent.click(screen.getByRole('button', { name: /^Skip/ }));
    await act(async () => { fail(new ApiError('Down', 503)); });
    expect(screen.queryByText(/it may be out of date/)).toBeNull();
  });

  it('keeps a tick when a refresh brings another task while the list is in use, and the next press undoes it', async () => {
    renderHome();
    const box = await screen.findByRole('checkbox', { name: 'Call about the extension' }) as HTMLInputElement;
    box.matches = (selector: string) => selector === ':focus-visible' || Element.prototype.matches.call(box, selector);
    act(() => { box.focus(); });
    const done = task({ status: 'completed', done: true });
    mocks.workApi.updateDailyTask.mockResolvedValue(done);
    await act(async () => { fireEvent.click(box); });
    mocks.taxApi.getHome.mockResolvedValue(homeOf({ tasks: [task({ id: 52, title: 'New one' }), done, task({ id: 51, title: 'Scan the W-2' })] }));
    await aMinute();
    expect(screen.getByText(/Your tasks changed\./)).toBeTruthy();
    expect(screen.queryByText('New one')).toBeNull();
    expect(box.checked).toBe(true);
    expect(mocks.workApi.updateDailyTask).toHaveBeenCalledTimes(1);
    mocks.workApi.updateDailyTask.mockResolvedValue(task({}));
    await act(async () => { fireEvent.click(box); });
    expect(box.checked).toBe(false);
    expect(mocks.workApi.updateDailyTask).toHaveBeenLastCalledWith(50, { status: 'in_progress' });
  });

  it('never undoes a tick that is being saved, or asks while a form is open', async () => {
    renderHome();
    const box = await screen.findByRole('checkbox', { name: 'Call about the extension' });
    let finish: (value: DailyTask) => void = () => undefined;
    mocks.workApi.updateDailyTask.mockReturnValue(new Promise<DailyTask>((resolve) => { finish = resolve; }));
    fireEvent.click(box);
    await aMinute(90_000);
    expect(mocks.taxApi.getHome).toHaveBeenCalledTimes(1);
    expect((box as HTMLInputElement).checked).toBe(true);
    await act(async () => { finish(task({ status: 'completed', done: true })); });
    fireEvent.click(screen.getByRole('button', { name: 'A letter came in' }));
    await aMinute(90_000);
    expect(mocks.taxApi.getHome).toHaveBeenCalledTimes(1);
  });
});

describe('a letter came in', () => {
  const saved = taxReturn({ id: 90, client_display_name: 'Quan, Rosa', return_type: 'notice', form_type: 'Missing W-2', agency_name: 'DRT' });
  async function logLetter(file?: File) {
    renderHome();
    await screen.findByText('9 things to do');
    await userEvent.click(screen.getByRole('button', { name: 'A letter came in' }));
    const dialog = await screen.findByRole('dialog', { name: 'Log a letter' });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Someone new' }));
    await userEvent.type(within(dialog).getByLabelText('First name'), 'Rosa');
    await userEvent.type(within(dialog).getByLabelText('Last name'), 'Quan');
    await userEvent.type(within(dialog).getByLabelText('What the letter is about'), 'Missing W-2');
    await userEvent.selectOptions(within(dialog).getByLabelText('Who sent it'), 'irs');
    await userEvent.click(within(dialog).getByLabelText(/^No date on the letter/));
    if (file) await userEvent.upload(within(dialog).getByLabelText('Scan or photo (optional)'), file);
    await userEvent.click(within(dialog).getByRole('button', { name: 'Log the letter' }));
    return dialog;
  }
  const scan = () => new File(['x'], 'letter.pdf', { type: 'application/pdf' });

  beforeEach(() => { mocks.taxApi.startReturn.mockResolvedValue({ return: saved, client: {}, document_requests: [], client_email: null, repeated: false }); });

  it('stays on Home, says what was saved and reads the page again', async () => {
    await logLetter();
    expect(await screen.findByText('Letter saved for Quan, Rosa: Missing W-2.')).toBeTruthy();
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(where()).toBe('/tax');
    expect(mocks.taxApi.startReturn.mock.calls[0][0]).toMatchObject({ tax_return: { return_type: 'notice' }, letter: { subject: 'Missing W-2', no_answer_by: true } });
    expect(mocks.taxApi.getHome).toHaveBeenCalledTimes(2);
    expect(screen.getAllByRole('link', { name: 'Open it' })[0].getAttribute('href')).toBe('/tax/returns/90');
  });

  it('says its file was saved too, and opens the letter there', async () => {
    mocks.taxApi.uploadDocument.mockResolvedValue({});
    await logLetter(scan());
    const message = (await screen.findByText('Letter and its file saved for Quan, Rosa: Missing W-2.')).closest('[role="status"]') as HTMLElement;
    expect(within(message).getByRole('link', { name: 'Open it' }).getAttribute('href')).toBe('/tax/returns/90/documents');
  });

  it('closed after its file failed, says the letter was saved and points to Letters', async () => {
    mocks.taxApi.uploadDocument.mockRejectedValue(new ApiError('Storage is down', 503));
    const dialog = await logLetter(scan());
    await userEvent.click(await within(dialog).findByRole('button', { name: 'Close' }));
    const message = (await screen.findByText(/^The letter was saved\./)).closest('[role="status"]') as HTMLElement;
    expect(within(message).getByRole('link', { name: 'Open Letters' }).getAttribute('href')).toBe('/tax/letters');
    expect(mocks.taxApi.getHome).toHaveBeenCalledTimes(2);
  });

  /** Opening the page is still waiting for its answer while a letter is logged from it. */
  async function logWhileOpening() {
    const reads: { done: (value: TaxHomeData) => void; fail: (error: Error) => void; signal: AbortSignal }[] = [];
    mocks.taxApi.getHome.mockImplementation((_options: unknown, signal: AbortSignal) => new Promise((done, fail) => { reads.push({ done, fail, signal }); }));
    renderHome();
    await userEvent.click(screen.getByRole('button', { name: 'A letter came in' }));
    const dialog = await screen.findByRole('dialog', { name: 'Log a letter' });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Someone new' }));
    await userEvent.type(within(dialog).getByLabelText('First name'), 'Rosa');
    await userEvent.type(within(dialog).getByLabelText('Last name'), 'Quan');
    await userEvent.type(within(dialog).getByLabelText('What the letter is about'), 'Missing W-2');
    await userEvent.selectOptions(within(dialog).getByLabelText('Who sent it'), 'irs');
    await userEvent.click(within(dialog).getByLabelText(/^No date on the letter/));
    await userEvent.click(within(dialog).getByRole('button', { name: 'Log the letter' }));
    await waitFor(() => expect(reads).toHaveLength(2));
    return reads;
  }

  it('keeps what the newer read brought when the one before it fails late', async () => {
    const [first, second] = await logWhileOpening();
    await act(async () => { second.done(homeOf()); });
    expect(screen.getByText('9 things to do')).toBeTruthy();
    await act(async () => { first.fail(new ApiError('Down', 503)); });
    expect(screen.getByText('9 things to do')).toBeTruthy();
    expect(screen.queryByText(/Your work couldn’t be loaded/)).toBeNull();
  });

  it('offers Try again when reading after a change fails and nothing is on the page yet', async () => {
    const [, second] = await logWhileOpening();
    await act(async () => { second.fail(new ApiError('Down', 503)); });
    expect(screen.getByText(/Your work couldn’t be loaded/)).toBeTruthy();
    mocks.taxApi.getHome.mockResolvedValue(homeOf());
    await userEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByText('9 things to do')).toBeTruthy();
  });

  it('opens the letter when they choose Open letter', async () => {
    mocks.taxApi.uploadDocument.mockRejectedValue(new ApiError('Storage is down', 503));
    const dialog = await logLetter(scan());
    await userEvent.click(await within(dialog).findByRole('button', { name: 'Open letter' }));
    expect(where()).toBe('/tax/returns/90');
  });
});

describe('who’s in', () => {
  const firm = { id: 3, organization_id: 1, timekeeping_practice_company: true, phone_clock_on: true };
  const board = {
    company_id: 3, whole_team: true, review_groups_assigned: false, scheduled_not_clocked_in: [], working: [
      { shift_id: 'a', employee_id: 1, full_name: 'Joel Ada', status: 'working', clocked_in_at: '2027-01-01T22:05:00Z', elapsed_seconds: 7200, worked_seconds_so_far: 7200 },
      { shift_id: 'b', employee_id: 2, full_name: 'Tina Flores', status: 'on_break', clocked_in_at: '2027-01-01T22:00:00Z', elapsed_seconds: 7500 },
    ],
  };

  it('asks Payroll for the firm’s own company and shows who and since when, with no hours', async () => {
    mocks.companies = [{ id: 9, organization_id: 1, phone_clock_on: true }, { ...firm, id: 4, organization_id: 2 }, firm];
    mocks.whosWorking.mockResolvedValue(board);
    renderHome();
    const list = await screen.findByRole('list', { name: 'Who’s in' });
    expect(within(list).getAllByRole('listitem').map((row) => row.textContent)).toEqual(['Joel AdaSince 8:05 AM', 'Tina FloresOn a break']);
    expect(mocks.whosWorking).toHaveBeenCalledWith(3, expect.anything());
  });

  it.each([
    ['the firm doesn’t use the clock', [{ ...firm, phone_clock_on: false }], board],
    ['they can’t see the firm’s company in Payroll', [], board],
    ['Payroll refuses them', [firm], new ApiError('Forbidden', 403)],
    ['the clock is switched off', [firm], new ApiError('Off', 404)],
    ['they have no review groups', [firm], { ...board, whole_team: false }],
  ])('leaves the card out when %s', async (_why, companies, answer) => {
    mocks.companies = companies;
    if (answer instanceof Error) mocks.whosWorking.mockRejectedValue(answer);
    else mocks.whosWorking.mockResolvedValue(answer);
    renderHome();
    await screen.findByText('9 things to do');
    await act(async () => { await Promise.resolve(); });
    expect(screen.queryByText('Who’s in')).toBeNull();
  });

  it('asks again at the next refresh when the first answer was lost, and not when it was refused', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    mocks.companies = [firm];
    mocks.whosWorking.mockRejectedValueOnce(new ApiError('Down', 503)).mockRejectedValueOnce(new ApiError('Down', 503)).mockResolvedValue(board);
    renderHome();
    await screen.findByText('9 things to do');
    expect(screen.queryByText('Who’s in')).toBeNull();
    await aMinute(61_000);
    expect(screen.queryByText('Who’s in')).toBeNull();
    await aMinute(61_000);
    expect(screen.getByRole('list', { name: 'Who’s in' })).toBeTruthy();
    expect(mocks.whosWorking).toHaveBeenCalledTimes(3);
    cleanup();

    mocks.whosWorking.mockReset();
    mocks.whosWorking.mockRejectedValue(new ApiError('Forbidden', 403));
    renderHome();
    await screen.findByText('9 things to do');
    for (let minute = 0; minute < 4; minute += 1) await aMinute(61_000);
    expect(mocks.whosWorking).toHaveBeenCalledTimes(1);
  });

  it('reads the page first every minute, and Who’s in beside it every third time', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    mocks.companies = [firm];
    mocks.whosWorking.mockResolvedValue(board);
    const calls = () => [mocks.taxApi.getHome.mock.calls.length, mocks.whosWorking.mock.calls.length];
    renderHome();
    await screen.findByRole('list', { name: 'Who’s in' });
    expect(calls()).toEqual([1, 1]);
    await aMinute(30_500);
    expect(calls()).toEqual([1, 1]);
    await aMinute(30_500);
    expect(calls()).toEqual([2, 1]);
    // Coming back to the tab reads the page, not Who's in.
    await aMinute(10_000);
    await act(async () => { window.dispatchEvent(new Event('focus')); });
    expect(calls()).toEqual([3, 1]);
    // Who's in never holds the page up or takes its place, even when it fails.
    mocks.whosWorking.mockRejectedValue(new ApiError('Down', 500));
    await aMinute(61_000);
    expect(calls()).toEqual([4, 2]);
    expect(screen.getByText('This may be out of date. We’ll keep trying.')).toBeTruthy();
    expect(screen.getByText('Joel Ada')).toBeTruthy();
    mocks.taxApi.getHome.mockRejectedValueOnce(new ApiError('Down', 503));
    await aMinute(61_000);
    fireEvent.click(screen.getByRole('button', { name: 'Check now' }));
    await aMinute(0);
    expect(calls()).toEqual([6, 2]);
  });

  it('keeps the newest answer when an earlier one comes late, and stops asking when the page closes', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    mocks.companies = [firm];
    mocks.whosWorking.mockResolvedValueOnce(board);
    const view = renderHome();
    await screen.findByText('Joel Ada');
    const answers: { resolve: (value: unknown) => void; reject: (error: Error) => void; signal: AbortSignal }[] = [];
    mocks.whosWorking.mockImplementation((_id: number, signal: AbortSignal) => new Promise((resolve, reject) => { answers.push({ resolve, reject, signal }); }));
    await aMinute(61_000 * 6);
    expect(answers.map(({ signal }) => signal.aborted)).toEqual([true, false]);
    await act(async () => { answers[1].resolve({ ...board, working: [board.working[1]] }); });
    await act(async () => { answers[0].reject(new ApiError('Timed out', 0)); });
    expect(screen.queryByText('Joel Ada')).toBeNull();
    expect(screen.queryByText('This may be out of date. We’ll keep trying.')).toBeNull();
    await aMinute(61_000 * 3);
    view.unmount();
    expect(answers[2].signal.aborted).toBe(true);
  });
});

it('keeps the people to invite, with who can send the invitation', async () => {
  mocks.accessApi.shareRequests.mockResolvedValue({
    share_requests: [{ id: 1, tax_client_id: 6, client_name: 'Example Client', person_name: 'Example Person', requested_at: '2027-01-01T00:00:00Z' }], can_invite: true,
  });
  renderHome();
  const section = await screen.findByRole('region', { name: 'People to invite' });
  expect(within(section).getByRole('link', { name: 'Invite Example Person' }).getAttribute('href')).toBe('/tax/clients/6/portal');
});
