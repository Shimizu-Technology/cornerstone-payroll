// @vitest-environment jsdom

import { MemoryRouter } from 'react-router';
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { EmployeeChangeRequest } from '@/services/api';
import { AdminEmployeeChangeRequestsPage } from './AdminEmployeeChangeRequestsPage';

const apiMocks = vi.hoisted(() => ({ list: vi.fn(), get: vi.fn(), approve: vi.fn(), reject: vi.fn() }));

const filesMocks = vi.hoisted(() => ({ list: vi.fn() }));
vi.mock('@/services/payrollSubmissions', () => ({ adminPayrollSubmissionsApi: filesMocks }));
vi.mock('@/services/api', () => ({
  adminEmployeeChangeRequestsApi: apiMocks,
}));

const request = (id: number, employeeName: string, reviewNotes: string, status: EmployeeChangeRequest['status'] = 'pending'): EmployeeChangeRequest => ({
  id,
  status,
  request_kind: 'update',
  employee_id: id,
  employee_name: employeeName,
  requested_by_id: 9,
  requested_by_name: 'Client Manager',
  review_notes: reviewNotes,
  created_at: '2026-09-27T10:00:00Z',
});

beforeEach(() => { filesMocks.list.mockResolvedValue({ data: [] }); });
afterEach(cleanup);

it('keeps the newest selected request when detail responses finish out of order', async () => {
  vi.clearAllMocks();
  const alice = request(1, 'Alice Reyes', 'Alice notes');
  const bob = request(2, 'Bob Santos', 'Bob notes');
  let resolveBob!: (value: { data: EmployeeChangeRequest }) => void;
  let resolveAliceAgain!: (value: { data: EmployeeChangeRequest }) => void;
  apiMocks.list.mockResolvedValue({ data: [alice, bob] });
  apiMocks.get.mockResolvedValueOnce({ data: alice })
    .mockImplementationOnce(() => new Promise((resolve) => { resolveBob = resolve; }))
    .mockImplementationOnce(() => new Promise((resolve) => { resolveAliceAgain = resolve; }));

  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  await screen.findByText('Request #1');
  fireEvent.click(screen.getByRole('button', { name: /Bob Santos/ }));
  fireEvent.click(screen.getByRole('button', { name: /Alice Reyes/ }));
  await act(async () => { resolveAliceAgain({ data: alice }); });
  expect(screen.getByText('Request #1')).toBeTruthy();
  expect((screen.getByRole('textbox') as HTMLTextAreaElement).value).toBe('Alice notes');
  await act(async () => { resolveBob({ data: bob }); });
  expect(screen.getByText('Request #1')).toBeTruthy();
  expect((screen.getByRole('textbox') as HTMLTextAreaElement).value).toBe('Alice notes');
});

it('ignores the previous filter response after the status changes', async () => {
  vi.clearAllMocks();
  const approved = request(3, 'Cara Chen', 'Approved notes', 'approved');
  let resolvePending!: (value: { data: EmployeeChangeRequest[] }) => void;
  apiMocks.list.mockImplementationOnce(() => new Promise((resolve) => { resolvePending = resolve; }))
    .mockResolvedValueOnce({ data: [approved] });
  apiMocks.get.mockResolvedValue({ data: approved });

  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  await waitFor(() => expect(apiMocks.list).toHaveBeenCalledWith({ status: 'pending' }));
  fireEvent.change(screen.getByRole('combobox'), { target: { value: 'approved' } });
  await waitFor(() => expect(apiMocks.list).toHaveBeenCalledTimes(2));
  expect(apiMocks.list.mock.calls.map(([params]) => params?.status)).toEqual(['pending', 'approved']);
  await screen.findByText('Request #3');
  await act(async () => { resolvePending({ data: [request(1, 'Alice Reyes', 'Pending notes')] }); });

  expect(screen.getByRole('button', { name: /Cara Chen/ })).toBeTruthy();
  expect(screen.queryByRole('button', { name: /Alice Reyes/ })).toBeNull();
});

