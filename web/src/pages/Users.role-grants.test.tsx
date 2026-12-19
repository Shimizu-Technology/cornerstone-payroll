// @vitest-environment jsdom

import { cleanup, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import type { ReactNode } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { User } from '@/types';
import { Users } from './Users';

const mocks = vi.hoisted(() => ({
  users: {
    list: vi.fn(), create: vi.fn(), update: vi.fn(), delete: vi.fn(),
    activate: vi.fn(), deactivate: vi.fn(), resendInvitation: vi.fn(), movePracticeCopy: vi.fn(),
  },
  companies: { list: vi.fn() },
  actor: { id: 1, role: 'org_admin' },
}));

vi.mock('@/services/api', () => ({
  usersApi: mocks.users,
  taxStaffAccessGrantsApi: { update: vi.fn() },
  companiesApi: mocks.companies,
  companyAssignmentsApi: { list: vi.fn(), updateClientManagement: vi.fn() },
  auditLogsApi: { list: vi.fn() },
  ApiError: class ApiError extends Error {},
}));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: mocks.actor }) }));
vi.mock('@/components/layout/Header', () => ({
  Header: ({ actions }: { actions?: ReactNode }) => <header>{actions}</header>,
}));

const peerAdmin: User = {
  id: 5, email: 'peer@example.test', name: 'Peer Admin', role: 'org_admin', active: true,
  created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z',
};

afterEach(cleanup);

beforeEach(() => {
  vi.resetAllMocks();
  mocks.users.list.mockResolvedValue({ data: [peerAdmin] });
  mocks.companies.list.mockResolvedValue({ companies: [] });
});

const optionLabels = (select: HTMLElement) => within(select).getAllByRole('option').map((option) => option.textContent);

// Organization admins can reset two-step sign-in, so only a super admin grants or removes the role.
describe('Users role grants', () => {
  for (const role of ['org_admin', 'admin']) {
    it(`doesn't offer Organization Admin to an ${role} and locks a peer admin's role`, async () => {
      mocks.actor.role = role;
      const user = userEvent.setup();
      render(<Users />);

      await user.click(await screen.findByRole('button', { name: 'Invite User' }));
      const invite = screen.getByRole('combobox', { name: 'Role' });
      expect(optionLabels(invite)).not.toContain('Organization Admin');
      expect(optionLabels(invite)).not.toContain('Super Admin');
      await user.click(screen.getByRole('button', { name: 'Cancel' }));

      await user.click(screen.getAllByRole('button', { name: 'Edit' })[0]);
      const edit = screen.getAllByRole('combobox', { name: 'Role' })[0];
      expect(edit).toHaveProperty('disabled', true);
      expect((edit as HTMLSelectElement).value).toBe('org_admin');
    });
  }

  it('offers Resend on a pending Organization Admin invitation only to a super admin', async () => {
    mocks.users.list.mockResolvedValue({ data: [{ ...peerAdmin, invitation_pending: true, invitation_status: 'pending' }] });
    for (const role of ['org_admin', 'admin', 'super_admin']) {
      mocks.actor.role = role;
      render(<Users />);
      await screen.findAllByText('Peer Admin');
      expect(screen.queryAllByRole('button', { name: /Resend/ }).length > 0).toBe(role === 'super_admin');
      cleanup();
    }
  });

  it('offers no Resend on a turned-off login that never accepted its invite', async () => {
    mocks.actor.role = 'super_admin';
    mocks.users.list.mockResolvedValue({ data: [{ ...peerAdmin, active: false, invitation_pending: true, invitation_status: 'pending' }] });
    render(<Users />);
    await screen.findAllByText('Peer Admin');
    expect(screen.queryAllByRole('button', { name: /Resend/ })).toHaveLength(0);
    expect(screen.getAllByRole('button', { name: 'Activate' }).length).toBeGreaterThan(0);
  });

  it('offers both to a super admin', async () => {
    mocks.actor.role = 'super_admin';
    const user = userEvent.setup();
    render(<Users />);

    await user.click(await screen.findByRole('button', { name: 'Invite User' }));
    expect(optionLabels(screen.getByRole('combobox', { name: 'Role' }))).toEqual(expect.arrayContaining(['Organization Admin', 'Super Admin']));
    await user.click(screen.getByRole('button', { name: 'Cancel' }));

    await user.click(screen.getAllByRole('button', { name: 'Edit' })[0]);
    expect(screen.getAllByRole('combobox', { name: 'Role' })[0]).toHaveProperty('disabled', false);
  });

  it('locks the role of an existing time supervisor, who is invited from Roles & access', async () => {
    mocks.actor.role = 'org_admin';
    mocks.users.list.mockResolvedValue({
      data: [{ ...peerAdmin, id: 6, email: 'sam@example.test', name: 'Sam Supervisor', role: 'time_supervisor' }],
    });
    const user = userEvent.setup();
    render(<Users />);

    await screen.findAllByText('Sam Supervisor');
    await user.click(screen.getAllByRole('button', { name: 'Edit' })[0]);
    const edit = screen.getAllByRole('combobox', { name: 'Role' })[0];
    expect(edit).toHaveProperty('disabled', true);
    expect((edit as HTMLSelectElement).value).toBe('time_supervisor');
    expect(within(edit).getAllByRole('option').map((option) => option.textContent)).toContain('Time Supervisor');

    // Name stays editable, and the saved role is still the supervisor's.
    mocks.users.update.mockResolvedValue({ data: { ...peerAdmin, id: 6, name: 'Sam Updated', role: 'time_supervisor' } });
    const name = screen.getAllByLabelText('Name')[0];
    await user.clear(name);
    await user.type(name, 'Sam Updated');
    await user.click(screen.getAllByRole('button', { name: /Save/ })[0]);
    expect(mocks.users.update).toHaveBeenCalledWith(6, expect.objectContaining({ name: 'Sam Updated', role: 'time_supervisor' }));
  });
});
