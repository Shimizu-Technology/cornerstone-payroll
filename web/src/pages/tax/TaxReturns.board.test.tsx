// @vitest-environment jsdom

// The Returns Board as a page, and what a move from the Board or the List tells the client. The real service
// runs here and only the requests are answered, so what is sent is what the server would get.

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import { ApiError } from '@/services/api';
import type { TaxBoardCard, TaxBoardLane, TaxClientEmail, TaxClientEmailPreview, TaxWorkflowStage } from '@/services/tax-practice';
import { TaxReturns } from './TaxReturns';

const mocks = vi.hoisted(() => ({ get: vi.fn(), post: vi.fn(), patch: vi.fn() }));
vi.mock('@/services/api', async (original) => ({ ...await original<typeof import('@/services/api')>(), default: mocks }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: null }) }));

const context = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'employee' as const };
const stage = (id: number, name: string, extra: Partial<TaxWorkflowStage> = {}) => ({
  id, name, slug: name.toLowerCase().replace(/ /g, '_'), description: null, color: null, position: id, notify_client: false, is_active: true,
  requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none', platform_default_key: null, ...extra,
}) as TaxWorkflowStage;
const PREPARING = stage(1, 'In Preparation');
const REVIEW = stage(2, 'In Review', { platform_default_key: 'in_review' });
const PAPERS = stage(3, 'Documents Pending', { notify_client: true });
const DONE = stage(4, 'Complete', { is_terminal: true });

const card = (id: number, at: TaxWorkflowStage | null = PREPARING, extra: Partial<TaxBoardCard> = {}) => ({
  id, tax_client_id: id, client_display_name: `Client ${id}`, tax_year: 2026, return_type: 'individual', form_type: '1040', jurisdiction: 'guam', due_on: null,
  stage: at, assigned_to: null, reviewed_by: null, filed_at: null, signature_status: 'not_needed', payment_status: 'not_set', balance_due_cents: 0, late: false,
  new_paper: false, days_in_stage: 2, next_step: { key: 'prepare', waiting_on: 'us', text: 'Prepare the return', detail: '' }, ...extra,
}) as unknown as TaxBoardCard;
const lane = (at: TaxWorkflowStage | null, returns: TaxBoardCard[], total = returns.length): TaxBoardLane =>
  ({ stage_id: at?.id ?? null, name: at?.name ?? null, color: null, is_active: true, total, waiting_on_me: 0, returns });
const some = (from: number, count: number, at: TaxWorkflowStage | null = PREPARING) => Array.from({ length: count }, (_, index) => card(from + index, at));
const email = (extra: Partial<TaxClientEmail>): TaxClientEmail => ({
  id: 1, status: 'pending', subject: 'We need a few papers', skip_reason: null, skip_label: null, failure_reason: null, attempts: 0, stage_id: 3, sent_to_portal: true,
  created_by_id: 3, deliver_after: '2027-01-04T01:05:00Z', sent_at: null, skipped_at: null, created_at: '2027-01-04T01:00:00Z', ...extra,
});
const EMAILS: TaxClientEmailPreview = { will_email: true, subject: 'We need a few papers', skip_reason: null, skip_label: null, hold_minutes: 5 };
const STAFF_SKIPPED = { status: 'skipped', skip_reason: 'staff_skipped', skip_label: 'Staff chose not to email the client' } as const;
const NO_ADDRESS = { skip_reason: 'no_email_on_file', skip_label: 'The client has no email address on file' };
const NO_EMAIL = { skip_client_email: true, real_skip_reason: true };
const down = () => new ApiError('Down', 503);

