// @vitest-environment jsdom
import { useState } from 'react';
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { fulfillmentView } from '@/components/payroll/fulfillment/fulfillmentFixtures';
import { FirmPayrollRunBoardPanel, type RunBoardClient } from './FirmPayrollRunBoardPanel';
import type { RunBoardResponse, RunBoardRow } from '@/services/clientInbox';

const mocks = vi.hoisted(() => ({ runBoard: vi.fn(), onOpenLink: vi.fn() }));
vi.mock('@/services/clientInbox', async original => ({ ...await original<object>(), clientInboxApi: { runBoard: mocks.runBoard } }));
const fulfillment = vi.hoisted(() => ({ get: vi.fn(), update: vi.fn() }));
vi.mock('@/services/fulfillmentSteps', async original => ({ ...await original<object>(), fulfillmentStepsApi: fulfillment }));

const baseRow: RunBoardRow = {
  key: 'pay_period:11',
  company_id: 2,
  company_name: 'Alpha Reef Bakery',
  is_demo: false,
  source: 'pay_period',
  pay_period_id: 11,
  pay_period_status: 'draft',
  correction_run: false,
  submission_period_id: 21,
  submission_status: 'waiting_for_files',
  start_date: '2026-11-15',
  end_date: '2026-11-28',
  period_label: 'Nov 15 – Nov 28, 2026',
  files_open: true,
  files_due_on: '2026-11-30',
  approval_due_on: '2026-12-02',
  pay_date: '2026-12-04',
  files_due_overridden: false,
  approval_due_overridden: false,
  warnings: [],
  stage: 'awaiting_files',
  next_owner: 'client',
  portal_files_enabled: true,
  staff_contact: { user_id: 5, name: 'Lead Staffer', team_role: 'lead' },
  blockers: [
    { kind: 'files_overdue', label: 'Payroll files are overdue', severity: 'danger', overdue: true, due_on: '2026-11-30' },
    { kind: 'unverified_lifecycle_changes', label: '1 employee update to verify', severity: 'warning', overdue: false, count: 1, link: '/companies/2/verifications' },
  ],
  overdue: true,
  tax_deposits: { active: true, status: 'overdue', overdue_count: 2, open_count: 2, undated_count: 0, next_due_on: null },
  links: { primary: '/companies/2/pay-runs/11/work', pay_period: '/companies/2/pay-runs/11/work', submission_period: '/companies/2/payroll-submissions/21' },
};

const readyRow: RunBoardRow = {
  ...baseRow,
  key: 'pay_period:12',
  correction_run: true,
  company_id: 3,
  company_name: 'Bravo Tide Rentals',
  pay_period_id: 12,
  submission_period_id: null,
  stage: 'ready_to_commit',
  next_owner: 'cornerstone',
  staff_contact: null,
  blockers: [],
  overdue: false,
  files_due_on: '2026-12-14',
  approval_due_on: '2026-12-16',
  pay_date: '2026-12-18',
  files_due_overridden: true,
  tax_deposits: { active: false },
  links: { primary: '/companies/3/pay-runs/12/work', pay_period: '/companies/3/pay-runs/12/work', submission_period: '/companies/3/payroll-submissions/2026-11-29_2026-12-12' },
};

const demoRow: RunBoardRow = {
  ...baseRow,
  key: 'cycle:4:2026-11-29_2026-12-12',
  company_id: 4,
  company_name: 'Sample Demo Diner',
  is_demo: true,
  source: 'schedule',
  pay_period_id: null,
  submission_period_id: null,
  stage: 'draft',
  next_owner: 'cornerstone',
  blockers: [],
  overdue: false,
  files_open: false,
  tax_deposits: { active: false },
  links: { primary: '/companies/4/payroll-submissions/2026-11-29_2026-12-12', pay_period: null, submission_period: '/companies/4/payroll-submissions/2026-11-29_2026-12-12' },
};

