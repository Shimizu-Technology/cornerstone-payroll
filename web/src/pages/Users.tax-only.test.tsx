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
    createWithToken: vi.fn(), updateWithToken: vi.fn(),
    activate: vi.fn(), deactivate: vi.fn(), resendInvitation: vi.fn(), movePracticeCopy: vi.fn(),
  },
  taxStaffAccessGrants: {
    update: vi.fn(),
  },
  companies: { list: vi.fn() },
  actor: { id: 1, role: 'org_admin' } as { id: number; role: string },
}));

function jsonResponse(status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });
}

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
  usersApi: mocks.users,
  taxStaffAccessGrantsApi: mocks.taxStaffAccessGrants,
  companiesApi: mocks.companies,
  companyAssignmentsApi: { list: vi.fn(), updateClientManagement: vi.fn() },
  auditLogsApi: { list: vi.fn() },
  ApiError,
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
    updated_at: '2026-12-06T00:00:00.123456Z',
  },
  created_at: '2026-12-06T00:00:00Z',
  updated_at: '2026-12-06T00:00:00Z',
};

afterEach(cleanup);

beforeEach(() => {
  vi.resetAllMocks();
  mocks.actor = { id: 1, role: 'org_admin' };
  mocks.users.list.mockResolvedValue({ data: [taxOnlyUser] });
  mocks.companies.list.mockResolvedValue({ companies: [{ id: 10, name: 'Client Co', active_employees: 5 }] });
});

