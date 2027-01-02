// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import type { EmployeeChangeRequest } from '@/services/api';
import { ClientChangeRequests } from './ClientChangeRequests';

const api = vi.hoisted(() => ({ list: vi.fn(), get: vi.fn(), contactChanges: vi.fn(), decide: vi.fn() }));

vi.mock('@/services/api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/api')>()),
  clientEmployeeChangeRequestsApi: api,
}));

const auth = vi.hoisted(() => ({ user: { id: 2 }, isClientViewer: false }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => auth }));
const company = vi.hoisted(() => ({ organization_name: 'Tasa Practice' as string | undefined, clientManaged: false }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeOrganizationName: company.organization_name,
  activeCompany: { id: 1, client_managed_employee_lifecycle: company.clientManaged } }) }));
vi.mock('@/services/onboarding-requests', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/onboarding-requests')>()),
  loadOnboardingPermissions: async () => ({ request_w9_first: true }),
}));

const request: EmployeeChangeRequest = {
  id: 1, status: 'pending', request_kind: 'update', employee_id: 1,
  employee_name: 'Example Worker', requested_by_id: 2, created_at: '2026-11-25T00:00:00Z',
};
const approved = { ...request, id: 2, status: 'approved' as const };
const deepLinked = { ...request, id: 8, employee_name: 'Another Worker' };
const meta = { profile_requests_enabled: true, current_page: 1, total_pages: 1, total_count: 1 };

beforeEach(() => {
  vi.resetAllMocks();
  company.organization_name = 'Tasa Practice';
  company.clientManaged = false;
  api.list.mockResolvedValue({ data: [request], meta });
  api.get.mockImplementation((id: number) => Promise.resolve({
    data: [request, approved, deepLinked].find((item) => item.id === id),
  }));
});
afterEach(() => { cleanup(); auth.isClientViewer = false; });

function open(path: string) {
  render(<MemoryRouter initialEntries={[path]}><ClientChangeRequests /></MemoryRouter>);
}

it('uses the deep link once and selects from the current search and status results', async () => {
  api.list.mockResolvedValueOnce({ data: [request], meta })
    .mockResolvedValueOnce({ data: [request], meta })
    .mockResolvedValueOnce({ data: [approved], meta });
  open('/change-requests?request_id=8');
  await screen.findByText('Request #8');

  fireEvent.change(screen.getByRole('textbox', { name: 'Search employees' }), { target: { value: '  Example Worker  ' } });
  await screen.findByText('Request #1');
  expect(api.list).toHaveBeenLastCalledWith({ search: 'Example Worker', status: undefined });

  fireEvent.change(screen.getByRole('combobox', { name: 'Request status' }), { target: { value: 'approved' } });
  await screen.findByText('Request #2');
  expect(api.get.mock.calls.map(([id]) => id)).toEqual([8, 1, 2]);
});

it('falls back to a visible request when the incoming request ID returns 404', async () => {
  api.get.mockRejectedValueOnce(new ApiError('Change request not found', 404));
  open('/change-requests?request_id=999');
  await screen.findByText('Request #1');
  expect(screen.getByRole('button', { name: 'View request' })).toBeTruthy();
  expect(screen.queryByText('Change request not found')).toBeNull();
  expect(api.get.mock.calls.map(([id]) => id)).toEqual([999, 1]);
});

it.each([[2, true], [5, false]])('offers Request a W-9 first only to the manager who sent the hire (sent by %s)', async (sentBy, offered) => {
  const hire = { ...request, request_kind: 'create' as const, company_id: 7, requested_by_id: sentBy };
  api.list.mockResolvedValue({ data: [hire], meta });
  api.get.mockResolvedValue({ data: hire });
  open('/change-requests');
  await screen.findByText('Request #1');
  if (offered) expect(await screen.findByRole('button', { name: 'Request a W-9 first' })).toBeTruthy();
  else expect(screen.queryByRole('button', { name: 'Request a W-9 first' })).toBeNull();
});

it('loads contact activity without fetching request details', async () => {
  api.contactChanges.mockResolvedValue({ data: [], meta: { ...meta, total_count: 0 } });
  open('/change-requests?view=contact&request_id=8');
  await screen.findByText('No contact changes found.');
  expect(api.get).not.toHaveBeenCalled();
});