type Params = Record<string, string | number | undefined>;
/** What the server has. `board` answers each Board request; the List holds the same returns. */
const server = {
  stages: [] as TaxWorkflowStage[], readStages: undefined as Promise<void> | undefined, lanes: [] as TaxBoardLane[], open: undefined as number | undefined, byStage: [] as { stage_id: number; count: number }[],
  board: undefined as ((params: Params) => unknown) | undefined, preview: EMAILS as TaxClientEmailPreview | Error, clientEmail: null as TaxClientEmail | null,
};
const answer = (lanes: TaxBoardLane[], counted = true) => {
  const total = lanes.reduce((sum, entry) => sum + entry.total, 0);
  const counts = { open: server.open ?? total, late: 0, due_thirty_days: 0, mine: 0, to_review: 0, nobody: 0, unpaid: 0, finished: 0, by_stage: server.byStage };
  return { lanes, meta: { per_lane: 2, max_per_lane: 6, total, ...(counted ? { counts } : {}) } };
};
const boardReads = () => mocks.get.mock.calls.filter(([path]) => String(path).endsWith('/returns/board')).map(([, params]) => params as Params);
const stageReads = () => mocks.get.mock.calls.filter(([path]) => String(path).endsWith('/workflow_stages')).length;
const moves = () => mocks.post.mock.calls.map(([path, body]) => [path, body]);

/** The width changes, as when a tablet is turned. */
const width = { wide: true, tell: new Set<() => void>() };
function turn(wide: boolean): void {
  act(() => {
    width.wide = wide;
    width.tell.forEach((tell) => tell());
  });
}

beforeEach(() => {
  vi.resetAllMocks();
  sessionStorage.clear();
  localStorage.clear();
  width.wide = true;
  window.matchMedia = ((query: string) => ({
    media: query, get matches() { return query.includes('min-width: 48rem') && width.wide; },
    addEventListener: (_: string, tell: () => void) => width.tell.add(tell), removeEventListener: (_: string, tell: () => void) => width.tell.delete(tell),
  })) as unknown as typeof window.matchMedia;
  Object.assign(server, { stages: [PREPARING, REVIEW, PAPERS, DONE], readStages: undefined, lanes: [lane(PREPARING, [card(71), card(72)]), lane(REVIEW, []), lane(PAPERS, [])], open: undefined, byStage: [], board: undefined, preview: EMAILS, clientEmail: null });
  mocks.get.mockImplementation(async (path: string, params: Params = {}) => {
    if (path.endsWith('/workflow_stages')) {
      await server.readStages;
      return { workflow_stages: server.stages };
    }
    if (path.endsWith('/staff_members')) return { staff_members: [{ id: 3, name: 'Example Preparer' }, { id: 5, name: 'Example Checker' }] };
    if (path.endsWith('/returns/board')) return server.board ? server.board(params) : answer(server.lanes.filter((entry) => !params.lane || String(entry.stage_id ?? 'none') === params.lane), !params.lane);
    if (path.endsWith('/client_emails/preview')) {
      if (server.preview instanceof Error) throw server.preview;
      return { preview: server.preview };
    }
    const returns = server.lanes.flatMap((entry) => entry.returns);
    return { returns, meta: { page: 1, per_page: 50, total: returns.length, counts: answer(server.lanes).meta.counts } };
  });
  mocks.post.mockImplementation(async (path: string, body: { tax_workflow_stage_id: number }) => {
    const id = Number(/returns\/(\d+)\/transition/.exec(path)?.[1]);
    const to = server.stages.find((entry) => entry.id === body.tax_workflow_stage_id) as TaxWorkflowStage;
    const before = server.lanes.flatMap((entry) => entry.returns).find((entry) => entry.id === id) as TaxBoardCard;
    const now = { ...before, stage: to } as TaxBoardCard;
    server.lanes = server.lanes.map((entry) => {
      const returns = [...(entry.stage_id === to.id ? [now] : []), ...entry.returns.filter((other) => other.id !== id)];
      return { ...entry, returns, total: entry.total + returns.length - entry.returns.length };
    });
    return { return: now, previous_stage_id: before.stage?.id ?? null, client_email: server.clientEmail };
  });
});
afterEach(() => {
  cleanup();
  vi.useRealTimers();
});

