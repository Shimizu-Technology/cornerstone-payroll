// @vitest-environment jsdom
// "What you asked for" and the other places people looked for an answer (round 2: H3, AE2, AD2, M3):
// the next payday on Pay, one list of requests and answers, and paperless in My info. Fictional people only.
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';
import { askedItems, homeAskedLine, type AskedSources, type AskedWords } from './askedFor';
import { brandFrom } from './brand';
import { parseProfile } from './contracts';
import { parseEntryChanges } from './entry-changes-contracts';

const NOW = new Date('2026-12-30T10:00:00+10:00');
const TODAY = '2026-12-30';

type Json = Record<string, unknown>;

function shift(id: string, day: string, request: Json | null): Json {
  return {
    shift_id: id, can_withdraw: false, can_request_change: false,
    effective: { clocked_in_at: `${day}T08:00:00+10:00`, clocked_out_at: `${day}T12:00:00+10:00`, unpaid_break_seconds: 0 },
    change_request: request && {
      id: `9${id}`, shift_id: id, kind: 'change', reason: 'Started later', requested_unpaid_break_seconds: null,
      requested_clocked_in_at: `${day}T08:30:00+10:00`, requested_clocked_out_at: `${day}T12:00:00+10:00`,
      requested_at: `${day}T13:00:00+10:00`, decided_at: null, decision_reason: null, ...request,
    },
  };
}

const changes = (...shifts: Json[]): Json => ({ shifts, withdrawn_entries: [] });
const waitingChange = shift('1', '2026-12-26', { status: 'pending' });
const refusedChange = shift('2', '2026-12-24', { status: 'rejected', decided_at: '2026-12-28T09:00:00+10:00', decision_reason: 'The door log shows 8:00' });

const PROFILE: Json = {
  legal_name: 'Tala Example', email: 'tala@example.com', email_verified: true, phone: '6715550142', phone_confirmed: true,
  address: { address_line1: '100 Example Rd', address_line2: '', city: 'Tamuning', state: 'GU', zip: '96913' },
  payment_method: 'direct_deposit', emergency_contacts: [], address_request: null, other_request_pending: false, other_request: null,
};
const NEW_ADDRESS = { address_line1: '12 Sample Road', address_line2: '', city: 'Dededo', state: 'GU', zip: '96929' };
const addressRequest = (over: Json = {}): Json => ({
  ...PROFILE,
  address_request: { id: 8, status: 'pending', requested: NEW_ADDRESS, submitted_at: '2026-12-29T09:00:00+10:00', decided_at: null, decision_note: null, ...over },
});

const CONSENT_ITEM = {
  kind: 'pay_statements', status: 'not_consented', answer: 'not_answered', requires_access_proof: false, paper_continues: true,
  electronic_only_ready: false, active_consent: null, last_withdrawn_at: null, email_notice_locked_on: false,
  disclosure: { version: '1', title: 'Electronic pay statements', text: 'Example disclosure.', digest: 'a'.repeat(64), draft_marker: false },
};

function app(path: string, {
  features = {}, context = {}, table = {},
}: { features?: Json; context?: Json; table?: Record<string, () => Response> } = {}): { paths: () => string[]; count: (path: string) => number } {
  window.history.pushState({}, '', path);
  const routes: Record<string, () => Response> = {
    '/employee/links': () => Response.json({ links: [{ id: 42, company_name: 'Harbor Finch Kitchen', status: 'active' }] }),
    '/employee/context': () => Response.json({
      first_name: 'Tala', status: 'active', worker_type: 'w2', payroll_firm_name: 'Tasa Bookkeeping', next_payday: '2027-01-08',
      features: { stubs: true, profile_requests: true, ...features }, ...context,
    }),
    '/employee/statements': () => Response.json({ statements: [], years: [], next_page: null }),
    '/employee/job': () => Response.json({ job: null }),
    '/employee/profile': () => Response.json(PROFILE),
    ...table,
  };
  const fetchMock = vi.fn<typeof fetch>(async (input) => {
    const handler = routes[new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '')];
    return handler ? handler() : new Response(null, { status: 404 });
  });
  vi.stubGlobal('fetch', fetchMock);
  render(<EmployeeApp />);
  const paths = (): string[] => fetchMock.mock.calls.map(([input]) => new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, ''));
  return { paths, count: (wanted) => paths().filter((called) => called === wanted).length };
}

