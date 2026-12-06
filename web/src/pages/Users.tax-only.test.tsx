// @vitest-environment jsdom

import { cleanup, render, screen } from '@testing-library/react';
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
  companiesApi: mocks.companies,
  companyAssignmentsApi: { list: vi.fn(), updateClientManagement: vi.fn() },
  auditLogsApi: { list: vi.fn() },
  ApiError: class ApiError extends Error {},
}));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: mocks.actor }) }));
vi.mock('@/components/layout/Header', () => ({
  Header: ({ actions }: { actions?: ReactNode }) => <header>{actions}</header>,
}));

const taxOnlyUser: User = {
  id: 9,
  email: 'tax-only@example.test',
  name: 'Taylor Tax',
  role: 'tax_only',
  active: true,
  active_tax_staff_access_grant: {
    id: 41,
    tax_role: 'admin',
    tax_user_id: 901,
    status: 'active',
    granted_at: '2026-12-06T00:00:00Z',
  },
  created_at: '2026-12-06T00:00:00Z',
  updated_at: '2026-12-06T00:00:00Z',
};

afterEach(cleanup);

beforeEach(() => {
  vi.resetAllMocks();
  mocks.users.list.mockResolvedValue({ data: [taxOnlyUser] });
  mocks.companies.list.mockResolvedValue({ companies: [{ id: 10, name: 'Client Co', active_employees: 5 }] });
});

describe('Users Tax-only invitations and badges', () => {
  it('renders Tax-Only Staff label and active Tax staff badge on listed users', async () => {
    render(<Users />);

    expect((await screen.findAllByText('Tax-Only Staff')).length).toBeGreaterThan(0);
    expect(screen.getAllByText('Tax staff: Admin').length).toBeGreaterThan(0);
  });

  it('invites a Tax-only staff member with explicit tax_role and empty company_ids', async () => {
    mocks.users.create.mockResolvedValue({
      data: taxOnlyUser,
      invitation_delivery_status: 'queued',
      invitation_sent: false,
      invitation_error: null,
    });

    const user = userEvent.setup();
    render(<Users />);

    await user.click(await screen.findByRole('button', { name: 'Invite User' }));
    await user.type(screen.getByLabelText('Email address'), 'new-tax@example.test');
    await user.type(screen.getByLabelText('Name (optional)'), 'New Tax Staff');
    await user.selectOptions(screen.getByRole('combobox', { name: 'Role' }), 'tax_only');

    expect(screen.queryByText('Assign Payroll Clients')).toBeNull();
    const taxRoleSelect = screen.getByRole('combobox', { name: 'Tax staff role' });
    await user.selectOptions(taxRoleSelect, 'admin');

    await user.click(screen.getByRole('button', { name: 'Send Invitation' }));

    expect(mocks.users.create).toHaveBeenCalledWith({
      email: 'new-tax@example.test',
      name: 'New Tax Staff',
      role: 'tax_only',
      tax_role: 'admin',
      company_ids: [],
    });
  });
});