function Where() {
  const location = useLocation();
  return <output data-testid="where">{location.pathname}{location.search}</output>;
}
const where = () => screen.getByTestId('where').textContent;
function renderAt(path: string) {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <TaxPracticeContextProvider value={context}>
        <Routes><Route path="/tax/returns" element={<><TaxReturns /><Where /></>} /><Route path="*" element={<Where />} /></Routes>
      </TaxPracticeContextProvider>
    </MemoryRouter>,
  );
}
const laneOf = (at: TaxWorkflowStage | null) => document.querySelector(`[data-lane="${at?.id ?? 'none'}"]`) as HTMLElement;
const cardsIn = (at: TaxWorkflowStage | null) => within(laneOf(at)).queryAllByRole('listitem').map((item) => Number(item.dataset.returnRow));
const countOn = (at: TaxWorkflowStage | null) => within(laneOf(at)).getByRole('heading').textContent;
const picker = (id: number) => screen.getAllByLabelText(`Status for Client ${id}, 2026 1040`)[0] as HTMLSelectElement;
const switchTo = (name: 'List' | 'Board') => fireEvent.click(within(screen.getByRole('group', { name: 'Show returns as' })).getByRole('button', { name }));
async function aMinute(ms = 60_000) {
  await act(async () => { await vi.advanceTimersByTimeAsync(ms); });
}
const CHANGED = 'The Board changed while you were using it.';

