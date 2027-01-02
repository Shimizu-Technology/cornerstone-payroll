// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import type { ReactElement } from 'react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { PayrollFilesEntry } from '@/components/payroll-submissions/PayrollFilesEntry';
import { ClientDashboard } from '@/pages/client/ClientDashboard';
import { ClientPayPeriods } from '@/pages/client/ClientPayPeriods';
import { PayrollPeriodPage } from '@/pages/payroll-submissions/PayrollPeriodPage';
import { PayrollPeriodsList } from '@/pages/payroll-submissions/PayrollPeriodsList';
import { clientPeriodState } from './clientPeriodState';

const mocks = vi.hoisted(() => ({ summary: vi.fn(), payPeriods: vi.fn(), list: vi.fn(), get: vi.fn() }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 2, activeOrganizationName: 'Tasa Bookkeeping', activeCompany: { id: 2, payroll_intake_source_types: ['mosa_revel'] } }) }));
vi.mock('@/hooks/useClientViewOnly', () => ({ useClientViewOnly: () => false }));
vi.mock('@/components/layout/Header', () => ({ Header: ({ description }: { description?: string }) => <p>{description}</p> }));
vi.mock('@/services/api', async original => ({
  ...await original<typeof import('@/services/api')>(),
  clientDashboardApi: { summary: mocks.summary },
  clientReportsApi: { dashboard: vi.fn().mockResolvedValue({ stats: {} }) },
  clientDocumentsApi: { list: vi.fn().mockResolvedValue({ meta: { total_count: 0 } }) },
  clientPayPeriodsApi: { list: mocks.payPeriods },
}));
vi.mock('@/services/payrollSubmissions', async original => ({
  ...await original<typeof import('@/services/payrollSubmissions')>(),
  clientPayrollSubmissionsApi: { list: mocks.list, get: mocks.get, employees: vi.fn().mockResolvedValue([]) },
}));

type Screen = 'dashboard' | 'dashboard with firm dates' | 'Pay periods' | 'files card' | 'files list' | 'files page';
type Row = {
  name: string; state: string; expected: boolean; badge: string; sentence: string;
  /** The raw fields an older screen read. None of them may show through. */
  status: string; status_label: string; client_payroll_status?: string; open?: boolean; accepts?: boolean; sent?: boolean;
  action?: { kind: string; status: string; status_label: string };
  /** Finished payrolls leave the dashboard and the open period. */
  filesPagesOnly?: boolean;
};