describe('Users Tax-only invitations, badges, and grant editing', () => {
  it('renders Tax-Only Staff label and active Tax staff badge with linked Tax User ID on listed users', async () => {
    render(<Users />);

    expect((await screen.findAllByText('Tax-Only Staff')).length).toBeGreaterThan(0);
    expect(screen.getAllByText('Tax staff: Admin · Tax User ID #901').length).toBeGreaterThan(0);
  });

  it('requires a valid positive Tax User ID and submits tax_role + tax_user_id with empty company_ids', async () => {
    mocks.users.createWithToken.mockResolvedValue(jsonResponse(201, {
      data: taxOnlyUser,
      invitation_delivery_status: 'queued',
      invitation_sent: false,
      invitation_error: null,
    }));

    const user = userEvent.setup();
    render(<Users />);

    await user.click(await screen.findByRole('button', { name: 'Invite user' }));
    await user.type(screen.getByLabelText('Email address'), 'new-tax@example.test');
    await user.type(screen.getByLabelText('Name (optional)'), 'New Tax Staff');
    await user.selectOptions(screen.getByRole('combobox', { name: 'Role' }), 'tax_only');

    expect(screen.queryByText('Which clients can they see?')).toBeNull();
    const taxRoleSelect = screen.getByRole('combobox', { name: 'Tax staff role' });
    await user.selectOptions(taxRoleSelect, 'admin');

    const taxUserIdInput = screen.getByLabelText('Tax User ID');
    expect(screen.getByText('Copy the Tax User ID from Cornerstone Tax → Admin → Users.')).toBeTruthy();

    // Missing Tax User ID is blocked client-side before sending.
    await user.click(screen.getByRole('button', { name: 'Send invitation' }));
    expect(taxUserIdInput.getAttribute('aria-invalid')).toBe('true');
    expect(screen.getByText('Enter a valid positive Tax User ID from Cornerstone Tax.')).toBeTruthy();
    expect(mocks.users.createWithToken).not.toHaveBeenCalled();

    // Invalid (zero / negative / non-numeric) Tax User ID is also blocked.
    await user.type(taxUserIdInput, '0');
    await user.click(screen.getByRole('button', { name: 'Send invitation' }));
    expect(mocks.users.createWithToken).not.toHaveBeenCalled();

    await user.clear(taxUserIdInput);
    await user.type(taxUserIdInput, '-5');
    await user.click(screen.getByRole('button', { name: 'Send invitation' }));
    expect(mocks.users.createWithToken).not.toHaveBeenCalled();

    // Valid positive integer submits cleanly.
    await user.clear(taxUserIdInput);
    await user.type(taxUserIdInput, '4101');
    await user.click(screen.getByRole('button', { name: 'Send invitation' }));

    // Tax-only invites go out through the step-up request (fresh second factor).
    expect(mocks.users.create).not.toHaveBeenCalled();
    expect(mocks.users.createWithToken).toHaveBeenCalledWith('', {
      email: 'new-tax@example.test',
      name: 'New Tax Staff',
      role: 'tax_only',
      tax_role: 'admin',
      tax_user_id: 4101,
      company_ids: [],
    });
  });

  it('submits dirty tax_role and tax_user_id atomically via usersApi.update with expected_updated_at', async () => {
    mocks.users.updateWithToken.mockResolvedValue(jsonResponse(200, {
      data: {
        ...taxOnlyUser,
        active_tax_staff_access_grant: {
          ...taxOnlyUser.active_tax_staff_access_grant!,
          tax_role: 'employee',
          tax_user_id: 955,
          updated_at: '2026-12-06T00:05:00.000000Z',
        },
      },
    }));

    const user = userEvent.setup();
    render(<Users />);

    await screen.findAllByText('Taylor Tax');
    const table = screen.getByRole('table');
    const row = within(table).getAllByRole('rowgroup').find((candidate) => within(candidate).queryByText('tax-only@example.test')) as HTMLElement;
    await user.click(within(row).getByRole('button', { name: 'Edit' }));
    const editor = within(screen.getByRole('dialog', { name: 'Edit access for Taylor Tax' }));

    const taxRoleSelect = editor.getByRole('combobox', { name: 'Tax staff role' }) as HTMLSelectElement;
    const taxUserIdInput = editor.getByLabelText('Tax User ID') as HTMLInputElement;
    expect(taxRoleSelect.value).toBe('admin');
    expect(taxUserIdInput.value).toBe('901');
    expect(
      editor.getByText(
        'Changing this after the staff member has signed in to Cornerstone Tax requires an administrator to unlink their Tax account first.',
      ),
    ).toBeTruthy();

    // Invalid Tax User ID is refused before calling the API.
    await user.clear(taxUserIdInput);
    await user.type(taxUserIdInput, 'abc');
    await user.click(editor.getByRole('button', { name: /Save/ }));
    expect(mocks.taxStaffAccessGrants.update).not.toHaveBeenCalled();
    expect(mocks.users.updateWithToken).not.toHaveBeenCalled();

    // Update both tax_role and tax_user_id cleanly in one atomic usersApi.update call.
    await user.selectOptions(taxRoleSelect, 'employee');
    await user.clear(taxUserIdInput);
    await user.type(taxUserIdInput, '955');
    await user.click(editor.getByRole('button', { name: /Save/ }));

    expect(mocks.users.update).not.toHaveBeenCalled();
    expect(mocks.users.updateWithToken).toHaveBeenCalledWith('', 9, {
      name: 'Taylor Tax',
      role: 'tax_only',
      company_ids: [],
      tax_staff_access_grant: {
        tax_role: 'employee',
        tax_user_id: 955,
        expected_updated_at: '2026-12-06T00:00:00.123456Z',
      },
    });
    expect(mocks.taxStaffAccessGrants.update).not.toHaveBeenCalled();
  });

  it('omits tax_staff_access_grant when editing name without touching Tax grant fields', async () => {
    mocks.users.update.mockResolvedValue({ data: { ...taxOnlyUser, name: 'Taylor Updated' } });

    const user = userEvent.setup();
    render(<Users />);

    await screen.findAllByText('Taylor Tax');
    const table = screen.getByRole('table');
    const row = within(table).getAllByRole('rowgroup').find((candidate) => within(candidate).queryByText('tax-only@example.test')) as HTMLElement;
    await user.click(within(row).getByRole('button', { name: 'Edit' }));
    const editor = within(screen.getByRole('dialog', { name: 'Edit access for Taylor Tax' }));

    const nameInput = editor.getByDisplayValue('Taylor Tax');
    await user.clear(nameInput);
    await user.type(nameInput, 'Taylor Updated');
    await user.click(editor.getByRole('button', { name: /Save/ }));

    expect(mocks.users.update).toHaveBeenCalledWith(9, {
      name: 'Taylor Updated',
      role: 'tax_only',
      company_ids: [],
    });
  });

  it('routes server invalid_tax_user_id errors to the Tax User ID field on invite', async () => {
    mocks.users.createWithToken.mockResolvedValue(jsonResponse(422, {
      error: 'Tax User ID must be a positive integer within the supported range.',
      code: 'invalid_tax_user_id',
    }));

    const user = userEvent.setup();
    render(<Users />);

    await user.click(await screen.findByRole('button', { name: 'Invite user' }));
    await user.type(screen.getByLabelText('Email address'), 'overflow-tax@example.test');
    await user.selectOptions(screen.getByRole('combobox', { name: 'Role' }), 'tax_only');
    await user.type(screen.getByLabelText('Tax User ID'), '4101');
    await user.click(screen.getByRole('button', { name: 'Send invitation' }));

    expect(await screen.findByText('Tax User ID must be a positive integer within the supported range.')).toBeTruthy();
    expect(screen.getByLabelText('Tax User ID').getAttribute('aria-invalid')).toBe('true');
  });

  it('reloads users and resets the grant snapshot on 409 stale_tax_staff_access_grant so a subsequent save uses the fresh updated_at', async () => {
    const refreshedUser: User = {
      ...taxOnlyUser,
      active_tax_staff_access_grant: {
        ...taxOnlyUser.active_tax_staff_access_grant!,
        tax_role: 'employee',
        tax_user_id: 977,
        updated_at: '2026-12-06T00:10:00.000000Z',
      },
    };
    mocks.users.list
      .mockResolvedValueOnce({ data: [taxOnlyUser] })
      .mockResolvedValue({ data: [refreshedUser] });
    mocks.users.updateWithToken
      .mockResolvedValueOnce(jsonResponse(409, {
        error: 'Tax staff access grant was modified by another administrator. Refresh and try again.',
        code: 'stale_tax_staff_access_grant',
      }))
      .mockResolvedValueOnce(jsonResponse(200, {
        data: {
          ...refreshedUser,
          active_tax_staff_access_grant: {
            ...refreshedUser.active_tax_staff_access_grant!,
            tax_role: 'admin',
          },
        },
      }));

    const user = userEvent.setup();
    render(<Users />);

    await screen.findAllByText('Taylor Tax');
    const table = screen.getByRole('table');
    const row = within(table).getAllByRole('rowgroup').find((candidate) => within(candidate).queryByText('tax-only@example.test')) as HTMLElement;
    await user.click(within(row).getByRole('button', { name: 'Edit' }));
    const editor = within(screen.getByRole('dialog', { name: 'Edit access for Taylor Tax' }));

    const taxRoleSelect = editor.getByRole('combobox', { name: 'Tax staff role' }) as HTMLSelectElement;
    await user.selectOptions(taxRoleSelect, 'employee');
    await user.click(editor.getByRole('button', { name: /Save/ }));

    expect(
      await editor.findByText(
        'Tax staff access grant was modified by another administrator. The latest values have been loaded—review them and save again.',
      ),
    ).toBeTruthy();
    expect((editor.getByRole('combobox', { name: 'Tax staff role' }) as HTMLSelectElement).value).toBe('employee');
    expect((editor.getByLabelText('Tax User ID') as HTMLInputElement).value).toBe('977');

    // Review and save again with the refreshed snapshot timestamp.
    await user.selectOptions(editor.getByRole('combobox', { name: 'Tax staff role' }), 'admin');
    await user.click(editor.getByRole('button', { name: /Save/ }));

    expect(mocks.users.updateWithToken).toHaveBeenNthCalledWith(2, '', 9, {
      name: 'Taylor Tax',
      role: 'tax_only',
      company_ids: [],
      tax_staff_access_grant: {
        tax_role: 'admin',
        tax_user_id: 977,
        expected_updated_at: '2026-12-06T00:10:00.000000Z',
      },
    });
  });

  it('shows the server guidance inline when the admin has no second factor, without the app-wide MFA lockout', async () => {
    mocks.users.createWithToken.mockResolvedValue(jsonResponse(403, {
      error: 'Set up two-step sign-in on your own account before managing Tax staff access.',
      code: 'mfa_enrollment_required',
    }));

    const user = userEvent.setup();
    render(<Users />);

    await user.click(await screen.findByRole('button', { name: 'Invite user' }));
    await user.type(screen.getByLabelText('Email address'), 'new-tax@example.test');
    await user.selectOptions(screen.getByRole('combobox', { name: 'Role' }), 'tax_only');
    await user.type(screen.getByLabelText('Tax User ID'), '4101');
    await user.click(screen.getByRole('button', { name: 'Send invitation' }));

    expect(await screen.findByText('Set up two-step sign-in on your own account before managing Tax staff access.')).toBeTruthy();
    expect(mocks.users.list).toHaveBeenCalledTimes(1);
  });

  it('explains an unfinished sign-in check on a grant edit', async () => {
    mocks.users.updateWithToken.mockResolvedValue(jsonResponse(403, {
      clerk_error: { type: 'forbidden', reason: 'reverification-error', metadata: { reverification: { level: 'second_factor' } } },
    }));

    const user = userEvent.setup();
    render(<Users />);

    await screen.findAllByText('Taylor Tax');
    const table = screen.getByRole('table');
    const row = within(table).getAllByRole('rowgroup').find((candidate) => within(candidate).queryByText('tax-only@example.test')) as HTMLElement;
    await user.click(within(row).getByRole('button', { name: 'Edit' }));
    const editor = within(screen.getByRole('dialog', { name: 'Edit access for Taylor Tax' }));
    await user.selectOptions(editor.getByRole('combobox', { name: 'Tax staff role' }), 'employee');
    await user.click(editor.getByRole('button', { name: /Save/ }));

    expect(await editor.findByText(/fresh sign-in check, and it wasn't completed/)).toBeTruthy();
  });

  it('hides Tax-Only Staff invitations and Tax grant controls from a plain Payroll admin', async () => {
    mocks.actor = { id: 1, role: 'admin' };
    mocks.users.update.mockResolvedValue({ data: { ...taxOnlyUser, name: 'Taylor Renamed' } });

    const user = userEvent.setup();
    render(<Users />);

    await user.click(await screen.findByRole('button', { name: 'Invite user' }));
    const roleSelect = screen.getByRole('combobox', { name: 'Role' }) as HTMLSelectElement;
    expect(Array.from(roleSelect.options).map((option) => option.value)).not.toContain('tax_only');
    await user.click(screen.getByRole('button', { name: 'Cancel' }));

    const table = screen.getByRole('table');
    const row = within(table).getAllByRole('rowgroup').find((candidate) => within(candidate).queryByText('tax-only@example.test')) as HTMLElement;
    await user.click(within(row).getByRole('button', { name: 'Edit' }));
    const editor = within(screen.getByRole('dialog', { name: 'Edit access for Taylor Tax' }));
    expect(editor.queryByRole('combobox', { name: 'Tax staff role' })).toBeNull();
    expect(editor.queryByLabelText('Tax User ID')).toBeNull();

    const nameInput = editor.getByDisplayValue('Taylor Tax');
    await user.clear(nameInput);
    await user.type(nameInput, 'Taylor Renamed');
    await user.click(editor.getByRole('button', { name: /Save/ }));
    expect(mocks.users.update).toHaveBeenCalledWith(9, { name: 'Taylor Renamed', role: 'tax_only', company_ids: [] });
    expect(mocks.users.updateWithToken).not.toHaveBeenCalled();
  });
});