function response(overrides: Partial<RunBoardResponse> = {}): RunBoardResponse {
  return {
    enabled: true,
    data: [baseRow, readyRow, demoRow],
    summary: {
      total_active_runs: 2, overdue_count: 1, awaiting_files_count: 1, changes_requested_count: 0, draft_count: 0,
      awaiting_approval_count: 0, ready_to_commit_count: 1, waiting_on_client_count: 1, blocked_count: 1, unassigned_count: 1,
    },
    meta: { as_of: '2026-12-07', enabled_company_count: 3, live_company_count: 2, demo_run_count: 1 },
    ...overrides,
  };
}

const enabledClients: RunBoardClient[] = [
  { id: 3, name: 'Bravo Tide Rentals' },
  { id: 5, name: 'Coral No Runs Yet' },
  { id: 2, name: 'Alpha Reef Bakery' },
  { id: 4, name: 'Sample Demo Diner', demo: true },
];

function Harness({ initial = {} }: { initial?: Record<string, string> }) {
  const [filters, setFilters] = useState<Record<string, string>>({ client: '', stage: '', owner: '', blocker: '', ...initial });
  return <FirmPayrollRunBoardPanel
    clients={enabledClients}
    selectedClientId={filters.client}
    selectedStage={filters.stage}
    selectedOwner={filters.owner}
    selectedBlocker={filters.blocker}
    onFilterChange={changes => setFilters(current => ({ ...current, ...changes }))}
    onOpenLink={mocks.onOpenLink}
  />;
}

function tableRows(): HTMLElement[] {
  return screen.queryAllByTestId('run-board-row');
}

beforeEach(() => {
  vi.clearAllMocks();
  mocks.runBoard.mockResolvedValue(response());
});
afterEach(cleanup);

it('renders the desktop table with firm schedule dates kept apart from statutory tax deposit status', async () => {
  render(<Harness />);
  await waitFor(() => expect(tableRows()).toHaveLength(3));
  const table = screen.getByRole('table');
  const headers = within(table).getAllByRole('columnheader').map(header => header.textContent);
  expect(headers).toEqual(expect.arrayContaining(['Client', 'Pay period', 'Stage · next owner', 'Staff contact', 'Blockers', 'Statutory tax deposits']));
  expect(within(table).getByRole('columnheader', { name: 'Firm schedule' }).getAttribute('colspan')).toBe('3');
  expect(headers).toEqual(expect.arrayContaining(['Files due', 'Approve by', 'Pay date']));
  expect(within(table).getByRole('columnheader', { name: 'Statutory tax deposits' })).toBeTruthy();

  const [overdue, ready, demo] = tableRows();
  expect(within(overdue).getByText('Alpha Reef Bakery')).toBeTruthy();
  expect(within(overdue).getByText('Awaiting files')).toBeTruthy();
  expect(within(overdue).getByText('Next: Client')).toBeTruthy();
  expect(within(overdue).getByText('Lead Staffer · Lead')).toBeTruthy();
  expect(within(overdue).getByText(/Payroll files are overdue/)).toBeTruthy();
  expect(within(overdue).getByText('2 overdue')).toBeTruthy();
  expect(within(ready).getByText('Unassigned')).toBeTruthy();
  expect(within(ready).getByText('Not tracked')).toBeTruthy();
  expect(within(ready).getByText('Set for this period')).toBeTruthy();
  expect(within(ready).getByText('Ready to commit')).toBeTruthy();
  expect(within(ready).getByText('Correction run')).toBeTruthy();
  expect(within(overdue).queryByText('Correction run')).toBeNull();
  expect(within(demo).getByText('Demo')).toBeTruthy();
  expect(within(demo).getByText('Later payday · period still open')).toBeTruthy();
});

