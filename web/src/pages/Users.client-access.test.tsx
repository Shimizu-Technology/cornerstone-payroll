// @vitest-environment jsdom

import { act, cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import type { ReactNode } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { CompanyListItem } from '@/services/api';
import type { User } from '@/types';
import { Users } from './Users';

const apiMocks = vi.hoisted(() => ({
  users: {
    list: vi.fn(), create: vi.fn(), update: vi.fn(), delete: vi.fn(),
    activate: vi.fn(), deactivate: vi.fn(), resendInvitation: vi.fn(), movePracticeCopy: vi.fn(),
  },
  companies: { list: vi.fn() },
}));

const ApiError = vi.hoisted(() => class ApiError extends Error {
  status: number;
  data?: unknown;
  constructor(message: string, status = 422, _details?: unknown, data?: unknown) {
    super(message);
    this.status = status;
    this.data = data;
  }
});

vi.mock('@/services/api', () => ({
  usersApi: apiMocks.users,
  taxStaffAccessGrantsApi: { update: vi.fn() },
  companiesApi: apiMocks.companies,
  companyAssignmentsApi: { list: vi.fn(), updateClientManagement: vi.fn() },
  auditLogsApi: { list: vi.fn() },
  ApiError,
}));
vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ user: { id: 1, role: 'org_admin' } }),
}));
vi.mock('@/components/layout/Header', () => ({
  Header: ({ actions }: { actions?: ReactNode }) => <header>{actions}</header>,
}));

const client = { id: 1, organization_id: 7, name: 'Sample Bakery', active: true, active_employees: 4, payroll_environment: 'live' } as CompanyListItem;

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

beforeEach(() => {
  vi.resetAllMocks();
  apiMocks.users.list.mockResolvedValue({ data: [] });
  apiMocks.companies.list.mockResolvedValue({ companies: [client] });
});

const viewer = {
  id: 21, name: 'Sample Viewer', email: 'viewer@example.test', role: 'client', client_access_level: 'viewer',
  active: true, assigned_company_ids: [1], assigned_companies: [{ id: 1, name: 'Sample Bakery' }],
  created_at: '2026-11-01T00:00:00Z', updated_at: '2026-11-01T00:00:00Z',
} as User;
const manager = { ...viewer, id: 22, name: 'Sample Manager', email: 'manager@example.test', client_access_level: 'manager' } as User;

