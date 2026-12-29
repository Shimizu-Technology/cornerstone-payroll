// @vitest-environment jsdom
import { act, cleanup, render, screen, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { clientDashboardApi, clientPayPeriodsApi, type ClientDashboardSummary, type ClientNextAction, type ClientOpenFileRequest } from '@/services/api';
import { ClientDashboard } from './ClientDashboard';

vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 2, activeCompany: { id: 2, name: 'Harbor Finch Kitchen' }, activeOrganizationName: 'Cornerstone' }) }));
vi.mock('@/components/layout/Header', () => ({ Header: () => null }));
vi.mock('@/components/payroll-submissions/PayrollFilesEntry', () => ({ PayrollFilesEntry: () => <p>Legacy pay period files card</p> }));
vi.mock('@/services/api', () => ({
  clientDashboardApi: { summary: vi.fn() },
  clientReportsApi: { dashboard: vi.fn().mockResolvedValue({ stats: {} }) },
  clientDocumentsApi: { list: vi.fn().mockResolvedValue({ meta: { total_count: 0 } }) },
  clientPayPeriodsApi: { list: vi.fn() },
}));

const firmDates = {
  files_due_on: '2026-12-14', approval_due_on: '2026-12-16', pay_date: '2026-12-18',
  files_due_overridden: false, approval_due_overridden: false, warnings: [],
};
const period = { start_date: '2026-11-29', end_date: '2026-12-12', pay_date: '2026-12-18', opens_on: '2026-12-12', firm_schedule: firmDates };

function enabled(next_action: ClientNextAction, overrides: Partial<Extract<ClientDashboardSummary, { enabled: true }>> = {}): { data: ClientDashboardSummary } {
  return { data: { enabled: true, can_act: true, pending_changes: 0, attention_items: [], accepts_files: true, next_action, ...overrides } };
}

function renderDashboard(summary: { data: ClientDashboardSummary }) {
  vi.mocked(clientDashboardApi.summary).mockResolvedValue(summary);
  return render(<MemoryRouter><ClientDashboard /></MemoryRouter>);
}

async function nextActionRegion(name: string): Promise<HTMLElement> {
  const heading = await screen.findByRole('heading', { name });
  return heading.closest('[role="region"]') as HTMLElement;
}

beforeEach(() => {
  vi.mocked(clientPayPeriodsApi.list).mockResolvedValue({ pay_periods: [] } as unknown as Awaited<ReturnType<typeof clientPayPeriodsApi.list>>);
});
afterEach(() => { cleanup(); vi.clearAllMocks(); });

it('keeps the existing dashboard when payroll.firm_ops is off', async () => {
  renderDashboard({ data: { enabled: false } });
  expect(await screen.findByText('No payroll needs your approval right now.')).toBeTruthy();
  expect(screen.getByText('Legacy pay period files card')).toBeTruthy();
  expect(screen.queryByRole('region', { name: /Approve payroll|Send payroll files|Next payroll/ })).toBeNull();
  expect(clientDashboardApi.summary).toHaveBeenCalledWith(undefined, 2);
  // No firm dates in the app: it says so, with a way to ask, and never makes a date up.
  const note = screen.getByRole('heading', { name: 'Send-by and approve-by days' }).closest('section') as HTMLElement;
  expect(note.textContent).toContain('Cornerstone hasn’t put send-by or approve-by days here.');
  expect(within(note).getByRole('button', { name: 'Ask Cornerstone' })).toBeTruthy();
});

it('falls back to the existing dashboard when the summary cannot load', async () => {
  vi.mocked(clientDashboardApi.summary).mockRejectedValue(new Error('unavailable'));
  render(<MemoryRouter><ClientDashboard /></MemoryRouter>);
  expect(await screen.findByText('Legacy pay period files card')).toBeTruthy();
  // Unknown, so it doesn't claim the firm has no dates.
  expect(screen.queryByRole('heading', { name: 'Send-by and approve-by days' })).toBeNull();
});

it('reserves the attention area while it checks, without showing either dashboard early', () => {
  vi.mocked(clientDashboardApi.summary).mockReturnValue(new Promise(() => {}));
  render(<MemoryRouter><ClientDashboard /></MemoryRouter>);
  // Skeleton bars shaped like the card, with one status for screen readers.
  const status = screen.getAllByRole('status').find((node) => node.textContent === 'Checking for payroll approvals…');
  expect(status?.closest('[aria-busy="true"]')).not.toBeNull();
  expect(status?.closest('[aria-busy="true"]')?.parentElement?.className).toContain('min-h-24');
  expect(screen.queryByText('Legacy pay period files card')).toBeNull();
});