it('renders stacked phone cards with 44px actions and labeled firm and statutory sections', async () => {
  render(<Harness />);
  const cards = await screen.findAllByTestId('run-board-card');
  expect(cards).toHaveLength(3);
  const card = cards[0];
  expect(within(card).getByRole('region', { name: 'Firm schedule' }).textContent).toContain('Files due');
  expect(within(card).getByRole('region', { name: 'Statutory tax deposits' }).textContent).toContain('2 overdue');
  const open = within(card).getByRole('button', { name: 'Open pay run' });
  const files = within(card).getByRole('button', { name: 'Pay period files' });
  expect(open.className).toContain('min-h-11');
  expect(files.className).toContain('min-h-11');
  expect(within(cards[2]).getByRole('button', { name: 'Open pay period files' }).className).toContain('min-h-11');
  expect(within(card).getByRole('button', { name: /employee update to verify/ }).className).toContain('min-h-11');
});

it('shows live-only counters with a note that demo runs are listed but not counted', async () => {
  render(<Harness />);
  const counts = await screen.findByLabelText('Payroll run counts');
  await waitFor(() => expect(within(counts).getByRole('button', { name: /2\s*Active runs/ })).toBeTruthy());
  expect(within(counts).getByRole('button', { name: /1\s*Overdue/ })).toBeTruthy();
  expect(within(counts).getByRole('button', { name: /1\s*Ready to commit/ })).toBeTruthy();
  expect(screen.getByTestId('run-board-counter-note').textContent).toBe('Counts include live clients only. 1 demo run is listed below but not counted.');
});

it('filters by stage, owner, blocker and client without reloading', async () => {
  render(<Harness />);
  await waitFor(() => expect(tableRows()).toHaveLength(3));

  fireEvent.change(screen.getByLabelText('Stage'), { target: { value: 'ready_to_commit' } });
  expect(tableRows()).toHaveLength(1);
  expect(within(tableRows()[0]).getByText('Bravo Tide Rentals')).toBeTruthy();

  fireEvent.change(screen.getByLabelText('Stage'), { target: { value: '' } });
  fireEvent.change(screen.getByLabelText('Next owner'), { target: { value: 'client' } });
  expect(tableRows()).toHaveLength(1);
  expect(within(tableRows()[0]).getByText('Alpha Reef Bakery')).toBeTruthy();

  fireEvent.change(screen.getByLabelText('Next owner'), { target: { value: '' } });
  fireEvent.change(screen.getByLabelText('Blocker'), { target: { value: 'none' } });
  expect(tableRows()).toHaveLength(2);
  fireEvent.change(screen.getByLabelText('Blocker'), { target: { value: 'unverified_lifecycle_changes' } });
  expect(tableRows()).toHaveLength(1);

  fireEvent.change(screen.getByLabelText('Blocker'), { target: { value: '' } });
  fireEvent.change(screen.getByLabelText('Client'), { target: { value: '4' } });
  expect(tableRows()).toHaveLength(1);
  expect(screen.getByRole('option', { name: 'Sample Demo Diner · Demo' })).toBeTruthy();

  fireEvent.change(screen.getByLabelText('Client'), { target: { value: '' } });
  fireEvent.click(screen.getByRole('button', { name: /Overdue$/ }));
  expect(tableRows()).toHaveLength(1);
  expect(screen.getByRole('button', { name: /Overdue$/ }).getAttribute('aria-pressed')).toBe('true');
  fireEvent.change(screen.getByLabelText('Stage'), { target: { value: 'changes_requested' } });
  expect(screen.getByText('No payroll runs match these filters.')).toBeTruthy();
  expect(mocks.runBoard).toHaveBeenCalledTimes(1);
});