it.each([
  ['pending', 'Current', 'Requested'],
  ['cancelled', 'Before', 'Requested'],
  ['rejected', 'Before', 'Requested'],
  ['approved', 'Before', 'After'],
] as const)('labels both address columns for a %s request', async (status, original, result) => {
  const addressRequest = {
    ...request,
    status,
    profile_address: true,
    original_values: { address_line1: '100 Example Lane' },
    proposed_changes: { address_line1: '200 Example Lane' },
  };
  api.list.mockResolvedValue({ data: [addressRequest], meta });
  api.get.mockResolvedValue({ data: addressRequest });

  open('/change-requests');
  expect(await screen.findByRole('columnheader', { name: original })).toBeTruthy();
  expect(screen.getByRole('columnheader', { name: result })).toBeTruthy();
});

it.each([
  ['Approve', 'Approve address', 'approve', true, "Note to the employee (they'll see this)"],
  ['Reject', 'Reject request', 'reject', true, "Note to the employee (they'll see this)"],
  ['Approve', 'Approve address', 'approve', false, 'Review note'],
])('labels the optional client note for %s (%s, %s, employee visibility %s)', async (action, confirmation, decision, visible, label) => {
  const pendingAddress = { ...request, profile_address: true, can_review: true, note_visible_to_employee: visible };
  api.list.mockResolvedValue({ data: [pendingAddress], meta });
  api.get.mockResolvedValue({ data: pendingAddress });
  api.decide.mockResolvedValue({ data: { ...pendingAddress, status: decision === 'approve' ? 'approved' : 'rejected' } });

  open('/change-requests');
  fireEvent.click(await screen.findByRole('button', { name: action }));
  const note = screen.getByRole<HTMLInputElement>('textbox', { name: label });
  expect(note.required).toBe(false);
  fireEvent.click(screen.getByRole('button', { name: confirmation }));
  await waitFor(() => expect(api.decide).toHaveBeenCalledWith(pendingAddress.id, decision, undefined));
});

it('explains what change requests are and how to ask for one when there are none', async () => {
  api.list.mockResolvedValue({ data: [], meta: { ...meta, profile_requests_enabled: false, total_count: 0 } });
  open('/change-requests');

  expect(await screen.findByText('No change requests yet.')).toBeTruthy();
  expect(screen.getByText(/Tasa Practice reviews the change before payroll uses it/)).toBeTruthy();
  expect(screen.queryByText(/Address changes employees ask for/)).toBeNull();
  // The button at the top is the one way in; the links below say where else to go.
  expect(screen.getByRole('link', { name: 'Ask for a change' }).getAttribute('href')).toContain('/employees');
  // Nothing to search or pick yet.
  expect(screen.queryByRole('textbox', { name: 'Search employees' })).toBeNull();
  expect(screen.queryByText('No change requests found.')).toBeNull();
});

