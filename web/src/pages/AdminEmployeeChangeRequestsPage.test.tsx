// @vitest-environment jsdom

import { MemoryRouter } from 'react-router';
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import type { EmployeeChangeRequest } from '@/services/api';
import { AdminEmployeeChangeRequestsPage } from './AdminEmployeeChangeRequestsPage';

const apiMocks = vi.hoisted(() => ({ list: vi.fn(), get: vi.fn(), approve: vi.fn(), reject: vi.fn() }));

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
  expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Reject' }).disabled).toBe(true);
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

it('shows Rejecting… on Reject and Approving… on Approve while each request is in flight', async () => {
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

  fireEvent.click(screen.getByRole('button', { name: 'Reject' }));
  await waitFor(() => expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Rejecting…' }).disabled).toBe(true));
  expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Approve' }).disabled).toBe(true);
  await act(async () => { resolveReject(); });
  await waitFor(() => expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Reject' }).disabled).toBe(false));

  fireEvent.click(screen.getByRole('button', { name: 'Approve' }));
  await waitFor(() => expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Approving…' }).disabled).toBe(true));
  expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Reject' }).disabled).toBe(true);
  await act(async () => { resolveApprove(); });
  await waitFor(() => expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Approve' }).disabled).toBe(false));
});

it('shows a client leaving with its last day, the warnings, and when it can be finished', async () => {
  vi.clearAllMocks();
  const leaving: EmployeeChangeRequest = {
    ...request(5, 'Mia Cruz', ''), request_kind: 'termination', people_request_kind: 'termination',
    requested_by_name: 'Emma Harbor', requested_effective_on: '2027-01-05', finish_on: '2027-01-05',
    request_notes: 'Moving off island', proposed_changes: { last_day: '2027-01-05', reason_category: 'voluntary' },
    approval_warnings: [{ code: 'approved_covers_part', message: 'The Dec 29, 2026 – Jan 11, 2027 payroll is approved and covers Mia Cruz\'s last day.' }],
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