it('opens direct run links and blocker links', async () => {
  render(<Harness />);
  await waitFor(() => expect(tableRows()).toHaveLength(3));
  fireEvent.click(within(tableRows()[0]).getByRole('button', { name: 'Open Alpha Reef Bakery Nov 15 – Nov 28, 2026' }));
  expect(mocks.onOpenLink).toHaveBeenLastCalledWith(baseRow, '/companies/2/pay-runs/11/work');
  fireEvent.click(within(tableRows()[2]).getByRole('button', { name: /Open Sample Demo Diner/ }));
  expect(mocks.onOpenLink).toHaveBeenLastCalledWith(demoRow, '/companies/4/payroll-submissions/2026-11-29_2026-12-12');
  fireEvent.click(within(tableRows()[0]).getByRole('button', { name: /employee update to verify/ }));
  expect(mocks.onOpenLink).toHaveBeenLastCalledWith(baseRow, '/companies/2/verifications');
  fireEvent.click(within(screen.getAllByTestId('run-board-card')[0]).getByRole('button', { name: 'Pay period files' }));
  expect(mocks.onOpenLink).toHaveBeenLastCalledWith(baseRow, '/companies/2/payroll-submissions/21');
});

it('shows a clear empty state when the board is off for every accessible client', async () => {
  mocks.runBoard.mockResolvedValue(response({ enabled: false, data: [] }));
  render(<Harness />);
  expect(await screen.findByText('The payroll run board isn’t turned on for any client you can access.')).toBeTruthy();
  expect(screen.queryByRole('table')).toBeNull();
});

it('keeps refresh feedback in reserved space so the Refresh control never moves (UI-07)', async () => {
  render(<Harness />);
  await waitFor(() => expect(tableRows()).toHaveLength(3));
  const status = screen.getByTestId('run-board-status');
  const refresh = screen.getByRole('button', { name: 'Refresh' });
  expect(status.className).toContain('min-h-5');
  expect(status.textContent).toMatch(/^Updated /);

  let resolve: (value: RunBoardResponse) => void = () => {};
  mocks.runBoard.mockReturnValue(new Promise<RunBoardResponse>(done => { resolve = done; }));
  fireEvent.click(refresh);
  expect(screen.getByTestId('run-board-status')).toBe(status);
  expect(status.textContent).toBe('Refreshing…');
  expect(screen.getByRole('button', { name: 'Refresh' })).toBe(refresh);
  expect(refresh.textContent).toBe('Refresh');
  expect((refresh as HTMLButtonElement).disabled).toBe(true);
  expect(refresh.className).toContain('min-h-11');

  resolve(response());
  await waitFor(() => expect(status.textContent).toMatch(/^Updated /));
  expect((refresh as HTMLButtonElement).disabled).toBe(false);
  // Filter changes keep the same control nodes in place.
  const stage = screen.getByLabelText('Stage');
  fireEvent.change(stage, { target: { value: 'draft' } });
  expect(screen.getByLabelText('Stage')).toBe(stage);
  expect(screen.getByRole('button', { name: 'Refresh' })).toBe(refresh);
});

it('keeps the header row and Client column pinned with opaque backgrounds on the wide table (UI-03)', async () => {
  render(<Harness />);
  await waitFor(() => expect(tableRows()).toHaveLength(3));
  const table = screen.getByRole('table');
  const head = table.querySelector('thead')!;
  expect(head.className).toEqual(expect.stringContaining('sticky top-0'));
  expect(head.className).toContain('bg-neutral-50');
  const clientHeader = within(table).getByRole('columnheader', { name: 'Client' });
  expect(clientHeader.className).toEqual(expect.stringContaining('sticky left-0'));
  const [overdue, ready] = tableRows();
  const overdueCell = overdue.querySelector('td')!;
  const readyCell = ready.querySelector('td')!;
  expect(overdueCell.className).toEqual(expect.stringContaining('sticky left-0'));
  expect(overdueCell.className.split(' ')).toContain('bg-danger-50');
  expect(readyCell.className.split(' ')).toContain('bg-white');
  // No translucent backgrounds on rows or cells, so scrolled text never shows through.
  table.querySelectorAll('thead, tr, th, td').forEach(cell => expect(cell.className).not.toMatch(/bg-[a-z]+-\d+\/\d+/));
  expect(table.parentElement!.className).toContain('overflow-auto');
});