it('asks a client manager to approve payroll first, with firm schedule dates in Guam time', async () => {
  renderDashboard(enabled({ kind: 'approve_payroll', status: 'awaiting_approval', status_label: 'Ready for your approval', can_act: true, pay_period_id: 19, run_purpose: 'regular', ...period }));
  const region = await nextActionRegion('Approve payroll');
  expect(within(region).getByText('Payroll Nov 29 – Dec 12, 2026')).toBeTruthy();
  expect(within(region).getByText('Ready for your approval')).toBeTruthy();
  expect(within(region).getByRole('link', { name: 'Open payroll preview' })).toHaveProperty('pathname', '/companies/2/pay-runs/19/overview');
  expect(within(region).getByRole('heading', { name: 'Dates for this payday' })).toBeTruthy();
  expect(within(region).getByText('Mon, Dec 14, 2026')).toBeTruthy();
  expect(within(region).getByText('Wed, Dec 16, 2026')).toBeTruthy();
  expect(within(region).getByText('Fri, Dec 18, 2026')).toBeTruthy();
  expect(within(region).getByText(/Guam time \(ChST\).*separate from IRS and Guam statutory tax deposit due dates/)).toBeTruthy();
  // One next action: the old approval and files cards are gone.
  expect(screen.queryByText('Legacy pay period files card')).toBeNull();
  expect(screen.queryByText('No payroll needs your approval right now.')).toBeNull();
});

it('shows a client viewer the approval read-only', async () => {
  renderDashboard(enabled({ kind: 'approve_payroll', status: 'awaiting_approval', status_label: 'Waiting for approval', can_act: false, pay_period_id: 19, ...period }, { can_act: false }));
  const region = await nextActionRegion('Payroll is waiting for approval');
  expect(within(region).getByText(/A client manager approves it; you can view it/)).toBeTruthy();
  expect(within(region).getByRole('link', { name: 'View payroll preview' })).toBeTruthy();
  expect(within(region).queryByRole('link', { name: 'Open payroll preview' })).toBeNull();
});

it('tells a manager who is not the approver that an authorized approver decides', async () => {
  renderDashboard(enabled({ kind: 'approve_payroll', status: 'awaiting_approval', status_label: 'Waiting for approval', can_act: false, pay_period_id: 19, ...period }));
  const region = await nextActionRegion('Payroll is waiting for approval');
  expect(within(region).getByText(/An authorized approver reviews and approves payroll/)).toBeTruthy();
  expect(within(region).queryByText(/A client manager approves it/)).toBeNull();
});

it('asks for requested files instead of saying nothing is needed', async () => {
  renderDashboard(enabled({ kind: 'send_files', status: 'files_requested', status_label: 'Requested file needed', client_state: 'files_requested', can_act: true, requested_count: 1, thread_id: 77, period_ref: '41', ...period }));
  const region = await nextActionRegion('Send requested files');
  expect(within(region).getByText('Files requested')).toBeTruthy();
  expect(within(region).getByText(/Cornerstone asked for a file for this pay period and is waiting on it\. Reply with it in/)).toBeTruthy();
  expect(within(region).getByRole('link', { name: 'Send requested files' }).getAttribute('href')).toBe('/messages?thread_id=77');
  expect(screen.queryByText('Files sent')).toBeNull();
  expect(screen.queryByText(/don’t need to do anything/)).toBeNull();
});

it('offers no files page fallback for requested files when portal files are off', async () => {
  renderDashboard(enabled({ kind: 'send_files', status: 'files_requested', status_label: 'Requested files needed', can_act: true, requested_count: 2, period_ref: '41', ...period }, { accepts_files: false }));
  const region = await nextActionRegion('Send requested files');
  expect(within(region).getByText(/asked for 2 files for this pay period and is waiting on them/)).toBeTruthy();
  expect(within(region).queryAllByRole('link')).toHaveLength(0);
});

it('describes an approved payroll without assuming who approved it', async () => {
  renderDashboard(enabled({ kind: 'waiting_on_cornerstone', status: 'approved', status_label: 'Payroll approved', client_state: 'approved', can_act: false, pay_period_id: 19, ...period }));
  const region = await nextActionRegion('Waiting on Cornerstone');
  expect(within(region).getByText('This payroll is approved. Cornerstone is finishing it.')).toBeTruthy();
});