it('refreshes the current filter when approval finishes after a filter change', async () => {
  vi.clearAllMocks();
  const pending = request(1, 'Alice Reyes', 'Pending notes');
  const approved = request(3, 'Cara Chen', 'Approved notes', 'approved');
  let resolveApproval!: () => void;
  apiMocks.list.mockImplementation(({ status }: { status: string }) => Promise.resolve({ data: status === 'pending' ? [pending] : [approved] }));
  apiMocks.get.mockImplementation((id: number) => Promise.resolve({ data: id === pending.id ? pending : approved }));
  apiMocks.approve.mockImplementationOnce(() => new Promise<void>((resolve) => { resolveApproval = resolve; }));

  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  await screen.findByText('Request #1');
  fireEvent.click(screen.getByRole('button', { name: 'Approve' }));
  await waitFor(() => expect(apiMocks.approve).toHaveBeenCalledOnce());
  fireEvent.change(screen.getByRole('combobox'), { target: { value: 'approved' } });
  await screen.findByText('Request #3');

  await act(async () => { resolveApproval(); });
  await waitFor(() => expect(apiMocks.list).toHaveBeenCalledTimes(3));
  expect(apiMocks.list.mock.calls.map(([params]) => params?.status)).toEqual(['pending', 'approved', 'approved']);
  expect(screen.getByText('Request #3')).toBeTruthy();
  expect(screen.queryByRole('button', { name: /Alice Reyes/ })).toBeNull();
});

