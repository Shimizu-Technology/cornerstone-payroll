// @vitest-environment jsdom

import { cleanup, render, screen } from '@testing-library/react';
import type { ReactNode } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { User } from '@/types';
import { SUPPORT_SESSION_ACCESS_NOTE } from '@/lib/support-session';
import { Users } from './Users';

const mocks = vi.hoisted(() => ({
  users: {
    list: vi.fn(), create: vi.fn(), update: vi.fn(), delete: vi.fn(),
    activate: vi.fn(), deactivate: vi.fn(), resendInvitation: vi.fn(), movePracticeCopy: vi.fn(),
  },
  companies: { list: vi.fn() },
  auth: { isClerkImpersonating: false },
}));

vi.mock('@/services/api', () => ({
  usersApi: mocks.users,
  taxStaffAccessGrantsApi: { update: vi.fn() },
  companiesApi: mocks.companies,
  companyAssignmentsApi: { list: vi.fn(), updateClientManagement: vi.fn() },
  auditLogsApi: { list: vi.fn() },
  ApiError: class ApiError extends Error {},
}));
vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ user: { id: 1, role: 'org_admin' }, isClerkImpersonating: mocks.auth.isClerkImpersonating }),
}));
vi.mock('@/components/layout/Header', () => ({
  Header: ({ actions }: { actions?: ReactNode }) => <header>{actions}</header>,
}));

// Fictional people: one pending invite, one active accountant, one turned off.
const base = {
  role: 'accountant', active: true, assigned_company_ids: [], assigned_companies: [],
  created_at: '2026-11-01T00:00:00Z', updated_at: '2026-11-01T00:00:00Z',
};
const people = [
  { ...base, id: 21, name: 'Sam Pending', email: 'sam.pending@example.test', invitation_pending: true, invitation_status: 'pending' },
  { ...base, id: 22, name: 'Robin Ledger', email: 'robin.ledger@example.test', invitation_status: 'accepted' },
  { ...base, id: 23, name: 'Kai Off', email: 'kai.off@example.test', active: false, invitation_status: 'accepted' },
] as User[];

afterEach(cleanup);

beforeEach(() => {
  vi.resetAllMocks();
  mocks.users.list.mockResolvedValue({ data: people });
  mocks.companies.list.mockResolvedValue({ companies: [] });
});

const changeButtons = () => [
  ...screen.queryAllByRole('button', { name: 'Invite User' }),
  ...screen.queryAllByRole('button', { name: 'Edit' }),
  ...screen.queryAllByRole('button', { name: /^Resend/ }),
  ...screen.queryAllByRole('button', { name: /^(Activate|Deactivate)$/ }),
  ...screen.queryAllByRole('button', { name: /^Delete user/ }),
  ...screen.queryAllByRole('button', { name: 'Client management' }),
];

describe('Users & access during Sign in as', () => {
  it('lists everyone but hides invite and login buttons, and says why once', async () => {
    mocks.auth.isClerkImpersonating = true;
    render(<Users />);

    expect((await screen.findAllByText('Sam Pending')).length).toBeGreaterThan(0);
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(changeButtons()).toEqual([]);
    // Looking at someone's activity still works.
    expect(screen.getAllByRole('button', { name: 'Activity' }).length).toBeGreaterThan(0);
  });

  it('hides nothing in a normal session', async () => {
    mocks.auth.isClerkImpersonating = false;
    render(<Users />);

    expect((await screen.findAllByText('Sam Pending')).length).toBeGreaterThan(0);
    expect(screen.queryByText(SUPPORT_SESSION_ACCESS_NOTE)).toBeNull();
    expect(screen.getByRole('button', { name: 'Invite User' })).toBeTruthy();
    expect(screen.getAllByRole('button', { name: 'Edit' }).length).toBeGreaterThan(0);
    expect(screen.getAllByRole('button', { name: /^Resend/ }).length).toBeGreaterThan(0);
    expect(screen.getAllByRole('button', { name: /^Delete user/ }).length).toBeGreaterThan(0);
  });
});