const clockRoutes = (body: Json): Record<string, () => Response> => ({ '/employee/clock/entry_changes': () => Response.json(body) });
const askedCard = (): Promise<HTMLElement> => screen.findByRole('region', { name: 'What you asked for' });
const row = (card: HTMLElement, title: string): HTMLElement => within(card).getByRole('heading', { name: title }).closest('li')!;

beforeEach(() => {
  vi.useFakeTimers({ now: NOW, toFake: ['Date'] });
  sessionStorage.setItem('employee-dev-preview-signed-in', 'true');
});

afterEach(() => {
  cleanup();
  sessionStorage.clear();
  localStorage.clear();
  vi.unstubAllGlobals();
  vi.useRealTimers();
});

afterAll(() => {
  vi.unstubAllEnvs();
});

describe('the next payday on Pay', () => {
  it.each([{ width: 'phone', wide: false }, { width: 'desktop', wide: true }])('shows it once on $width, with the Expected wording', async ({ wide }) => {
    vi.stubGlobal('matchMedia', (query: string) => ({ matches: query.includes('min-width') && wide, media: query, addEventListener: vi.fn(), removeEventListener: vi.fn() }));
    app('/pay', { context: { next_payday_expected: true } });
    const payday = await screen.findByRole('region', { name: 'Next payday' });
    expect(payday.textContent).toContain('Friday, Jan 8');
    expect(payday.textContent).toContain('In 9 days');
    expect(payday.textContent).toContain('Expected. The date is set when payroll starts.');
    expect(screen.getAllByText('Next payday')).toHaveLength(1);
  });

  it('shows it while pay stubs are off, and never to someone whose job ended', async () => {
    app('/pay', { features: { stubs: false } });
    expect(await screen.findByRole('region', { name: 'Next payday' })).toBeTruthy();
    cleanup();
    app('/pay', { context: { status: 'former' } });
    expect(await screen.findByRole('heading', { level: 1, name: 'Pay stubs' })).toBeTruthy();
    expect(screen.queryByText('Next payday')).toBeNull();
  });
});