it('consumes the inbox deep link once so a new status filter selects its own request', async () => {
  vi.clearAllMocks();
  const pending = request(1, 'Alice Reyes', 'Pending notes');
  const approved = request(3, 'Cara Chen', 'Approved notes', 'approved');
  apiMocks.list.mockImplementation(({ status }: { status: string }) => Promise.resolve({ data: status === 'pending' ? [pending] : [approved] }));
  apiMocks.get.mockImplementation((id: number) => Promise.resolve({ data: id === 1 ? pending : approved }));
  render(<MemoryRouter initialEntries={['/companies/1/client-change-requests?request_id=1']}><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  await screen.findByText('Request #1');
  fireEvent.change(screen.getByRole('combobox'), { target: { value: 'approved' } });
  await screen.findByText('Request #3');
  expect(apiMocks.get.mock.calls.map(([id]) => id)).toEqual([1, 3]);
  expect(screen.queryByText('Request #1')).toBeNull();
});

it.each(['approved', 'rejected', 'cancelled'] as const)('shows a handled %s deep link in its initial all-status list', async status => {
  vi.clearAllMocks();
  const handled = {
    ...request(8, 'Handled employee', 'Handled notes', status),
    profile_address: true,
    original_values: { address_line1: '100 Example Lane' },
    proposed_changes: { address_line1: '200 Example Lane' },
  };
  apiMocks.list.mockImplementation(({ status: filter }: { status?: string }) => Promise.resolve({ data: filter === 'pending' ? [] : [handled] }));
  apiMocks.get.mockResolvedValue({ data: handled });
  render(<MemoryRouter initialEntries={['/companies/1/client-change-requests?request_id=8']}><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  await screen.findByText('Request #8');
  expect((screen.getByRole('combobox') as HTMLSelectElement).value).toBe('');
  expect(screen.getByRole('button', { name: /Handled employee/ })).toBeTruthy();
  expect(screen.queryByText('No requests found.')).toBeNull();
  expect(apiMocks.list).toHaveBeenCalledWith({ status: undefined });
  expect(screen.getByRole('columnheader', { name: 'Before' })).toBeTruthy();
  expect(screen.getByRole('columnheader', { name: status === 'approved' ? 'After' : 'Requested' })).toBeTruthy();
});

it('labels address requests and prevents review when the server says it is the reviewer’s own record', async () => {
  vi.clearAllMocks();
  const ownAddress = { ...request(8, 'Example Worker', ''), profile_address: true, can_review: false };
  apiMocks.list.mockResolvedValue({ data: [ownAddress] });
  apiMocks.get.mockResolvedValue({ data: ownAddress });

  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  await screen.findByText('Request #8');
  expect(screen.getByRole('button', { name: /Example Worker.*Address change/ })).toBeTruthy();
  const approve = screen.getByRole<HTMLButtonElement>('button', { name: 'Approve' });
  expect(approve.disabled).toBe(true);
  expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Decline' }).disabled).toBe(true);
  fireEvent.click(approve);
  expect(apiMocks.approve).not.toHaveBeenCalled();
});

it.each([
  [true, "Note to the employee (they'll see this)"],
  [false, 'Review note'],
])('labels the optional staff note when employee visibility is %s', async (visible, label) => {
  vi.clearAllMocks();
  const address = { ...request(8, 'Example Worker', ''), profile_address: true, can_review: true, note_visible_to_employee: visible };
  apiMocks.list.mockResolvedValue({ data: [address] });
  apiMocks.get.mockResolvedValue({ data: address });
  apiMocks.approve.mockResolvedValue({ data: { ...address, status: 'approved' } });

  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  const note = await screen.findByRole<HTMLTextAreaElement>('textbox', { name: label });
  expect(note.required).toBe(false);
  fireEvent.click(screen.getByRole('button', { name: 'Approve' }));
  await waitFor(() => expect(apiMocks.approve).toHaveBeenCalledWith(address.id, '', undefined));
});

it('shows Declining… on Decline and Approving… on Approve while each request is in flight', async () => {
  vi.clearAllMocks();
  const pending = request(9, 'Maya Cruz', '');
  let resolveReject!: () => void;
  let resolveApprove!: () => void;
  apiMocks.list.mockResolvedValue({ data: [pending] });
  apiMocks.get.mockResolvedValue({ data: pending });
  apiMocks.reject.mockImplementationOnce(() => new Promise<void>((resolve) => { resolveReject = resolve; }));
  apiMocks.approve.mockImplementationOnce(() => new Promise<void>((resolve) => { resolveApprove = resolve; }));

  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  await screen.findByText('Request #9');

  fireEvent.click(screen.getByRole('button', { name: 'Decline' }));
  await waitFor(() => expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Declining…' }).disabled).toBe(true));
  expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Approve' }).disabled).toBe(true);
  await act(async () => { resolveReject(); });
  await waitFor(() => expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Decline' }).disabled).toBe(false));

  fireEvent.click(screen.getByRole('button', { name: 'Approve' }));
  await waitFor(() => expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Approving…' }).disabled).toBe(true));
  expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Decline' }).disabled).toBe(true);
  await act(async () => { resolveApprove(); });
  await waitFor(() => expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Approve' }).disabled).toBe(false));
});

it('shows a client leaving with its last day, the warnings, and when it can be finished', async () => {
  vi.clearAllMocks();
  const leaving: EmployeeChangeRequest = {
    ...request(5, 'Mia Cruz', ''), request_kind: 'termination', people_request_kind: 'termination',
    requested_by_name: 'Emma Harbor', requested_effective_on: '2027-01-05', finish_on: '2027-01-05',
    request_notes: 'Moving off island', proposed_changes: { last_day: '2027-01-05', reason_category: 'voluntary' },
    approval_warnings: [{ code: 'approved_covers_part', key: 'approved_covers_part:payroll-7:2027-01-05', message: 'The Dec 29, 2026 – Jan 11, 2027 payroll is approved and covers Mia Cruz\'s last day.' }],
  };
  apiMocks.list.mockResolvedValue({ data: [leaving] });
  apiMocks.get.mockResolvedValue({ data: leaving });

  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  expect(await screen.findByText('Last day on payroll: Jan 5, 2027 · Why: Quit')).toBeTruthy();
  expect(screen.getByText(/Asked by Emma Harbor/)).toBeTruthy();
  expect(screen.getByText('Their note: Moving off island')).toBeTruthy();
  expect(screen.getByText('You can finish this on Jan 5, 2027. It stays in your Inbox until then.')).toBeTruthy();
  expect(screen.getByText('Before you approve')).toBeTruthy();
  expect(screen.getByText(/payroll is approved and covers Mia Cruz's last day/)).toBeTruthy();
  expect(screen.getAllByText('Someone left').length).toBeGreaterThan(0);
  expect((screen.getByRole('button', { name: 'Approve' }) as HTMLButtonElement).disabled).toBe(true);
});

const raiseRequest = (overrides: Partial<EmployeeChangeRequest> = {}): EmployeeChangeRequest => ({
  ...request(6, 'Rowan Fixture', ''), people_request_kind: 'raise', can_review: true,
  requested_by_name: 'Wren Example', requested_effective_on: '2026-12-15', proposed_compensation_effective_on: '2026-12-15',
  proposed_changes: { pay_rate: 18 }, original_values: { pay_rate: 15 },
  approval_warnings: [], approval_warnings_for: '2026-12-15', ...overrides,
});
const midPeriod = { code: 'mid_period', key: 'mid_period:payroll-7:2026-12-28:2026-12-20', message: 'The raise starts partway through the Dec 15–28, 2026 payroll, on Dec 20, 2026.' };

it('checks the warnings again for a new Raise starts date before Approve, and sends the ones shown', async () => {
  vi.clearAllMocks();
  const raise = raiseRequest();
  let resolveTyped!: (value: { data: EmployeeChangeRequest }) => void;
  apiMocks.list.mockResolvedValue({ data: [raise] });
  apiMocks.get.mockImplementation((_id: number, effectiveOn?: string) => effectiveOn
    ? new Promise((resolve) => { resolveTyped = resolve; })
    : Promise.resolve({ data: raise }));
  apiMocks.approve.mockResolvedValue({ data: { ...raise, status: 'approved', message: "Rowan Fixture's raise is saved." } });

  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  const date = await screen.findByLabelText(/Raise starts/);
  expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Approve' }).disabled).toBe(false);

  fireEvent.change(date, { target: { value: '2026-12-20' } });
  expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Approve' }).disabled).toBe(true);
  expect(screen.getByRole('status').textContent).toBe('Checking what starting on Dec 20, 2026 changes…');
  await waitFor(() => expect(apiMocks.get).toHaveBeenCalledWith(raise.id, '2026-12-20'));
  await act(async () => { resolveTyped({ data: raiseRequest({ approval_warnings: [midPeriod], approval_warnings_for: '2026-12-20' }) }); });

  expect(screen.getByText(midPeriod.message)).toBeTruthy();
  const approve = screen.getByRole<HTMLButtonElement>('button', { name: 'Approve' });
  expect(approve.disabled).toBe(false);
  fireEvent.click(approve);
  await waitFor(() => expect(apiMocks.approve).toHaveBeenCalledWith(raise.id, '', '2026-12-20', [midPeriod.key]));
});

it('says so and offers Try again when a new Raise starts date could not be checked', async () => {
  vi.clearAllMocks();
  const raise = raiseRequest();
  let attempts = 0;
  apiMocks.list.mockResolvedValue({ data: [raise] });
  apiMocks.get.mockImplementation((_id: number, effectiveOn?: string) => {
    if (!effectiveOn) return Promise.resolve({ data: raise });
    attempts += 1;
    return attempts === 1 ? Promise.reject(new Error('Service unavailable'))
      : Promise.resolve({ data: raiseRequest({ approval_warnings: [midPeriod], approval_warnings_for: effectiveOn }) });
  });

  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  fireEvent.change(await screen.findByLabelText(/Raise starts/), { target: { value: '2026-12-20' } });
  expect(await screen.findByText("We couldn't check what starting on Dec 20, 2026 changes, so you can't approve yet.")).toBeTruthy();
  expect(screen.queryByText(/Checking what starting on/)).toBeNull();
  expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Approve' }).disabled).toBe(true);

  fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
  expect(await screen.findByText(midPeriod.message)).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Try again' })).toBeNull();
  expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Approve' }).disabled).toBe(false);
});

it('drops a late answer about one request once staff opened another', async () => {
  vi.clearAllMocks();
  const raise = raiseRequest();
  const leaving: EmployeeChangeRequest = { ...raiseRequest(), id: 61, employee_name: 'Sol Sample', request_kind: 'termination', people_request_kind: 'termination',
    proposed_compensation_effective_on: null, requested_effective_on: '2026-12-18', approval_warnings_for: '2026-12-18',
    proposed_changes: { last_day: '2026-12-18' } };
  let resolveTyped!: (value: { data: EmployeeChangeRequest }) => void;
  apiMocks.list.mockResolvedValue({ data: [raise, leaving] });
  apiMocks.get.mockImplementation((id: number, effectiveOn?: string) => {
    if (id === 61) return Promise.resolve({ data: leaving });
    return effectiveOn ? new Promise((resolve) => { resolveTyped = resolve; }) : Promise.resolve({ data: raise });
  });

  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  fireEvent.change(await screen.findByLabelText(/Raise starts/), { target: { value: '2026-12-20' } });
  await waitFor(() => expect(apiMocks.get).toHaveBeenCalledWith(raise.id, '2026-12-20'));
  fireEvent.click(screen.getAllByText('Sol Sample')[0]);
  await screen.findByText('Request #61');
  await act(async () => { resolveTyped({ data: raiseRequest({ approval_warnings: [midPeriod], approval_warnings_for: '2026-12-20' }) }); });

  expect(screen.queryByText(midPeriod.message)).toBeNull();
  expect(screen.queryByText(/Checking what starting on/)).toBeNull();
  expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Approve' }).disabled).toBe(false);
});

it('shows what changed when the server says a warning appeared that staff did not see', async () => {
  vi.clearAllMocks();
  const leaving = { ...raiseRequest(), request_kind: 'termination' as const, people_request_kind: 'termination' as const,
    proposed_compensation_effective_on: null, requested_effective_on: '2026-12-18', approval_warnings_for: '2026-12-18',
    proposed_changes: { last_day: '2026-12-18' } };
  apiMocks.list.mockResolvedValue({ data: [leaving] });
  apiMocks.get.mockResolvedValue({ data: leaving });
  const recalc = { code: 'calculated_needs_recalc', key: 'calculated_needs_recalc:payroll-7:2026-12-18', message: 'The Dec 15–28, 2026 payroll is calculated.' };
  apiMocks.approve.mockRejectedValue(Object.assign(new Error('Nothing was changed. Something changed since you opened this request. Read what to check below, then approve again.'), {
    status: 409, data: { code: 'warnings_changed', approval_warnings: [recalc], approval_warnings_for: '2026-12-18' },
  }));

  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  fireEvent.click(await screen.findByRole('button', { name: 'Approve' }));
  await waitFor(() => expect(apiMocks.approve).toHaveBeenCalledWith(leaving.id, '', undefined, []));
  expect(await screen.findByText(recalc.message)).toBeTruthy();
  expect(screen.getByText(/Something changed since you opened this request/)).toBeTruthy();
  expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Approve' }).disabled).toBe(false);
});

it('shows current job rates after a stale approval and sends the newly reviewed list', async () => {
  vi.clearAllMocks();
  const plan = {
    revision: 'original-plan', main: { label: 'Hourly rate', from_cents: 1500, to_cents: 1800 },
    jobs: [{ id: 14, label: 'Joint', from_cents: 1500, moves: true, selectable: true }],
  };
  const raise = raiseRequest({ raise_plan: plan });
  apiMocks.list.mockResolvedValue({ data: [raise] });
  apiMocks.get.mockResolvedValue({ data: raise });
  apiMocks.approve.mockRejectedValueOnce(Object.assign(new Error('The job rates changed. Check the list and approve again.'), {
    data: { code: 'raise_plan_changed', approval_warnings: [], approval_warnings_for: '2026-12-15',
      raise_plan: { ...plan, revision: 'current-plan', jobs: [{ ...plan.jobs[0], from_cents: 1600, moves: false }] } },
  })).mockResolvedValueOnce({ data: { ...raise, status: 'approved' } });

  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  expect(await screen.findByRole<HTMLInputElement>('checkbox', { name: 'Joint $15.00 → $18.00' })).toHaveProperty('checked', true);
  fireEvent.click(screen.getByRole('button', { name: 'Approve' }));
  expect(await screen.findByRole<HTMLInputElement>('checkbox', { name: 'Stays the same: Joint $16.00' })).toHaveProperty('checked', false);
  expect(screen.getByText(/The job rates changed/)).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Approve' }));
  await waitFor(() => expect(apiMocks.approve).toHaveBeenLastCalledWith(raise.id, '', '2026-12-15', [], { revision: 'current-plan', jobIds: [] }));
});

const jointJob = { id: 14, label: 'Joint', from_cents: 1500, moves: true, selectable: true };
const vacationJob = { ...jointJob, id: 15, label: 'Vacation' };
function raiseWithJobs(date: string, jobs: (typeof jointJob)[]) {
  return raiseRequest({ proposed_compensation_effective_on: date, approval_warnings_for: date, raise_plan: {
    revision: date, main: { label: 'Hourly rate', from_cents: 1500, to_cents: 1800 }, jobs,
  } });
}

it('uses the new date’s default for a job staff left alone', async () => {
  const raise = raiseWithJobs('2026-12-18', [{ ...jointJob, from_cents: 1400, moves: false }]);
  apiMocks.list.mockResolvedValue({ data: [raise] });
  apiMocks.get.mockImplementation((_id: number, date?: string) =>
    Promise.resolve({ data: date ? raiseWithJobs(date, [jointJob]) : raise }));
  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  expect((await screen.findByRole<HTMLInputElement>('checkbox', { name: 'Stays the same: Joint $14.00' })).checked).toBe(false);
  fireEvent.change(screen.getByLabelText(/Raise starts/), { target: { value: '2026-12-28' } });
  expect((await screen.findByRole<HTMLInputElement>('checkbox', { name: 'Joint $15.00 → $18.00' })).checked).toBe(true);
});

it('remembers an unticked job while the job cannot be chosen', async () => {
  const raise = raiseWithJobs('2026-12-15', [jointJob]);
  apiMocks.list.mockResolvedValue({ data: [raise] });
  apiMocks.get.mockImplementation((_id: number, date?: string) => Promise.resolve({
    data: date === '2026-12-20' ? raiseWithJobs(date, [{ ...jointJob, selectable: false, moves: false }]) : raise,
  }));
  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  fireEvent.click(await screen.findByRole('checkbox', { name: 'Joint $15.00 → $18.00' }));
  fireEvent.change(screen.getByLabelText(/Raise starts/), { target: { value: '2026-12-20' } });
  await waitFor(() => expect(screen.getByRole<HTMLInputElement>('checkbox')).toHaveProperty('disabled', true));
  fireEvent.change(screen.getByLabelText(/Raise starts/), { target: { value: '2026-12-15' } });
  const choice = await screen.findByRole<HTMLInputElement>('checkbox', { name: 'Stays the same: Joint $15.00' });
  expect(choice.disabled).toBe(false);
  expect(choice.checked).toBe(false);
});

it('keeps a staff choice but uses a fresh default for an untouched job on the stale list', async () => {
  const raise = raiseWithJobs('2026-12-15', [jointJob, { ...vacationJob, moves: false }]);
  const refreshed = raiseWithJobs('2026-12-15', [jointJob, vacationJob]);
  apiMocks.list.mockResolvedValue({ data: [raise] });
  apiMocks.get.mockResolvedValue({ data: raise });
  apiMocks.approve.mockRejectedValueOnce(Object.assign(new Error('The job rates changed.'), {
    data: { code: 'raise_plan_changed', approval_warnings: [], approval_warnings_for: '2026-12-15', raise_plan: refreshed.raise_plan },
  }));
  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  fireEvent.click(await screen.findByRole('checkbox', { name: 'Joint $15.00 → $18.00' }));
  fireEvent.click(screen.getByRole('button', { name: 'Approve' }));
  expect((await screen.findByRole<HTMLInputElement>('checkbox', { name: 'Vacation $15.00 → $18.00' })).checked).toBe(true);
  expect(screen.getByRole<HTMLInputElement>('checkbox', { name: 'Stays the same: Joint $15.00' }).checked).toBe(false);
});

it('keeps the exclusion notice across dates until the job can be chosen again', async () => {
  vi.clearAllMocks();
  const job = { id: 14, label: 'Joint', from_cents: 1500, moves: true, selectable: true };
  const plan = { revision: 'original', main: { label: 'Hourly rate', from_cents: 1500, to_cents: 1800 }, jobs: [job] };
  const raise = raiseRequest({ raise_plan: plan });
  apiMocks.list.mockResolvedValue({ data: [raise] });
  apiMocks.get.mockImplementation((_id: number, date?: string) => Promise.resolve({
    data: date && date !== '2026-12-15' ? raiseRequest({ approval_warnings_for: date, raise_plan: date === '2026-12-22' ? undefined : {
      ...plan, revision: date, jobs: date === '2026-12-20' ? [{ ...job, moves: false, selectable: false }] : [],
    } }) : raise,
  }));
  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  expect((await screen.findByRole<HTMLInputElement>('checkbox', { name: 'Joint $15.00 → $18.00' })).checked).toBe(true);
  fireEvent.change(screen.getByLabelText(/Raise starts/), { target: { value: '2026-12-20' } });
  expect(await screen.findByText('You can no longer include Joint for this start date.')).toBeTruthy();
  expect(screen.getByRole<HTMLInputElement>('checkbox', { name: 'Stays the same: Joint $15.00' }).disabled).toBe(true);
  for (const date of ['2026-12-21', '2026-12-22']) {
    fireEvent.change(screen.getByLabelText(/Raise starts/), { target: { value: date } });
    expect(await screen.findByText('You can no longer include Joint for this start date.')).toBeTruthy();
    expect(screen.queryByRole('checkbox')).toBeNull();
  }
  fireEvent.change(screen.getByLabelText(/Raise starts/), { target: { value: '2026-12-15' } });
  expect((await screen.findByRole<HTMLInputElement>('checkbox', { name: 'Joint $15.00 → $18.00' })).checked).toBe(true);
  expect(screen.queryByText(/You can no longer include Joint/)).toBeNull();
});

it('keeps the request, its date and the list as they are while an approval is being saved', async () => {
  vi.clearAllMocks();
  const raise = raiseRequest();
  const other: EmployeeChangeRequest = { ...raiseRequest(), id: 61, employee_name: 'Sol Sample' };
  let rejectApprove!: (reason: unknown) => void;
  apiMocks.list.mockResolvedValue({ data: [raise, other] });
  apiMocks.get.mockImplementation((id: number) => Promise.resolve({ data: id === 61 ? other : raise }));
  apiMocks.approve.mockImplementationOnce(() => new Promise((_resolve, reject) => { rejectApprove = reject; }));

  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  fireEvent.click(await screen.findByRole('button', { name: 'Approve' }));
  await waitFor(() => expect(apiMocks.approve).toHaveBeenCalled());
  expect(screen.getByLabelText<HTMLInputElement>(/Raise starts/).disabled).toBe(true);
  screen.getAllByText('Sol Sample').forEach((row) => fireEvent.click(row));
  expect(apiMocks.get).not.toHaveBeenCalledWith(61);

  await act(async () => { rejectApprove(Object.assign(new Error('Nothing was changed.'), {
    status: 409, data: { code: 'warnings_changed', approval_warnings: [midPeriod], approval_warnings_for: '2026-12-15' },
  })); });
  expect(await screen.findByText(midPeriod.message)).toBeTruthy();
  expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Approve' }).disabled).toBe(false);
  expect(screen.getByLabelText<HTMLInputElement>(/Raise starts/).disabled).toBe(false);
});

it('shows the date an approved raise really started, and the date asked for', async () => {
  vi.clearAllMocks();
  const approved = raiseRequest({ status: 'approved', requested_effective_on: '2026-12-18', applied_effective_on: '2026-12-29',
    reviewed_by_name: 'Ari Example', reviewed_at: '2026-12-28T03:00:00Z', approval_warnings: [] });
  apiMocks.list.mockResolvedValue({ data: [approved] });
  apiMocks.get.mockResolvedValue({ data: approved });

  render(<MemoryRouter><AdminEmployeeChangeRequestsPage /></MemoryRouter>);
  expect(await screen.findByText('Raise started Dec 29, 2026 (asked for Dec 18, 2026)')).toBeTruthy();
});