describe('Client access level', () => {
  it('invites a client user as a Client manager by default, or as a Client viewer', async () => {
    apiMocks.users.create.mockResolvedValue({ data: { id: 9 }, invitation_delivery_status: 'queued', invitation_sent: false });
    const user = userEvent.setup();
    render(<Users />);
    await user.click(await screen.findByRole('button', { name: 'Invite user' }));

    expect(screen.queryByRole('combobox', { name: 'What they can do' })).toBeNull();
    await user.type(screen.getByLabelText('Email address'), 'viewer.new@example.test');
    await user.selectOptions(screen.getByRole('combobox', { name: 'Role' }), 'client');
    const access = screen.getByRole('combobox', { name: 'What they can do' }) as HTMLSelectElement;
    expect(access.value).toBe('manager');
    expect(within(access).getAllByRole('option').map((option) => option.textContent)).toEqual(['Can make changes', 'Can only look']);

    await user.selectOptions(access, 'viewer');
    expect(screen.getByText(/Sees payroll, employees, reports and documents, and can send messages\. Can’t change anything\./)).toBeTruthy();
    await user.click(await screen.findByRole('checkbox', { name: /Sample Bakery/ }));
    await user.click(screen.getByRole('button', { name: /Send invitation/ }));
    await waitFor(() => expect(apiMocks.users.create).toHaveBeenCalledExactlyOnceWith({
      email: 'viewer.new@example.test', name: 'viewer.new', role: 'client', client_access_level: 'viewer', company_ids: [1],
    }));
  });

  it('shows each client user’s access level in the list and lets staff change it', async () => {
    apiMocks.users.list.mockResolvedValue({ data: [viewer, manager] });
    apiMocks.users.update.mockResolvedValue({ data: { ...viewer, client_access_level: 'manager' } });
    const user = userEvent.setup();
    render(<Users />);

    expect((await screen.findAllByText('Client · can only look')).length).toBeGreaterThan(0);
    expect(screen.getAllByText('Client · can make changes').length).toBeGreaterThan(0);

    // The desktop table row (the mobile cards render alongside it in tests).
    const row = screen.getByRole('rowgroup', { name: 'Sample Viewer' });
    await user.click(within(row).getByRole('button', { name: 'Edit' }));
    const editor = within(screen.getByRole('dialog', { name: 'Edit access for Sample Viewer' }));
    const access = editor.getByRole('combobox', { name: 'What they can do' }) as HTMLSelectElement;
    expect(access.value).toBe('viewer');
    await user.selectOptions(access, 'manager');
    const save = editor.getByRole('button', { name: 'Save' });
    act(() => {
      save.dispatchEvent(new MouseEvent('click', { bubbles: true }));
      save.dispatchEvent(new MouseEvent('click', { bubbles: true }));
    });
    await waitFor(() => expect(apiMocks.users.update).toHaveBeenCalledExactlyOnceWith(21, expect.objectContaining({
      role: 'client', client_access_level: 'manager', expected_client_access_level: 'viewer',
    })));
  });

  it('leaves the access level out of a save that didn’t change it, so a stale form can’t undo it', async () => {
    apiMocks.users.list.mockResolvedValue({ data: [viewer] });
    apiMocks.users.update.mockResolvedValue({ data: viewer });
    const user = userEvent.setup();
    render(<Users />);

    await screen.findAllByText('Client · can only look');
    const row = screen.getByRole('rowgroup', { name: 'Sample Viewer' });
    await user.click(within(row).getByRole('button', { name: 'Edit' }));
    const editor = within(screen.getByRole('dialog', { name: 'Edit access for Sample Viewer' }));
    const name = editor.getByRole('textbox', { name: 'Name' });
    await user.clear(name);
    await user.type(name, 'Renamed Viewer');
    await user.click(editor.getByRole('button', { name: 'Save' }));

    await waitFor(() => expect(apiMocks.users.update).toHaveBeenCalledOnce());
    const payload = apiMocks.users.update.mock.calls[0][1] as Record<string, unknown>;
    expect(payload).toMatchObject({ name: 'Renamed Viewer', role: 'client' });
    expect(payload).not.toHaveProperty('client_access_level');
    expect(payload).not.toHaveProperty('expected_client_access_level');
  });

  it('keeps the level it opened with when the list refreshes mid-edit, so it can’t undo someone else’s change', async () => {
    const pending = { ...manager, id: 23, name: 'Pending Person', email: 'pending@example.test', invitation_pending: true } as User;
    apiMocks.users.list.mockResolvedValueOnce({ data: [viewer, pending] })
      // Another admin made the viewer a manager while this form was open.
      .mockResolvedValue({ data: [{ ...viewer, client_access_level: 'manager' }, pending] });
    let finishResend: () => void = () => undefined;
    apiMocks.users.resendInvitation.mockReturnValue(new Promise(resolve => {
      finishResend = () => resolve({ data: pending, invitation_delivery_status: 'queued', invitation_sent: true });
    }));
    apiMocks.users.update.mockResolvedValue({ data: viewer });
    const user = userEvent.setup();
    render(<Users />);

    await screen.findAllByText('Client · can only look');
    const pendingRow = within(screen.getByRole('rowgroup', { name: 'Pending Person' }));
    await user.click(pendingRow.getByRole('button', { name: /Resend/ }));
    const viewerRow = within(screen.getByRole('rowgroup', { name: 'Sample Viewer' }));
    await user.click(viewerRow.getByRole('button', { name: 'Edit' }));
    const editor = within(screen.getByRole('dialog', { name: 'Edit access for Sample Viewer' }));
    expect((editor.getByRole('combobox', { name: 'What they can do' }) as HTMLSelectElement).value).toBe('viewer');

    // The resend started before Edit. Its response refreshes the list mid-edit.
    finishResend();
    await waitFor(() => expect(apiMocks.users.list).toHaveBeenCalledTimes(2));

    const name = editor.getByRole('textbox', { name: 'Name' });
    await user.clear(name);
    await user.type(name, 'Renamed Viewer');
    await user.click(editor.getByRole('button', { name: 'Save' }));

    await waitFor(() => expect(apiMocks.users.update).toHaveBeenCalledOnce());
    const payload = apiMocks.users.update.mock.calls[0][1] as Record<string, unknown>;
    expect(payload).not.toHaveProperty('client_access_level');
    expect(payload).not.toHaveProperty('expected_client_access_level');
  });
});

it('labels employee app logins and shows their business when the list can identify it', async () => {
  apiMocks.users.list.mockResolvedValue({ data: [
    { ...viewer, id: 40, role: 'portal_employee', name: 'Dee Example', company_id: 1, assigned_companies: [] },
    { ...viewer, id: 41, role: 'portal_employee', name: 'Kai Example', company_id: 99, assigned_companies: [] },
  ] });
  render(<Users />);
  // Two logins, each on a phone card and a table row, and the filter that shows only them.
  expect(await screen.findAllByText('Employee app')).toHaveLength(5);
  expect(await screen.findAllByText('Sample Bakery')).toHaveLength(2);
  expect(screen.queryByText('Portal Employee')).toBeNull();
});