it('refreshes the next action when portal work changes', async () => {
  vi.mocked(clientDashboardApi.summary)
    .mockResolvedValueOnce(enabled({ kind: 'send_files', status: 'waiting_for_files', status_label: 'Nothing sent yet', can_act: true, period_ref: '2026-11-29_2026-12-12', ...period }))
    .mockResolvedValue(enabled({ kind: 'waiting_on_cornerstone', status: 'files_sent', status_label: 'Files sent', client_state: 'files_sent', can_act: false, period_ref: '41', ...period }));
  render(<MemoryRouter><ClientDashboard /></MemoryRouter>);
  await nextActionRegion('Send payroll files');
  await act(async () => { window.dispatchEvent(new Event('portal-work-changed')); });
  const region = await nextActionRegion('Waiting on Cornerstone');
  expect(within(region).getByText('Sent')).toBeTruthy();
  expect(screen.queryByRole('heading', { name: 'Send payroll files' })).toBeNull();
});

it('keeps the shown next action when a refresh fails', async () => {
  vi.mocked(clientDashboardApi.summary)
    .mockResolvedValueOnce(enabled({ kind: 'none' }))
    .mockRejectedValue(new Error('offline'));
  render(<MemoryRouter><ClientDashboard /></MemoryRouter>);
  await nextActionRegion('No payroll in progress');
  await act(async () => { window.dispatchEvent(new Event('focus')); });
  expect(screen.getByRole('heading', { name: 'No payroll in progress' })).toBeTruthy();
  expect(screen.queryByText('Legacy pay period files card')).toBeNull();
});

it('asks for payroll files when the period is open', async () => {
  renderDashboard(enabled({ kind: 'send_files', status: 'waiting_for_files', status_label: 'Nothing sent yet', client_state: 'waiting_for_files', can_act: true, period_ref: '2026-11-29_2026-12-12', ...period }));
  const region = await nextActionRegion('Send payroll files');
  expect(within(region).getByRole('link', { name: 'Send payroll files' }).getAttribute('href')).toBe('/payroll-files/2026-11-29_2026-12-12');
  expect(within(region).getByText('Waiting for files')).toBeTruthy();
});

it('after the client asks for a change, says the firm is working on it and never asks for files again', async () => {
  renderDashboard(enabled({ kind: 'waiting_on_cornerstone', status: 'changes_requested', status_label: 'Changes requested', client_state: 'changes_requested', can_act: false, period_ref: '41', pay_period_id: 702, ...period }));
  const region = await nextActionRegion('Waiting on Cornerstone');
  expect(within(region).getByText('You asked for a change. Cornerstone is working on it. This payroll isn’t approved yet. You don’t need to do anything right now.')).toBeTruthy();
  expect(within(region).getByRole('link', { name: 'View the draft' })).toBeTruthy();
  expect(region.textContent).not.toMatch(/send (updated|payroll) files/i);
  expect(screen.queryByRole('heading', { name: 'Send payroll files' })).toBeNull();
});

it('says Files sent after upload with no Send payroll files card anywhere', async () => {
  renderDashboard(enabled({ kind: 'waiting_on_cornerstone', status: 'files_sent', status_label: 'Files sent', client_state: 'files_sent', can_act: false, period_ref: '41', last_submitted_at: '2026-12-13T01:00:00Z', ...period }));
  const region = await nextActionRegion('Waiting on Cornerstone');
  // The status shows once, as the badge, not repeated as the heading.
  expect(within(region).getAllByText('Sent')).toHaveLength(1);
  // Only what the app knows: when the files went, and that the firm hasn't confirmed yet.
  expect(within(region).getByText(/Sent Dec 13, 11:00 AM ChST\. Waiting for Cornerstone to confirm they have your files\./)).toBeTruthy();
  expect(region.textContent).not.toMatch(/opened|has your files/);
  expect(within(region).getByRole('link', { name: 'View what you sent' }).getAttribute('href')).toBe('/payroll-files/41');
  expect(screen.queryByText(/Send payroll files/)).toBeNull();
  expect(screen.queryByText('Being prepared')).toBeNull();
});

