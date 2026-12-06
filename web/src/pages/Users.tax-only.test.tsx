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
  taxStaffAccessGrants: {
    update: vi.fn(),
  },
  companies: { list: vi.fn() },
  actor: { id: 1, role: 'org_admin' },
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

    const taxUserIdInput = screen.getByLabelText('Tax User ID');
    expect(screen.getByText('Copy the Tax User ID from Cornerstone Tax → Admin → Users.')).toBeTruthy();

    // Missing Tax User ID is blocked client-side before sending.
    await user.click(screen.getByRole('button', { name: 'Send Invitation' }));
    expect(taxUserIdInput.getAttribute('aria-invalid')).toBe('true');
    expect(screen.getByText('Enter a valid positive Tax User ID from Cornerstone Tax.')).toBeTruthy();
    expect(mocks.users.create).not.toHaveBeenCalled();

    // Invalid (zero / negative / non-numeric) Tax User ID is also blocked.
    await user.type(taxUserIdInput, '0');
    await user.click(screen.getByRole('button', { name: 'Send Invitation' }));
    expect(mocks.users.create).not.toHaveBeenCalled();

    await user.clear(taxUserIdInput);
    await user.type(taxUserIdInput, '-5');
    await user.click(screen.getByRole('button', { name: 'Send Invitation' }));
    expect(mocks.users.create).not.toHaveBeenCalled();

    // Valid positive integer submits cleanly.
    await user.clear(taxUserIdInput);
    await user.type(taxUserIdInput, '4101');
    await user.click(screen.getByRole('button', { name: 'Send Invitation' }));

    expect(mocks.users.create).toHaveBeenCalledWith({
      email: 'new-tax@example.test',
      name: 'New Tax Staff',
      role: 'tax_only',
      tax_role: 'admin',
      tax_user_id: 4101,
      company_ids: [],
    });
  });

  it('submits dirty tax_role and tax_user_id atomically via usersApi.update with expected_updated_at', async () => {
    mocks.users.update.mockResolvedValue({
      data: {
        ...taxOnlyUser,
        active_tax_staff_access_grant: {
          ...taxOnlyUser.active_tax_staff_access_grant!,
          tax_role: 'employee',
          tax_user_id: 955,
          updated_at: '2026-12-06T00:05:00.000000Z',
        },
      },
    });

    const user = userEvent.setup();
    render(<Users />);

    await screen.findAllByText('Taylor Tax');
    const table = screen.getByRole('table');
    const row = within(table).getAllByRole('row').find((candidate) => within(candidate).queryByText('tax-only@example.test')) as HTMLElement;
    await user.click(within(row).getByRole('button', { name: 'Edit' }));

    const taxRoleSelect = within(table).getByRole('combobox', { name: 'Tax staff role' }) as HTMLSelectElement;
    const taxUserIdInput = within(table).getByLabelText('Tax User ID') as HTMLInputElement;
    expect(taxRoleSelect.value).toBe('admin');
    expect(taxUserIdInput.value).toBe('901');
    expect(
      within(table).getByText(
        'Changing this after the staff member has signed in to Cornerstone Tax requires an administrator to unlink their Tax account first.',
      ),
    ).toBeTruthy();

    // Invalid Tax User ID is refused before calling the API.
    await user.clear(taxUserIdInput);
    await user.type(taxUserIdInput, 'abc');
    await user.click(within(table).getByRole('button', { name: /Save/ }));
    expect(mocks.taxStaffAccessGrants.update).not.toHaveBeenCalled();
    expect(mocks.users.update).not.toHaveBeenCalled();

    // Update both tax_role and tax_user_id cleanly in one atomic usersApi.update call.
    await user.selectOptions(taxRoleSelect, 'employee');
    await user.clear(taxUserIdInput);
    await user.type(taxUserIdInput, '955');
    await user.click(within(table).getByRole('button', { name: /Save/ }));

    expect(mocks.users.update).toHaveBeenCalledWith(9, {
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
    const row = within(table).getAllByRole('row').find((candidate) => within(candidate).queryByText('tax-only@example.test')) as HTMLElement;
    await user.click(within(row).getByRole('button', { name: 'Edit' }));

    const nameInput = within(table).getByDisplayValue('Taylor Tax');
    await user.clear(nameInput);
    await user.type(nameInput, 'Taylor Updated');
    await user.click(within(table).getByRole('button', { name: /Save/ }));

    expect(mocks.users.update).toHaveBeenCalledWith(9, {
      name: 'Taylor Updated',
      role: 'tax_only',
      company_ids: [],
    });
  });

  it('routes server invalid_tax_user_id errors to the Tax User ID field on invite', async () => {
    mocks.users.create.mockRejectedValue(
      new ApiError(
        'Tax User ID must be a positive integer within the supported range.',
        422,
        undefined,
        { code: 'invalid_tax_user_id' },
      ),
    );

    const user = userEvent.setup();
    render(<Users />);

    await user.click(await screen.findByRole('button', { name: 'Invite User' }));
    await user.type(screen.getByLabelText('Email address'), 'overflow-tax@example.test');
    await user.selectOptions(screen.getByRole('combobox', { name: 'Role' }), 'tax_only');
    await user.type(screen.getByLabelText('Tax User ID'), '4101');
    await user.click(screen.getByRole('button', { name: 'Send Invitation' }));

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
    mocks.users.update
      .mockRejectedValueOnce(
        new ApiError(
          'Tax staff access grant was modified by another administrator. Refresh and try again.',
          409,
          undefined,
          { code: 'stale_tax_staff_access_grant' },
        ),
      )
      .mockResolvedValueOnce({
        data: {
          ...refreshedUser,
          active_tax_staff_access_grant: {
            ...refreshedUser.active_tax_staff_access_grant!,
            tax_role: 'admin',
          },
        },
      });

    const user = userEvent.setup();
    render(<Users />);

    await screen.findAllByText('Taylor Tax');
    const table = screen.getByRole('table');
    const row = within(table).getAllByRole('row').find((candidate) => within(candidate).queryByText('tax-only@example.test')) as HTMLElement;
    await user.click(within(row).getByRole('button', { name: 'Edit' }));

    const taxRoleSelect = within(table).getByRole('combobox', { name: 'Tax staff role' }) as HTMLSelectElement;
    await user.selectOptions(taxRoleSelect, 'employee');
    await user.click(within(table).getByRole('button', { name: /Save/ }));

    expect(
      await within(table).findByText(
        'Tax staff access grant was modified by another administrator. The latest values have been loaded—review them and save again.',
      ),
    ).toBeTruthy();
    expect((within(table).getByRole('combobox', { name: 'Tax staff role' }) as HTMLSelectElement).value).toBe('employee');
    expect((within(table).getByLabelText('Tax User ID') as HTMLInputElement).value).toBe('977');

    // Review and save again with the refreshed snapshot timestamp.
    await user.selectOptions(within(table).getByRole('combobox', { name: 'Tax staff role' }), 'admin');
    await user.click(within(table).getByRole('button', { name: /Save/ }));

    expect(mocks.users.update).toHaveBeenNthCalledWith(2, 9, {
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
});