it('tells a login that can only look who asks for changes, not how to ask for one', async () => {
  auth.isClientViewer = true;
  api.list.mockResolvedValue({ data: [], meta: { ...meta, total_count: 0 } });
  open('/change-requests');

  expect(await screen.findByText('No change requests yet.')).toBeTruthy();
  expect(screen.getByText(/When a manager at your company adds an employee, or changes an employee's pay/)).toBeTruthy();
  expect(screen.queryByText(/To ask for a change/)).toBeNull();
  expect(screen.queryByText(/When you add an employee/)).toBeNull();
  expect(screen.getByText(/New hires, pay, W-4s and other changes .* checks before payroll uses them, and where each one stands\.$/)).toBeTruthy();
  expect(screen.queryByText(/Review address requests/)).toBeNull();
});

it('says no requests match when filters hide them', async () => {
  api.list.mockResolvedValueOnce({ data: [], meta: { ...meta, total_count: 0 } });
  open('/change-requests');
  await screen.findByText('No change requests yet.');
  expect(screen.getByText(/Address changes employees ask for in the employee app appear here too/)).toBeTruthy();
  cleanup();

  api.list.mockResolvedValueOnce({ data: [request], meta }).mockResolvedValue({ data: [], meta: { ...meta, total_count: 0 } });
  open('/change-requests');
  await screen.findByText('Request #1');
  fireEvent.change(screen.getByRole('combobox', { name: 'Request status' }), { target: { value: 'approved' } });
  expect(await screen.findByText('No change requests match these filters.')).toBeTruthy();
});

it("shows a raise's start date as staff applied it, next to the one asked for, with the firm's name", async () => {
  const raise: EmployeeChangeRequest = {
    ...request, id: 30, status: 'approved', people_request_kind: 'raise', requested_by_name: 'Emma Harbor',
    reviewed_by_name: 'Pat Staff', reviewed_at: '2026-12-28T02:00:00Z', requested_effective_on: '2026-12-18',
    applied_effective_on: '2026-12-29', proposed_changes: { pay_rate: 18 }, original_values: { pay_rate: 15 },
  };
  api.list.mockResolvedValue({ data: [raise], meta });
  api.get.mockResolvedValue({ data: raise });
  open('/change-requests');
  expect(await screen.findByText('Dec 29, 2026 (you asked for Dec 18, 2026)')).toBeTruthy();
  expect(screen.getByText(/Done by Pat Staff/)).toBeTruthy();
});

it('says a pending raise waits for the firm, lowercase mid-sentence when the firm has no name', async () => {
  company.organization_name = undefined;
  const raise: EmployeeChangeRequest = {
    ...request, id: 31, people_request_kind: 'raise', requested_by_name: 'Emma Harbor', requested_effective_on: '2027-01-05',
  };
  api.list.mockResolvedValue({ data: [raise], meta });
  api.get.mockResolvedValue({ data: raise });
  open('/change-requests');
  expect(await screen.findByText('Jan 5, 2027')).toBeTruthy();
  expect(screen.getByText(/Waiting for your payroll firm/)).toBeTruthy();
});

it('says a pending W-4 is the firm’s to check, with nothing for the client to do, and the subtitle covers more than addresses', async () => {
  const w4: EmployeeChangeRequest = { ...request, id: 40, request_kind: 'w4' };
  api.list.mockResolvedValue({ data: [w4], meta });
  api.get.mockResolvedValue({ data: w4 });
  open('/change-requests');
  expect((await screen.findAllByText('Tasa Practice is checking this. Nothing for you to do.')).length).toBeGreaterThan(0);
  expect(screen.getByText(/New hires, pay, W-4s and other changes Tasa Practice checks before payroll uses them/)).toBeTruthy();
  expect(screen.queryByText(/Review address requests/)).toBeNull();
});

it('never says the firm checks changes first where the client runs its own employees', async () => {
  company.clientManaged = true;
  render(<MemoryRouter><ClientChangeRequests /></MemoryRouter>);
  expect(await screen.findByText(/Changes that wait for Tasa Practice, like changes to your own employee record, and where each one stands\. Other changes you make are used right away, and Tasa Practice checks them after\./)).toBeTruthy();
  expect(screen.queryByText(/checks before payroll uses them/)).toBeNull();
});

it('says nothing is needed for a W-9 waiting on the firm too', async () => {
  api.list.mockResolvedValue({ data: [{ ...request, carries_w9: true }], meta });
  render(<MemoryRouter><ClientChangeRequests /></MemoryRouter>);
  expect((await screen.findAllByText('Tasa Practice is checking this. Nothing for you to do.')).length).toBeGreaterThan(0);
});

it('says where to report that someone left: the person’s page in Employees', async () => {
  open('/change-requests');
  await screen.findByText('Request #1');
  expect(screen.getByText(/Someone left\?/).textContent).toContain('Their page has the step to tell Tasa Practice their last day.');
  expect(screen.getByRole('link', { name: 'Employees' }).getAttribute('href')).toBe('/employees');
});

it('names the Terminate step where the client runs its own employees', async () => {
  company.clientManaged = true;
  open('/change-requests');
  await screen.findByText('Request #1');
  expect(screen.getByText(/Someone left\?/).textContent).toContain('Select Terminate on their page.');
});

it('does not offer it to a view-only login', async () => {
  auth.isClientViewer = true;
  open('/change-requests');
  await screen.findByText('Request #1');
  expect(screen.queryByText(/Someone left\?/)).toBeNull();
});

it.each([false, true])('links to Messages for a message’s progress (view-only: %s)', async (viewOnly) => {
  auth.isClientViewer = viewOnly;
  open('/change-requests');
  await screen.findByText('Request #1');
  expect(screen.getByText(/Asked Tasa Practice something in a message\?/).textContent).toContain('Replies are in Messages.');
  expect(screen.getByRole('link', { name: 'Messages' }).getAttribute('href')).toBe('/messages');
});