it('lists every enabled client alphabetically in the Client filter, including clients with no open runs', async () => {
  render(<Harness />);
  await waitFor(() => expect(tableRows()).toHaveLength(3));
  const options = within(screen.getByLabelText('Client')).getAllByRole('option').map(option => option.textContent);
  expect(options).toEqual(['All clients', 'Alpha Reef Bakery', 'Bravo Tide Rentals', 'Coral No Runs Yet', 'Sample Demo Diner · Demo']);
  fireEvent.change(screen.getByLabelText('Client'), { target: { value: '5' } });
  expect((screen.getByLabelText('Client') as HTMLSelectElement).value).toBe('5');
  expect(screen.getByText('No payroll runs match these filters.')).toBeTruthy();
});

it('renders, filters, and deep-links overdue agency notice blockers', async () => {
  const noticeRow: RunBoardRow = {
    ...readyRow,
    blockers: [
      {
        kind: 'overdue_agency_notices',
        label: '2 overdue agency notices',
        severity: 'danger',
        overdue: false,
        count: 2,
        link: '/app/agency-notices?status=overdue&company_id=3',
      },
    ],
  };
  mocks.runBoard.mockResolvedValue(response({ data: [baseRow, noticeRow, demoRow] }));
  render(<Harness />);
  await waitFor(() => expect(tableRows()).toHaveLength(3));

  expect(screen.getByRole('option', { name: 'Overdue agency notice' })).toBeTruthy();
  fireEvent.change(screen.getByLabelText('Blocker'), { target: { value: 'overdue_agency_notices' } });
  expect(tableRows()).toHaveLength(1);
  expect(within(tableRows()[0]).getByText('Bravo Tide Rentals')).toBeTruthy();

  const linkButton = within(tableRows()[0]).getByRole('button', { name: '2 overdue agency notices' });
  fireEvent.click(linkButton);
  expect(mocks.onOpenLink).toHaveBeenLastCalledWith(noticeRow, '/app/agency-notices?status=overdue&company_id=3');

  const cardButton = within(screen.getAllByTestId('run-board-card')[0]).getByRole('button', { name: '2 overdue agency notices' });
  expect(cardButton.className).toContain('min-h-11');
});

const committedRow: RunBoardRow = {
  ...baseRow,
  key: 'pay_period:41',
  company_id: 7,
  company_name: 'Coral Lantern Cafe',
  source: 'committed',
  pay_period_id: 41,
  pay_period_status: 'committed',
  submission_period_id: null,
  submission_status: null,
  files_due_on: null,
  approval_due_on: null,
  pay_date: '2026-12-04',
  stage: 'payroll_checks_pending',
  next_owner: 'cornerstone',
  blockers: [{ kind: 'overdue_fulfillment_step', label: '2 overdue fulfillment steps', severity: 'danger', overdue: true, count: 2, due_on: '2026-12-04' }],
  overdue: true,
  tax_deposits: { active: false },
  links: { primary: '/companies/7/pay-runs/41/checks', pay_period: '/companies/7/pay-runs/41/work', submission_period: null },
  fulfillment: {
    progress: { done: 3, applicable: 5, label: '3 of 5', complete: false, open_step_count: 2, open_item_count: 0 },
    active_step: { id: 3, step_key: 'prep_payroll_checks', label: 'Prepare payroll checks', status: 'not_started', due_on: '2026-12-04', calendar_warning: null, assigned_to: { id: 3, name: 'Sample Preparer' } },
    earliest_due_on: '2026-12-04',
  },
};

function committedResponse(): RunBoardResponse {
  return response({
    data: [baseRow, committedRow],
    summary: { ...response().summary, total_active_runs: 3, fulfillment_count: 1, fulfillment_overdue_count: 1 },
  });
}