const waitingAction = { kind: 'waiting_on_cornerstone', status: 'files_sent', status_label: 'Files sent' };
const sendAction = { kind: 'send_files', status: 'waiting_for_files', status_label: 'Nothing sent yet' };
const waiting = { status: 'waiting_for_files', status_label: 'Waiting for files' };
const rows: Row[] = [
  { name: 'not open yet', state: 'not_open', expected: true, badge: 'Not open yet', sentence: 'This period opens for files on Dec 20, 2026.', ...waiting, open: false,
    action: { kind: 'schedule_only', status: 'not_open', status_label: 'Not open yet' } },
  { name: 'open and waiting', state: 'waiting_for_files', expected: true, badge: 'Waiting for files', sentence: 'Tasa Bookkeeping is waiting for your payroll files.', ...waiting, action: sendAction },
  { name: 'files requested', state: 'files_requested', expected: true, badge: 'Files requested', sentence: 'Tasa Bookkeeping asked for files for this pay period. The request is in Messages.',
    status: 'received', status_label: 'Received', sent: true, action: { kind: 'send_files', status: 'files_requested', status_label: 'Requested files needed' } },
  { name: 'files sent', state: 'files_sent', expected: true, badge: 'Sent', sentence: 'Sent Dec 21, 11:00 AM Guam time. Waiting for Tasa Bookkeeping to confirm they have your files.', status: 'submitted', status_label: 'Sent to Cornerstone', sent: true, action: waitingAction },
  { name: 'in review', state: 'files_in_review', expected: true, badge: 'In review', sentence: 'Received by Tasa Bookkeeping. Tasa Bookkeeping is checking your files.', status: 'in_review', status_label: 'In review', sent: true, action: waitingAction },
  { name: 'in review with a real pay period', state: 'files_in_review', expected: false, badge: 'In review', sentence: 'Received by Tasa Bookkeeping. Tasa Bookkeeping is checking your files.', status: 'in_review', status_label: 'In review', sent: true, action: waitingAction },
  { name: 'draft shared', state: 'draft_shared', expected: true, badge: 'Draft ready', sentence: 'Tasa Bookkeeping shared a draft of this payroll.', status: 'draft_ready', status_label: 'Draft ready', sent: true, action: waitingAction },
  { name: 'payroll preview shared', state: 'pending', expected: false, badge: 'Ready for your review', sentence: 'The payroll preview is ready for review.', status: 'draft_ready', status_label: 'Payroll preview ready for review', client_payroll_status: 'pending', sent: true },
  { name: 'nothing started, no portal files', state: 'not_started', expected: true, badge: 'Not started yet', sentence: 'Tasa Bookkeeping hasn’t started this payroll yet.', status: 'waiting_for_files', status_label: 'Messages and drafts', accepts: false,
    action: { kind: 'waiting_on_cornerstone', status: 'being_prepared', status_label: 'Being prepared' } },
  { name: 'real period with no files', state: 'preparing', expected: false, badge: 'Being prepared', sentence: 'Tasa Bookkeeping is preparing this payroll.', status: 'waiting_for_files', status_label: 'Messages and drafts', accepts: false,
    action: { kind: 'waiting_on_cornerstone', status: 'being_prepared', status_label: 'Being prepared' } },
  { name: 'real period still waiting for files', state: 'waiting_for_files', expected: false, badge: 'Waiting for files', sentence: 'Tasa Bookkeeping is waiting for your payroll files.', ...waiting, action: sendAction },
  { name: 'committed', state: 'committed', expected: false, badge: 'Finalized', sentence: 'This payroll is finalized.', status: 'paid', status_label: 'Paid', client_payroll_status: 'committed', filesPagesOnly: true },
  { name: 'voided', state: 'voided', expected: false, badge: 'No longer active', sentence: 'This payroll is no longer active. Any replacement shows in Pay periods.', status: 'in_review', status_label: 'In review', sent: true, filesPagesOnly: true },
];
const badges = [...new Set(rows.map(row => row.badge))];

const firmDates = { files_due_on: '2026-12-21', approval_due_on: '2026-12-22', pay_date: '2026-12-24', files_due_overridden: false, approval_due_overridden: false, warnings: [] };
const facts = (row: Row) => ({
  ref: '9', id: 9, start_date: '2026-12-07', end_date: '2026-12-20', label: 'Dec 7–20, 2026', pay_date: '2026-12-24', opens_on: '2026-12-20',
  status: row.status, status_label: row.status_label, client_payroll_status: row.client_payroll_status ?? 'preparing',
  client_state: row.state, pay_date_expected: row.expected, open_for_files: row.open ?? true, accepts_files: row.accepts ?? true,
  current_revision: row.sent ? 1 : null, last_submitted_at: row.sent ? '2026-12-21T01:00:00Z' : null, status_changed_at: null,
});