describe('What you asked for on My info', () => {
  it('lists what is waiting first, then a refusal with its reason', async () => {
    app('/my-info', { features: { phone_clock: true }, table: { ...clockRoutes(changes(refusedChange, waitingChange)), '/employee/profile': () => Response.json(addressRequest()) } });
    const card = await askedCard();
    expect(within(card).getAllByRole('heading', { level: 3 }).map((heading) => heading.textContent)).toEqual([
      'New home address', 'Time change for Dec 26', 'Time change for Dec 24',
    ]);
    const time = row(card, 'Time change for Dec 26').textContent;
    expect(time).toContain('Waiting');
    expect(time).toContain('You asked for 8:30 AM – 12:00 PM.');
    expect(time).toContain("Asked Dec 26, 2026. Harbor Finch Kitchen hasn't answered yet.");
    const refused = row(card, 'Time change for Dec 24').textContent;
    expect(refused).toContain('Not approved');
    expect(refused).toContain('They said: The door log shows 8:00');
    expect(refused).toContain('Answered Dec 28, 2026.');
    expect(row(card, 'New home address').textContent).toContain('You asked for 12 Sample Road, Dededo, GU 96929.');
  });

  it('says who to ask when a refusal has no reason', async () => {
    app('/my-info', { table: { '/employee/profile': () => Response.json(addressRequest({ status: 'rejected', decided_at: '2026-12-29T10:00:00+10:00' })) } });
    expect(row(await askedCard(), 'New home address').textContent).toContain("They didn't give a reason. Ask your manager at Harbor Finch Kitchen.");
  });

  it('shows the newest W-4 only, as waiting and then as one they couldn\'t use', async () => {
    const w4 = (signatures: Json[]) => () => Response.json({ can_sign: true, has_draft: false, paper_copies: true, election: null, signatures });
    const signed = { id: '15', year: 2026, received_on: '2026-12-28', status: 'pending', rejection_reason: null };
    const old = { id: '3', year: 2026, received_on: '2026-02-02', status: 'applied', rejection_reason: null };
    const { paths } = app('/my-info', { features: { withholding: true }, table: { '/employee/w4': w4([old, signed]) } });
    const card = await askedCard();
    expect(within(card).getAllByRole('listitem')).toHaveLength(1);
    expect(card.textContent).toContain('Signed Dec 28, 2026. Tasa Bookkeeping is still checking it.');
    // Only the list's own read: no paper scans.
    expect(paths()).not.toContain('/employee/w4_uploads');
    cleanup();
    app('/my-info', { features: { withholding: true }, table: { '/employee/w4': w4([{ ...signed, status: 'invalid', rejection_reason: 'The form edition was out of date' }]) } });
    const answer = (await askedCard()).textContent;
    expect(answer).toContain('Not approved');
    expect(answer).toContain("They couldn't use it: The form edition was out of date. Your withholding hasn't changed.");
  });

  it('shows nothing new to someone who asked for nothing and has no phone clock', async () => {
    const { paths } = app('/my-info');
    expect(await screen.findByRole('region', { name: 'Home address' })).toBeTruthy();
    expect(screen.queryByText('What you asked for')).toBeNull();
    expect(paths()).not.toContain('/employee/clock/entry_changes');
    expect(paths()).not.toContain('/employee/w4');
  });

  it('keeps the rest when one part fails, and says something is missing', async () => {
    app('/my-info', { features: { phone_clock: true }, table: {
      '/employee/clock/entry_changes': () => new Response(null, { status: 500 }), '/employee/profile': () => Response.json(addressRequest()),
    } });
    const card = await askedCard();
    expect(within(card).getByRole('heading', { name: 'New home address' })).toBeTruthy();
    expect(card.textContent).toContain("Some answers couldn't load.");
  });

  it('shows three, and the rest on request', async () => {
    app('/my-info', { features: { phone_clock: true }, table: clockRoutes(changes(...[1, 2, 3, 4, 5].map((n) => shift(String(n), `2026-12-2${n}`, { status: 'pending' })))) });
    const card = await askedCard();
    expect(within(card).getAllByRole('listitem')).toHaveLength(3);
    await userEvent.click(within(card).getByRole('button', { name: 'Show all 5' }));
    expect(within(card).getAllByRole('listitem')).toHaveLength(5);
  });

  it('drops the request from the list when it is cancelled in Home address', async () => {
    const { count } = app('/my-info', { table: { '/employee/profile': () => Response.json(addressRequest()), '/employee/address_requests/8': () => Response.json(PROFILE) } });
    await askedCard();
    await userEvent.click(screen.getByRole('button', { name: 'Cancel request' }));
    await waitFor(() => expect(screen.queryByRole('region', { name: 'What you asked for' })).toBeNull());
    expect(count('/employee/profile')).toBe(1);
  });

  it('hides an amount someone wrote in an answer, like every other amount', async () => {
    app('/my-info', { features: { phone_clock: true }, table: clockRoutes(changes(shift('2', '2026-12-24', {
      status: 'rejected', decided_at: '2026-12-28T09:00:00+10:00', decision_reason: 'You were already paid $40.00 for this',
    }))) });
    const card = await askedCard();
    expect(card.textContent).not.toContain('40.00');
    expect(card.textContent).toContain('You were already paid');
  });

  it('names the company, never a manager or a W-4, to a contractor', async () => {
    const { paths } = app('/my-info', { context: { worker_type: '1099' }, features: { phone_clock: true }, table: {
      ...clockRoutes(changes(shift('2', '2026-12-24', { status: 'rejected', decided_at: '2026-12-28T09:00:00+10:00' }))),
      '/employee/profile': () => Response.json(addressRequest()),
    } });
    const card = await askedCard();
    expect(card.textContent).toContain('Ask Harbor Finch Kitchen.');
    expect(card.textContent).not.toMatch(/manager|employer|W-4/i);
    expect(paths()).not.toContain('/employee/w4');
  });
});