it('shows committed runs with combined progress, the active step owner and overdue step blockers', async () => {
  mocks.runBoard.mockResolvedValue(committedResponse());
  render(<Harness />);

  const row = (await screen.findAllByTestId('run-board-row')).find(element => within(element).queryByText('Coral Lantern Cafe'))!;
  expect(within(row).getByTestId('run-board-progress').textContent).toBe('3 of 5');
  expect(within(row).getByText('Payroll checks')).toBeTruthy();
  expect(within(row).getByText('Sample Preparer · Step owner')).toBeTruthy();
  expect(within(row).getByText(/Now: Prepare payroll checks/)).toBeTruthy();
  expect(within(row).getByText(/2 overdue fulfillment steps/)).toBeTruthy();
  expect(within(row).getByText('Committed run')).toBeTruthy();
  expect(within(screen.getByLabelText('Payroll run counts')).getByRole('button', { name: /1\s*In fulfillment/ })).toBeTruthy();

  fireEvent.click(within(screen.getByLabelText('Payroll run counts')).getByRole('button', { name: /In fulfillment/ }));
  await waitFor(() => expect(tableRows()).toHaveLength(1));
  expect(within(tableRows()[0]).getByText('Coral Lantern Cafe')).toBeTruthy();
});

it('opens the fulfillment drawer inline, refreshes the board after a change, and keeps the sticky table (UI-03)', async () => {
  mocks.runBoard.mockResolvedValue(committedResponse());
  fulfillment.get.mockResolvedValue(fulfillmentView());
  fulfillment.update.mockResolvedValue(fulfillmentView());
  render(<MemoryRouter><Harness /></MemoryRouter>);

  const table = await screen.findByRole('table');
  expect(table.querySelector('thead')!.className).toEqual(expect.stringContaining('sticky top-0'));
  const row = (await screen.findAllByTestId('run-board-row')).find(element => within(element).queryByText('Coral Lantern Cafe'))!;
  const steps = within(row).getByRole('button', { name: 'Fulfillment for Coral Lantern Cafe Nov 15 – Nov 28, 2026' });
  expect(steps.className).toContain('min-h-11');
  fireEvent.click(steps);

  const drawer = await screen.findByTestId('fulfillment-drawer');
  expect(within(drawer).getByText(/Fulfillment · Nov 15 – Nov 28, 2026/)).toBeTruthy();
  await waitFor(() => expect(fulfillment.get).toHaveBeenCalledWith(7, 41));
  expect((await within(drawer).findByTestId('fulfillment-progress')).textContent).toBe('3 of 5');

  const deliver = within(drawer).getByTestId('fulfillment-step-deliver_payroll_checks');
  fireEvent.click(within(deliver).getByRole('button', { name: 'Block' }));
  fireEvent.change(within(deliver).getByLabelText('Why is this step blocked?'), { target: { value: 'Courier delayed' } });
  fireEvent.click(within(deliver).getByRole('button', { name: 'Save blocker' }));
  await waitFor(() => expect(mocks.runBoard).toHaveBeenCalledTimes(2));

  fireEvent.click(within(drawer).getByRole('button', { name: 'Open Guam Form 500' }));
  expect(mocks.onOpenLink).toHaveBeenCalledWith(committedRow, '/pay-periods/41/form-500');
  await waitFor(() => expect(screen.queryByTestId('fulfillment-drawer')).toBeNull());
});

it('gives committed phone cards a full-width fulfillment action and no pay period files link', async () => {
  mocks.runBoard.mockResolvedValue(committedResponse());
  render(<Harness />);

  const card = (await screen.findAllByTestId('run-board-card')).find(element => within(element).queryByText('Coral Lantern Cafe'))!;
  const action = within(card).getByRole('button', { name: /Fulfillment steps/ });
  expect(action.className).toContain('min-h-11');
  expect(action.className).toContain('w-full');
  expect(within(card).queryByRole('button', { name: 'Pay period files' })).toBeNull();
  expect(within(card).getByTestId('run-board-progress').textContent).toBe('3 of 5');
});