function show(place: Screen, row: Row, changes: object = {}): void {
  const period = { ...facts(row), ...changes };
  const meta = { derives_from_schedule: true };
  const firm = place === 'dashboard with firm dates';
  mocks.list.mockResolvedValue({ data: [place.startsWith('files') ? { ...period, firm_schedule: firmDates } : period], meta });
  mocks.get.mockResolvedValue({ data: { ...period, firm_schedule: firmDates, schedule_note: '', thread_id: null, allowed_actions: ['message'], submissions: [], drafts: [], history: [] } });
  mocks.payPeriods.mockResolvedValue({ pay_periods: [], open_period: period, meta: { current_page: 1, per_page: 100, total_count: 0, total_pages: 0, statuses: {}, sources: {}, years: [] } });
  mocks.summary.mockResolvedValue({ data: firm
    ? { enabled: true, can_act: true, pending_changes: 0, attention_items: [], accepts_files: row.accepts ?? true,
      next_action: { ...period, ...row.action, can_act: true, requested_count: 2, thread_id: 5, period_ref: '9', firm_schedule: firmDates } }
    : { enabled: false, next_payday: null } });
  const screens: Record<Screen, ReactElement> = {
    dashboard: <ClientDashboard />, 'dashboard with firm dates': <ClientDashboard />, 'Pay periods': <ClientPayPeriods />,
    'files card': <PayrollFilesEntry />, 'files list': <PayrollPeriodsList audience="client" />, 'files page': <PayrollPeriodPage audience="client" />,
  };
  render(<MemoryRouter initialEntries={['/companies/2/at/9']}><Routes>
    <Route path="/companies/:companyId/at/:ref" element={screens[place]} />
  </Routes></MemoryRouter>, { wrapper: FeedbackProvider });
}

async function region(place: Screen): Promise<HTMLElement> {
  // The files card covers a period with files to send; the Next payroll card says the rest.
  if (place === 'dashboard') return waitFor(() => {
    const text = document.body.textContent ?? '';
    expect(text).toMatch(/Dec 7 – 20, 2026/);
    expect(text).not.toContain('Checking for payroll approvals');
    return document.body;
  });
  if (place === 'dashboard with firm dates') return (await screen.findByText('Payroll Dec 7 – 20, 2026')).closest('[role="region"]') as HTMLElement;
  if (place === 'Pay periods') return (await screen.findByRole('heading', { name: 'Dec 7 – 20, 2026' })).parentElement as HTMLElement;
  if (place === 'files card') return (await screen.findByText('Payroll Dec 7 – 20, 2026')).closest('[role="region"]') as HTMLElement;
  if (place === 'files list') return screen.findByRole('link', { name: /Payroll Dec 7 – 20, 2026/ });
  await screen.findByRole('heading', { name: 'Status' });
  return document.body;
}

beforeEach(() => { vi.clearAllMocks(); });
afterEach(cleanup);

describe.each(rows)('$name', row => {
  it('has one wording', () => {
    expect(clientPeriodState(facts(row), 'Tasa Bookkeeping')).toEqual({ key: row.state, badge: row.badge, sentence: row.sentence, payDateLabel: row.expected ? 'Expected pay date' : 'Pay date' });
  });

  const places: Screen[] = [
    ...(row.filesPagesOnly ? [] : ['dashboard', 'Pay periods', 'files card'] as Screen[]),
    ...(row.action ? ['dashboard with firm dates'] as Screen[] : []),
    'files list', 'files page',
  ];
  it.each(places)('agrees on the %s', async place => {
    show(place, row);
    const area = await region(place);
    const text = (area.textContent ?? '').replace(/\s+/g, ' ');

    // The badge, and no other state's badge.
    expect(text).toContain(row.badge);
    const badgeTexts = within(area).queryAllByText((content, element) => element?.children.length === 0 && badges.includes(content)).map(node => node.textContent);
    expect(new Set([...badgeTexts, row.badge])).toEqual(new Set([row.badge]));

    // The date label, everywhere the date shows.
    const labels = text.match(/(Expected pay|Pay) date(?= ?(?:[A-Z][a-z]{2}, )?Dec 24)/g) ?? [];
    expect(labels.length).toBeGreaterThan(0);
    expect(new Set(labels)).toEqual(new Set([row.expected ? 'Expected pay date' : 'Pay date']));

    // The sentence. The list and the card show the badge alone; the firm card asks for what to do instead.
    const filesCardAlone = place === 'dashboard' && !screen.queryByRole('heading', { name: 'Next payroll' });
    if (['dashboard', 'Pay periods', 'files page'].includes(place) && !filesCardAlone) expect(text).toContain(row.sentence);
    if (place === 'dashboard with firm dates' && row.action?.kind === 'waiting_on_cornerstone') expect(text).toContain(row.sentence);
    const contradictions = rows.filter(other => other.state !== row.state && !row.sentence.startsWith(other.sentence.replace(/\.$/, ''))).map(other => other.sentence);
    for (const sentence of contradictions) expect(text).not.toContain(sentence);
    if (row.sent) expect(text).not.toMatch(/hasn’t started|Nothing sent yet|Opens /);
  });
});