describe.each(['board', 'list'])('what a move tells the client, from the %s', (view) => {
  async function pick(id: number, to: TaxWorkflowStage) {
    renderAt(`/tax/returns?view=${view}`);
    await waitFor(() => expect(within(picker(id)).getByRole('option', { name: to.name })).toBeTruthy());
    fireEvent.change(picker(id), { target: { value: String(to.id) } });
  }
  async function confirm(name: string, { turnOff = false } = {}) {
    const dialog = await screen.findByRole('dialog');
    const button = within(dialog).getByRole('button', { name }) as HTMLButtonElement;
    await waitFor(() => expect(button.disabled).toBe(false));
    if (turnOff) fireEvent.click(within(dialog).getByRole('checkbox', { name: /Email the client/ }));
    fireEvent.click(button);
  }
  const sent = (to: TaxWorkflowStage, extra = {}) => [['/tax_practice/returns/71/transition', { tax_workflow_stage_id: to.id, ...extra }]];

  it('never emails from a stage that started emailing after the page loaded, and says it didn’t', async () => {
    server.stages = [PREPARING, REVIEW, { ...PAPERS, notify_client: false }, DONE];
    server.clientEmail = email(STAFF_SKIPPED);
    await pick(71, PAPERS);
    expect(await screen.findByText(/^Client 71 moved to Documents Pending\. This stage emails clients now, and the client wasn’t emailed\./)).toBeTruthy();
    expect(moves()).toEqual(sent(PAPERS, NO_EMAIL));
    // The next one is asked about.
    await waitFor(() => expect(stageReads()).toBe(2));
  });

  it('says the real reason when the client couldn’t have been emailed anyway', async () => {
    server.stages = [PREPARING, REVIEW, { ...PAPERS, notify_client: false }, DONE];
    server.clientEmail = email({ status: 'skipped', ...NO_ADDRESS });
    await pick(71, PAPERS);
    expect(await screen.findByText('Client 71 moved to Documents Pending. The client wasn’t emailed: the client has no email address on file.')).toBeTruthy();
  });

  it('never emails when the question was only who reviews it', async () => {
    server.clientEmail = email(STAFF_SKIPPED);
    await pick(71, REVIEW);
    expect(screen.queryByText(/Email the client/)).toBeNull();
    await confirm('Send to In Review');
    expect(await screen.findByText('Client 71 moved to In Review. This stage emails clients now, and the client wasn’t emailed.')).toBeTruthy();
    expect(moves()).toEqual(sent(REVIEW, NO_EMAIL));
  });

  it('emails when they saw that it would and left it on', async () => {
    server.clientEmail = email({});
    await pick(71, PAPERS);
    await confirm('Move to Documents Pending');
    expect(await screen.findByText('Client 71 moved to Documents Pending. The client will be emailed in 5 minutes.')).toBeTruthy();
    expect(moves()).toEqual(sent(PAPERS));
  });

  it('says so when the server didn’t email after all', async () => {
    server.clientEmail = email({ status: 'skipped', skip_reason: 'email_on_hold', skip_label: 'Client emails are on hold for this practice' });
    await pick(71, PAPERS);
    await confirm('Move to Documents Pending');
    expect(await screen.findByText('Client 71 moved to Documents Pending. The client wasn’t emailed: client emails are on hold for this practice.')).toBeTruthy();
  });

  it('with no answer about the email, sends it when it’s left on and says what happened', async () => {
    server.preview = down();
    server.clientEmail = email({ deliver_after: '2027-01-04T01:10:00Z' });
    await pick(71, PAPERS);
    await confirm('Move to Documents Pending');
    expect(await screen.findByText('Client 71 moved to Documents Pending. The client will be emailed in 10 minutes.')).toBeTruthy();
    expect(moves()).toEqual(sent(PAPERS));
  });

  it('with no answer about the email, doesn’t send it when it’s turned off', async () => {
    server.preview = down();
    server.clientEmail = email(STAFF_SKIPPED);
    await pick(71, PAPERS);
    await confirm('Move to Documents Pending', { turnOff: true });
    expect(await screen.findByText('Client 71 moved to Documents Pending. The client wasn’t emailed.')).toBeTruthy();
    expect(moves()).toEqual(sent(PAPERS, NO_EMAIL));
  });

  it('doesn’t email when the preview said it wouldn’t, whatever changed since', async () => {
    server.preview = { ...EMAILS, will_email: false, ...NO_ADDRESS };
    server.clientEmail = email(STAFF_SKIPPED);
    await pick(71, PAPERS);
    expect((await screen.findByTestId('client-email-notice')).textContent).toContain('The client has no email address on file');
    await confirm('Move to Documents Pending');
    expect(await screen.findByText('Client 71 moved to Documents Pending. The client wasn’t emailed.')).toBeTruthy();
    expect(moves()).toEqual(sent(PAPERS, NO_EMAIL));
  });

  it('doesn’t blame the client when it’s the stage that stopped emailing', async () => {
    server.preview = { will_email: false, subject: null, skip_reason: null, skip_label: null, hold_minutes: null };
    await pick(71, PAPERS);
    expect((await screen.findByTestId('client-email-notice')).textContent).toBe('The client won’t be emailed: this stage doesn’t email clients any more.');
  });

  it('still says what happened to the email when the reviewer couldn’t be saved', async () => {
    server.stages = [PREPARING, { ...REVIEW, notify_client: true }, PAPERS, DONE];
    server.clientEmail = email({});
    mocks.patch.mockRejectedValue(new ApiError('Not on the Tax team', 422));
    await pick(71, REVIEW);
    const dialog = await screen.findByRole('dialog');
    await waitFor(() => expect(within(dialog).getByRole('option', { name: 'Example Checker' })).toBeTruthy());
    fireEvent.change(within(dialog).getByLabelText('Reviewer (optional)'), { target: { value: '5' } });
    await confirm('Send to In Review');
    expect((await screen.findByText(/the reviewer couldn’t be assigned/)).textContent).toMatch(/Open the return to pick the reviewer\. The client will be emailed in 5 minutes\.$/);
  });

  it('never asks who reviews a letter', async () => {
    server.lanes[0].returns[0] = card(71, PREPARING, { return_type: 'notice' });
    renderAt(`/tax/returns?view=${view}`);
    const letter = (await screen.findAllByLabelText(/^Status for Client 71/))[0];
    await waitFor(() => expect(within(letter).getByRole('option', { name: 'In Review' })).toBeTruthy());
    fireEvent.change(letter, { target: { value: '2' } });
    expect(await screen.findByText('Client 71 moved to In Review.')).toBeTruthy();
    expect(screen.queryByRole('dialog')).toBeNull();
  });
});