it('says Being prepared when Cornerstone prepares payroll without client files', async () => {
  renderDashboard(enabled({ kind: 'waiting_on_cornerstone', status: 'being_prepared', status_label: 'Being prepared', client_state: 'preparing', can_act: false, period_ref: '2026-11-29_2026-12-12', ...period }, { accepts_files: false }));
  const region = await nextActionRegion('Waiting on Cornerstone');
  expect(within(region).getByText('Being prepared')).toBeTruthy();
  expect(within(region).getByText(/Cornerstone is preparing this payroll/)).toBeTruthy();
  // Portal files are off, so there is no files page to open.
  expect(within(region).queryAllByRole('link')).toHaveLength(0);
  expect(screen.queryByText('Files sent')).toBeNull();
  expect(screen.queryByText(/Send payroll files/)).toBeNull();
});

it('says Not started yet, never Being prepared, before a pay period exists', async () => {
  renderDashboard(enabled({ kind: 'waiting_on_cornerstone', status: 'being_prepared', status_label: 'Being prepared', client_state: 'not_started', pay_date_expected: true, can_act: false, period_ref: '2026-11-29_2026-12-12', ...period }, { accepts_files: false }));
  const region = await nextActionRegion('Waiting on Cornerstone');
  expect(within(region).getByText('Not started yet')).toBeTruthy();
  expect(within(region).getByText(/Cornerstone hasn’t started this payroll yet/)).toBeTruthy();
  expect(within(region).queryByText(/preparing|Being prepared/)).toBeNull();
  expect(within(region).queryAllByRole('link')).toHaveLength(0);
});

it('shows an unopened period as read-only schedule info with no upload link', async () => {
  renderDashboard(enabled({ kind: 'schedule_only', status: 'not_open', status_label: 'Not open yet', client_state: 'not_open', pay_date_expected: true, can_act: false, period_ref: null, ...period }));
  const region = await nextActionRegion('Next payroll');
  expect(within(region).getByText('Not open yet')).toBeTruthy();
  expect(within(region).getByText(/opens for files on Dec 12, 2026/)).toBeTruthy();
  expect(within(region).getByText('Files due')).toBeTruthy();
  expect(within(region).getByText('Approve by')).toBeTruthy();
  expect(within(region).getByText('Expected pay date')).toBeTruthy();
  expect(within(region).queryAllByRole('link')).toHaveLength(0);
  expect(within(region).queryAllByRole('button')).toHaveLength(0);
});

it('is quiet when no payroll is in progress', async () => {
  renderDashboard(enabled({ kind: 'none' }));
  expect(await nextActionRegion('No payroll in progress')).toBeTruthy();
});

it('lists live pending changes with deep links', async () => {
  renderDashboard(enabled({ kind: 'approve_payroll', status: 'awaiting_approval', status_label: 'Ready for your approval', can_act: true, pay_period_id: 19, ...period }, {
    pending_changes: 4,
    attention_items: [
      { kind: 'payroll_approvals', count: 1, can_act: true, pay_period_id: 19 },
      { kind: 'employee_change_requests', count: 2, can_act: true },
      { kind: 'returned_employee_updates', count: 1, can_act: true },
    ],
  }));
  const card = await screen.findByRole('region', { name: 'Needs your attention' });
  expect(within(card).getByText('4').parentElement?.textContent).toBe('4 pending items');
  expect(within(card).getByText('1 payroll preview waiting for approval')).toBeTruthy();
  expect(within(card).getByRole('link', { name: 'Review and approve' })).toHaveProperty('pathname', '/companies/2/pay-runs/19/overview');
  expect(within(card).getByText('2 employee address changes to review')).toBeTruthy();
  expect(within(card).getByRole('link', { name: 'Review address changes' }).getAttribute('href')).toBe('/change-requests');
  expect(within(card).getByText('1 employee update sent back by Cornerstone')).toBeTruthy();
  expect(within(card).getByRole('link', { name: 'Fix employee updates' }).getAttribute('href')).toBe('/companies/2/employees?needs_attention=true');
});

it('links a client manager to the W-4 and W-9 reviews the API counts', async () => {
  renderDashboard(enabled({ kind: 'none' }, {
    pending_changes: 3,
    attention_items: [
      { kind: 'w4_reviews', count: 1, can_act: true },
      { kind: 'w9_reviews', count: 2, can_act: true },
    ],
  }));
  const card = await screen.findByRole('region', { name: 'Needs your attention' });
  expect(within(card).getByText('1 W-4 to review')).toBeTruthy();
  expect(within(card).getByRole('link', { name: 'Review W-4s' }).getAttribute('href')).toBe('/companies/2/employees/w4-reviews');
  expect(within(card).getByText('2 contractor W-9s to review')).toBeTruthy();
  expect(within(card).getByRole('link', { name: 'Review W-9s' }).getAttribute('href')).toBe('/companies/2/employees/w9-reviews');
});