describe('the line on Home', () => {
  const openHome = (options: Parameters<typeof app>[1]) => app('/', options);

  it('says what is waiting and opens the list', async () => {
    openHome({ features: { phone_clock: true }, table: clockRoutes(changes(waitingChange)) });
    const line = await askedCard();
    expect(line.textContent).toContain('Your time change for Dec 26 is waiting for an answer.');
    await userEvent.click(within(line).getByRole('link', { name: 'See what you asked for' }));
    expect(await screen.findByRole('heading', { level: 1, name: 'My info' })).toBeTruthy();
    await waitFor(() => expect(document.activeElement?.id).toBe('asked-for'));
  });

  it('reads each part once per visit, not every time Home opens', async () => {
    const { count } = openHome({ features: { phone_clock: true }, table: clockRoutes(changes(waitingChange)) });
    await askedCard();
    await userEvent.click(screen.getAllByRole('link', { name: 'Pay' })[0]);
    expect(await screen.findByRole('heading', { level: 1, name: 'Pay stubs' })).toBeTruthy();
    await userEvent.click(screen.getAllByRole('link', { name: 'Home' })[0]);
    await askedCard();
    expect(count('/employee/clock/entry_changes')).toBe(1);
    expect(count('/employee/profile')).toBe(1);
  });

  it('stays quiet when the reads fail, and when nothing was asked for', async () => {
    const failed = openHome({ features: { phone_clock: true }, table: {
      '/employee/clock/entry_changes': () => new Response(null, { status: 500 }), '/employee/profile': () => new Response(null, { status: 500 }),
    } });
    await waitFor(() => expect(failed.count('/employee/profile')).toBe(1));
    expect(await screen.findByText('No pay stubs yet')).toBeTruthy();
    expect(screen.queryByText(/asked for/)).toBeNull();
    expect(screen.queryByText('Something went wrong')).toBeNull();
    cleanup();
    const nothing = openHome({});
    await waitFor(() => expect(nothing.count('/employee/profile')).toBe(1));
    expect(screen.queryByText(/asked for/)).toBeNull();
    expect(nothing.paths()).not.toContain('/employee/clock/entry_changes');
  });
});