describe('what the address says', () => {
  it.each([['a finished status', 'stage=4'], ['Finished', 'state=finished'], ['Open and finished', 'state=all']])('switching from %s shows the open returns on the Board, and again on the List', async (_what, search) => {
    renderAt(`/tax/returns?${search}`);
    await screen.findByRole('table', { name: 'Returns' });
    await waitFor(() => expect(screen.getByRole('button', { name: 'Clear filters' })).toBeTruthy());
    await waitFor(() => expect(stageReads()).toBe(1));
    switchTo('Board');
    await waitFor(() => expect(cardsIn(PREPARING)).toEqual([71, 72]));
    expect(where()).toBe('/tax/returns?view=board');
    expect(screen.queryByRole('button', { name: 'Clear filters' })).toBeNull();
    switchTo('List');
    await screen.findByRole('table', { name: 'Returns' });
    expect(where()).toBe('/tax/returns?view=list');
  });

  it('a Board link that asks for finished returns isn’t filtered by it, and an empty Board says so plainly', async () => {
    server.lanes = [lane(PREPARING, [])];
    renderAt('/tax/returns?view=board&state=finished');
    expect(await screen.findByRole('heading', { name: 'No returns yet' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Clear filters' })).toBeNull();
    expect(where()).toBe('/tax/returns?view=board');
  });

  it.each([['the Board', true], ['the list of stages', false]])('a phone link to a status opens its lane when %s answers first', async (_which, boardFirst) => {
    width.wide = false;
    let stagesIn: () => void = () => undefined;
    let boardIn: () => void = () => undefined;
    server.readStages = new Promise((resolve) => { stagesIn = resolve; });
    const held = new Promise<void>((resolve) => { boardIn = resolve; });
    server.board = async () => { await held; return answer(server.lanes); };
    renderAt('/tax/returns?view=board&stage=3');
    for (const next of boardFirst ? [boardIn, stagesIn] : [stagesIn, boardIn]) await act(async () => { next(); });
    await waitFor(() => expect(laneOf(PAPERS)).toBeTruthy());
    expect(laneOf(PREPARING)).toBeNull();
    await waitFor(() => expect(where()).toBe('/tax/returns?view=board&lane=3'));
  });

  it.each(['"]', '9999', '\\'])('a lane that isn’t there (%s) opens the Board all the same', async (odd) => {
    renderAt(`/tax/returns?view=board&lane=${encodeURIComponent(odd)}`);
    await waitFor(() => expect(cardsIn(PREPARING)).toEqual([71, 72]));
  });
});

describe('more of a lane', () => {
  const more = (name: string) => screen.getByRole('button', { name: new RegExp(`(Show \\d+ more|Loading…)\\s*in ${name}`) });
  beforeEach(() => { server.lanes = [lane(PREPARING, some(1, 2), 5), lane(REVIEW, some(11, 2, REVIEW), 4), lane(PAPERS, some(21, 1, PAPERS))]; });
  /** One lane's newest answer, held until asked for. */
  function holdMore(next: TaxBoardLane, whole = server.lanes) {
    let finish: (fail?: boolean) => Promise<void> = async () => undefined;
    server.board = (params) => (params.lane ? new Promise((resolve, reject) => {
      finish = (fail) => act(async () => { if (fail) reject(down()); else resolve(answer([next], false)); });
    }) : answer(whole));
    return (fail?: boolean) => finish(fail);
  }

  it('says the other lanes have to wait while one loads', async () => {
    const finish = holdMore(lane(PREPARING, some(1, 4), 5));
    renderAt('/tax/returns?view=board');
    await waitFor(() => expect(cardsIn(PREPARING)).toEqual([1, 2]));
    expect(more('In Review').getAttribute('aria-disabled')).toBeNull();
    fireEvent.click(more('In Preparation'));
    await waitFor(() => expect(more('In Review').getAttribute('aria-disabled')).toBe('true'));
    fireEvent.click(more('In Review'));
    expect(boardReads().filter((params) => params.lane)).toHaveLength(1);
    await finish();
    expect(cardsIn(PREPARING)).toEqual([1, 2, 3, 4]);
    expect(more('In Review').getAttribute('aria-disabled')).toBeNull();
  });

  it('can’t be undone by the whole Board being read at the same time', async () => {
    renderAt('/tax/returns?view=board');
    await waitFor(() => expect(cardsIn(PREPARING)).toEqual([1, 2]));
    let whole: () => void = () => undefined;
    server.board = (params) => (params.lane ? answer([lane(PREPARING, some(1, 4), 5)], false) : new Promise((resolve) => { whole = () => resolve(answer(server.lanes)); }));
    fireEvent.change(picker(21), { target: { value: '1' } });
    await waitFor(() => expect(boardReads()).toHaveLength(2));
    await waitFor(() => expect(more('In Preparation').getAttribute('aria-disabled')).toBe('true'));
    fireEvent.click(more('In Preparation'));
    expect(boardReads()).toHaveLength(2);
    await act(async () => { whole(); });
    fireEvent.click(more('In Preparation'));
    await waitFor(() => expect(cardsIn(PREPARING)).toEqual([1, 2, 3, 4]));
  });

  it('shows a return that moved into the lane once, with every count right, and a refresh after keeps it', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const now = [lane(PREPARING, [...some(1, 2), card(11), card(3)], 6), lane(REVIEW, [card(12, REVIEW), card(13, REVIEW)], 3), lane(PAPERS, some(21, 1, PAPERS))];
    renderAt('/tax/returns?view=board');
    await waitFor(() => expect(cardsIn(REVIEW)).toEqual([11, 12]));
    const finish = holdMore(now[0], now);
    fireEvent.click(more('In Preparation'));
    await finish();
    expect(cardsIn(PREPARING)).toEqual([1, 2, 11, 3]);
    expect(cardsIn(REVIEW)).toEqual([12]);
    expect([countOn(PREPARING), countOn(REVIEW)]).toEqual(['In Preparation6 returns', 'In Review3 returns']);
    expect(screen.getByText('10 returns')).toBeTruthy();
    // Long after they last touched it, the next refresh shows everything newest, still once each.
    act(() => (document.activeElement as HTMLElement | null)?.blur());
    await aMinute(61_000);
    expect(boardReads().at(-1)).toMatchObject({ show: '1:4', refresh: true });
    expect(cardsIn(PREPARING)).toEqual([1, 2, 11, 3]);
    expect(cardsIn(REVIEW)).toEqual([12, 13]);
  });

  it('never takes a card away from somebody picking its status, and moves it once they’re done', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const now = [lane(PREPARING, [...some(1, 2), card(11), card(3)], 6), lane(REVIEW, [card(12, REVIEW), card(13, REVIEW)], 3), lane(PAPERS, some(21, 1, PAPERS))];
    renderAt('/tax/returns?view=board');
    await waitFor(() => expect(cardsIn(REVIEW)).toEqual([11, 12]));
    const finish = holdMore(now[0], now);
    fireEvent.click(more('In Preparation'));
    const held = picker(11);
    act(() => held.focus());
    await finish();
    await aMinute(0);
    expect(document.activeElement).toBe(held);
    expect(cardsIn(PREPARING)).toEqual([1, 2, 3]);
    expect(cardsIn(REVIEW)).toEqual([11, 12]);
    expect(screen.getByText(CHANGED)).toBeTruthy();
    act(() => held.blur());
    await aMinute(16_000);
    expect(cardsIn(PREPARING)).toEqual([1, 2, 11, 3]);
    expect(cardsIn(REVIEW)).toEqual([12, 13]);
  });

  it('doesn’t lose a change that was already waiting when more was asked for', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    renderAt('/tax/returns?view=board');
    await waitFor(() => expect(cardsIn(PREPARING)).toEqual([1, 2]));
    act(() => picker(1).focus());
    const now = [server.lanes[0], lane(REVIEW, [card(19, REVIEW), card(11, REVIEW)], 5), server.lanes[2]];
    const finish = holdMore(lane(PREPARING, some(1, 4), 5), now);
    await aMinute(61_000);
    expect(screen.getByText(CHANGED)).toBeTruthy();
    fireEvent.click(more('In Preparation'));
    await finish();
    await aMinute(0);
    expect(screen.getByText(CHANGED)).toBeTruthy();
  });

  it('names the lane a long one opens on the List, and for returns with no status says how many are shown', async () => {
    server.lanes = [lane(null, some(1, 6, null), 9), lane(REVIEW, some(11, 6, REVIEW), 8)];
    renderAt('/tax/returns?view=board');
    await waitFor(() => expect(cardsIn(REVIEW)).toHaveLength(6));
    expect(within(laneOf(REVIEW)).getByRole('button', { name: 'See all 8 in List: In Review' })).toBeTruthy();
    expect(within(laneOf(null)).queryByRole('button')).toBeNull();
    expect(within(laneOf(null)).getByText('Showing 6 of 9')).toBeTruthy();
  });
});