it('says nothing needs attention when the count is zero', async () => {
  renderDashboard(enabled({ kind: 'none' }));
  const card = await screen.findByRole('region', { name: 'Needs your attention' });
  expect(within(card).getByText('Nothing needs your attention right now.')).toBeTruthy();
  expect(within(card).getByText('0').parentElement?.textContent).toBe('0 pending items');
  // A flex badge drops a leading space in its own text item ("0pending items").
  expect(within(card).getByText('0').parentElement?.className).not.toContain('flex');
});

it('uses the singular for one pending item', async () => {
  renderDashboard(enabled({ kind: 'none' }, { pending_changes: 1, attention_items: [{ kind: 'employee_change_requests', count: 1, can_act: true }] }));
  const card = await screen.findByRole('region', { name: 'Needs your attention' });
  expect(within(card).getByText('1', { selector: '.tabular-nums' }).parentElement?.textContent).toBe('1 pending item');
});

it.each([390, 1280])('keeps the same single next action and 44px targets at %ipx', async width => {
  window.innerWidth = width;
  renderDashboard(enabled({ kind: 'send_files', status: 'waiting_for_files', status_label: 'Nothing sent yet', can_act: true, period_ref: '2026-11-29_2026-12-12', ...period }, {
    pending_changes: 1, attention_items: [{ kind: 'employee_change_requests', count: 1, can_act: true }],
  }));
  const region = await nextActionRegion('Send payroll files');
  expect(within(region).getByRole('link', { name: 'Send payroll files' }).className).toContain('min-h-11');
  expect(screen.getByRole('link', { name: 'Review address changes' }).className).toContain('min-h-11');
  // Stacked on a phone, side by side from lg.
  expect(region.parentElement?.parentElement?.className).toContain('lg:grid-cols-5');
  expect(screen.getAllByRole('heading', { name: 'Send payroll files' })).toHaveLength(1);
});

it.each([
  ['off', (requests: ClientOpenFileRequest[]) => ({ data: { enabled: false, open_file_requests: requests } as ClientDashboardSummary })],
  ['on', (requests: ClientOpenFileRequest[]) => enabled({ kind: 'none' }, { open_file_requests: requests })],
])('lists what the firm asked for, by when, with a button to each request, with firm_ops %s', async (_switch, summary) => {
  renderDashboard(summary([
    { id: 7, title: 'Signed timesheet', due_on: '2026-12-30', thread_id: 41, payroll_submission_period_label: 'Dec 14–27, 2026', requested_at: '2026-12-26T00:00:00Z' },
    { id: 8, title: 'Insurance card', due_on: null, thread_id: 42, employee_name: 'Wren Example', requested_at: '2026-12-26T00:00:00Z' },
  ]));
  const region = await screen.findByRole('region', { name: 'Cornerstone asked for 2 files' });
  expect(within(region).getByText('Needed by Dec 30, 2026 · Pay period Dec 14–27, 2026')).toBeTruthy();
  expect(within(region).getByText('No due date · For Wren Example')).toBeTruthy();
  expect(within(region).getByRole('link', { name: 'Send the file: Signed timesheet' }).getAttribute('href')).toBe('/messages?thread_id=41&request=7');
  expect(within(region).getByRole('link', { name: 'Send the file: Insurance card' }).getAttribute('href')).toBe('/messages?thread_id=42&request=8');
});

it('shows no request card when nothing is asked for, and a view-only link when the client can only read', async () => {
  renderDashboard(enabled({ kind: 'none' }, { open_file_requests: [] }));
  await screen.findByRole('heading', { name: 'No payroll in progress' });
  expect(screen.queryByRole('region', { name: /asked for/ })).toBeNull();
  cleanup();
  renderDashboard(enabled({ kind: 'none' }, { can_act: false, open_file_requests: [{ id: 7, title: 'Signed timesheet', due_on: null, thread_id: 41, requested_at: '2026-12-26T00:00:00Z' }] }));
  const region = await screen.findByRole('region', { name: 'Cornerstone asked for a file' });
  expect(within(region).getByRole('link', { name: 'View the request: Signed timesheet' })).toBeTruthy();
});