describe('the list and the line, by day', () => {
  const words: AskedWords = { brand: brandFrom({ name: 'Harbor Finch Kitchen', logo_url: null, primary_color: null, accent_color: null }), contractor: false, firm: 'Tasa Bookkeeping', today: TODAY };
  const from = (over: { changes?: Json[]; profile?: Json } = {}): AskedSources => ({
    entryChanges: over.changes ? parseEntryChanges(changes(...over.changes)) : null,
    profile: over.profile ? parseProfile(over.profile) : null,
    w4Signatures: null,
  });
  const line = (sources: AskedSources): string | null => homeAskedLine(askedItems(sources, words), TODAY);
  const answered = (status: string, day: string): Json => shift('2', '2026-12-10', { status, decided_at: `${day}T09:00:00+10:00` });

  it('mentions an answer on Home for a week, and keeps it on the list for 60 days', () => {
    expect(line(from({ changes: [answered('approved', '2026-12-23')] }))).toBe('Your time change for Dec 10 was approved.');
    expect(line(from({ changes: [answered('rejected', '2026-12-23')] }))).toBe("Your time change for Dec 10 wasn't approved.");
    expect(line(from({ changes: [answered('approved', '2026-12-22')] }))).toBeNull();
    expect(askedItems(from({ changes: [answered('approved', '2026-12-22')] }), words)).toHaveLength(1);
    const long = (day: string): AskedSources => from({ profile: addressRequest({ status: 'approved', decided_at: `${day}T09:00:00+10:00` }) });
    expect(askedItems(long('2026-10-31'), words)).toHaveLength(1);
    expect(askedItems(long('2026-10-30'), words)).toHaveLength(0);
  });

  it('counts several in one sentence', () => {
    expect(line(from({ changes: [waitingChange, refusedChange], profile: addressRequest() }))).toBe('You asked for 3 changes: 1 answered, 2 waiting.');
  });

  it('leaves out an entry they withdrew themselves, and a change a manager asked for', () => {
    expect(line(from({ changes: [shift('1', '2026-12-26', { status: 'cancelled', decided_at: '2026-12-27T09:00:00+10:00' })] }))).toBeNull();
    const other = (who: string): Json => ({ ...PROFILE, other_request_pending: true, other_request: { from: who, address: true, sent_at: '2026-12-28T09:00:00+10:00' } });
    expect(line(from({ profile: other('manager') }))).toBeNull();
    expect(line(from({ profile: other('you') }))).toBe('Change to your address is waiting for an answer.');
  });

  it('says a request was replaced by a change from the employer', () => {
    const [item] = askedItems(from({ profile: addressRequest({ status: 'superseded', decided_at: '2026-12-29T09:00:00+10:00' }) }), words);
    expect(item).toMatchObject({ status: 'replaced', answer: 'Replaced by a change from your employer.' });
  });

  it('names the day when the times asked for are on another one', () => {
    const night = shift('1', '2026-12-26', { status: 'pending', requested_clocked_out_at: '2026-12-27T01:00:00+10:00', requested_unpaid_break_seconds: 1800 });
    expect(askedItems(from({ changes: [night] }), words)[0].detail).toBe('You asked for 8:30 AM – Dec 27 1:00 AM, 30 min unpaid break.');
  });
});

describe('paperless in My info', () => {
  const consents = (item: Json) => () => Response.json({ consents: [item] });

  it('links to the same choice, says paper still comes, and reads the answers once', async () => {
    const { count } = app('/my-info', { features: { delivery_consent: true }, table: { '/employee/delivery_consents': consents(CONSENT_ITEM) } });
    const card = await screen.findByRole('region', { name: 'How you get pay stubs' });
    expect(card.textContent).toContain('paper copies still come');
    expect(within(card).getByRole('link', { name: 'Choose paper or paperless' }).getAttribute('href')).toBe('/go-paperless');
    expect(count('/employee/delivery_consents')).toBe(1);
  });

  it('sends someone who already answered to the card that changes it, each time they tap', async () => {
    app('/my-info', { features: { delivery_consent: true }, table: { '/employee/delivery_consents': consents({ ...CONSENT_ITEM, answer: 'keep_paper' }) } });
    const card = await screen.findByRole('region', { name: 'How you get pay stubs' });
    expect(card.textContent).toContain('You chose paper.');
    const link = within(card).getByRole('link', { name: 'Change how you get pay stubs' });
    for (let tap = 0; tap < 2; tap += 1) {
      await userEvent.click(link);
      await waitFor(() => expect(document.activeElement?.id).toBe('delivery-pay_statements'));
    }
  });

  it('shows nothing when the company hasn\'t turned it on', async () => {
    app('/my-info');
    expect(await screen.findByRole('region', { name: 'Home address' })).toBeTruthy();
    expect(screen.queryByText('How you get pay stubs')).toBeNull();
  });
});