it('says what it said before when the server sends no state yet', () => {
  // Without the firm's name it says "your payroll firm", never another firm's name.
  expect(clientPeriodState({ client_payroll_status: 'preparing' })).toEqual({ badge: 'Being prepared', sentence: 'Your payroll firm is preparing this payroll.', payDateLabel: 'Pay date' });
  expect(clientPeriodState({ client_payroll_status: 'preparing' }, 'Tasa Bookkeeping').sentence).toBe('Tasa Bookkeeping is preparing this payroll.');
  expect(clientPeriodState({ status_label: 'Files sent' })).toEqual({ badge: 'Files sent', sentence: '', payDateLabel: 'Pay date' });
  expect(clientPeriodState({ client_payroll_status: 'preparing', status_label: 'Waiting for files' }).badge).toBe('Waiting for files');
  expect(clientPeriodState({ client_payroll_status: 'approved', status_label: 'Client approved payroll preview' }).badge).toBe('Client approved');
});

const named = (name: string): Row => rows.find(row => row.name === name) as Row;
const olderServer = { client_state: undefined, pay_date_expected: undefined };

it.each([['open and waiting', 'Waiting for files'], ['files sent', 'Sent'], ['in review', 'In review']])('keeps the files card right on an older server: %s', async (name, badge) => {
  show('files card', named(name), olderServer);
  const area = await region('files card');
  expect(within(area).getByText(badge)).toBeTruthy();
  expect(area.textContent).not.toContain('Being prepared');
});

it.each([
  ['files_sent', 'Sent Dec 21, 11:00 AM Guam time. Waiting for Tasa Bookkeeping to confirm they have your files. You don’t need to do anything right now.'],
  ['being_prepared', 'Tasa Bookkeeping is preparing this payroll. You don’t need to do anything right now.'],
  ['approved', 'This payroll is approved. Tasa Bookkeeping is finishing it.'],
  ['changes_requested', 'You asked for a change. Tasa Bookkeeping is working on it. This payroll isn’t approved yet. You don’t need to do anything right now.'],
])('keeps the next step explained on an older server: %s', async (status, body) => {
  show('dashboard with firm dates', { ...named('files sent'), action: { kind: 'waiting_on_cornerstone', status, status_label: 'Older label' } }, olderServer);
  expect(within(await region('dashboard with firm dates')).getByText(body)).toBeTruthy();
});

// Payroll run before the period ends: the card can't say nothing happens until then.
it.each([true, false].flatMap(accepts => [
  ['approved', 'Client approved', 'This payroll is approved. Tasa Bookkeeping is finishing it.'],
  ['changes_requested', 'Changes requested', 'You asked for a change. Tasa Bookkeeping is working on it. This payroll isn’t approved yet.'],
  ['draft_shared', 'Draft ready', 'Tasa Bookkeeping shared a draft of this payroll.'],
  ['files_sent', 'Sent', 'Sent. Waiting for Tasa Bookkeeping to confirm they have your files.'],
  ['preparing', 'Being prepared', 'Tasa Bookkeeping is preparing this payroll.'],
].map(([state, badge, body]) => ({ accepts, state, badge, body }))))('explains an early payroll by its own status: $state (portal files $accepts)', async ({ accepts, state, badge, body }) => {
  show('dashboard with firm dates', { ...named('not open yet'), state, accepts });
  const area = await region('dashboard with firm dates');
  expect(within(area).getByText(badge)).toBeTruthy();
  expect(within(area).getByText(body)).toBeTruthy();
  expect(area.textContent).not.toMatch(/opens for files|after the pay period ends/);
});