describe('while somebody uses the Board', () => {
  beforeEach(() => { vi.useFakeTimers({ shouldAdvanceTime: true }); });
  const newOrder = () => { server.lanes = [lane(PREPARING, [card(72), card(71)], 2), lane(REVIEW, []), lane(PAPERS, [])]; };

  it('keeps every number on screen with the cards it belongs to', async () => {
    renderAt('/tax/returns?view=board');
    await waitFor(() => expect(cardsIn(PREPARING)).toEqual([71, 72]));
    act(() => picker(71).focus());
    server.lanes = [lane(PREPARING, [card(73), card(71), card(72)]), lane(REVIEW, []), lane(PAPERS, [card(74, PAPERS)])];
    await aMinute();
    expect(screen.getByText(CHANGED)).toBeTruthy();
    expect(screen.getByRole('button', { name: 'All open 2' })).toBeTruthy();
    expect(screen.getByText('2 returns', { selector: '[aria-live]' })).toBeTruthy();
    expect([countOn(PREPARING), countOn(PAPERS)]).toEqual(['In Preparation2 returns', 'Documents Pending0 returns']);
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Show the latest' })); });
    expect(screen.getByRole('button', { name: 'All open 4' })).toBeTruthy();
  });

  it.each([
    ['the area that scrolls', true, () => screen.getByRole('region', { name: /^Board/ })],
    ['a stage’s chip on a phone', false, () => within(screen.getByRole('group', { name: 'Stages' })).getByRole('button', { name: /In Preparation/ })],
  ])('counts keys pressed on %s', async (_what, wide, target) => {
    width.wide = wide;
    renderAt('/tax/returns?view=board&lane=1');
    await waitFor(() => expect(cardsIn(PREPARING)).toEqual([71, 72]));
    newOrder();
    await aMinute(55_000);
    fireEvent.keyDown(target(), { key: 'ArrowRight' });
    await aMinute(6_000);
    expect(cardsIn(PREPARING)).toEqual([71, 72]);
    expect(screen.getByText(CHANGED)).toBeTruthy();
  });

  it('counts a press on the arrows beside the lanes', async () => {
    renderAt('/tax/returns?view=board');
    await waitFor(() => expect(cardsIn(PREPARING)).toEqual([71, 72]));
    const area = screen.getByRole('region', { name: /^Board/ });
    Object.defineProperties(area, { scrollWidth: { value: 2000 }, clientWidth: { value: 800 }, scrollBy: { value: () => undefined } });
    fireEvent.scroll(area);
    newOrder();
    await aMinute(55_000);
    fireEvent.pointerDown(screen.getByRole('button', { name: 'Show more stages to the right' }));
    await aMinute(6_000);
    expect(cardsIn(PREPARING)).toEqual([71, 72]);
    expect(screen.getByText(CHANGED)).toBeTruthy();
  });

  it.each([['computer to phone', true], ['phone to computer', false]])('still notices who is using it after the layout changes from %s', async (_what, wide) => {
    width.wide = wide;
    renderAt('/tax/returns?view=board&lane=1');
    await waitFor(() => expect(cardsIn(PREPARING)).toEqual([71, 72]));
    turn(!wide);
    await waitFor(() => expect(Boolean(screen.queryByRole('group', { name: 'Stages' }))).toBe(wide));
    act(() => picker(71).focus());
    newOrder();
    await aMinute();
    expect(cardsIn(PREPARING)).toEqual([71, 72]);
    expect(screen.getByText(CHANGED)).toBeTruthy();
  });

  it('says it may be out of date when a check fails, and Check now puts it right', async () => {
    renderAt('/tax/returns?view=board');
    await waitFor(() => expect(cardsIn(PREPARING)).toEqual([71, 72]));
    server.board = () => { throw down(); };
    await aMinute();
    expect(screen.getByText('We couldn’t check for changes, so the Board may be out of date. We’ll keep trying.')).toBeTruthy();
    expect(cardsIn(PREPARING)).toEqual([71, 72]);
    server.board = undefined;
    newOrder();
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Check now' })); });
    await aMinute(0);
    expect(cardsIn(PREPARING)).toEqual([72, 71]);
    expect(screen.queryByText(/may be out of date/)).toBeNull();
  });
});
