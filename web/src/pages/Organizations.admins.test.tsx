// @vitest-environment jsdom

import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import type { ReactNode } from 'react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { SUPPORT_SESSION_ACCESS_NOTE, setClerkImpersonating } from '@/lib/support-session';
import { Organizations } from './Organizations';

const api = vi.hoisted(() => ({
  list: vi.fn(),
  create: vi.fn(),
  createWithToken: vi.fn(),
  update: vi.fn(),
  createAdminUserWithToken: vi.fn(),
  updateAdminUserWithToken: vi.fn(),
  resendAdminInvitationWithToken: vi.fn(),
  deleteAdminUserWithToken: vi.fn(),
}));

vi.mock('@/services/api', () => ({
  ApiError: class ApiError extends Error {},
  organizationsApi: api,
}));
vi.mock('@/components/layout/Header', () => ({
  Header: ({ actions }: { actions?: ReactNode }) => <header>{actions}</header>,
}));

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });

const pendingFailedAdmin = {
  id: 101,
  email: 'pending-owner@demo.example',
  name: 'Pending Owner',
  role: 'org_admin' as const,
  active: true,
  invitation_status: 'pending',
  invitation_pending: true,
  invite_email_status: 'refused',
  platform_owner: false,
};

const acceptedAdmin = {
  id: 102,
  email: 'active-owner@demo.example',
  name: 'Active Owner',
  role: 'org_admin' as const,
  active: true,
  invitation_status: 'accepted',
  invitation_pending: false,
  invite_email_status: 'sent',
  platform_owner: false,
};

const demoOrg = {
  id: 9,
  name: 'Tax Practice Demo',
  slug: 'tax-practice-demo',
  status: 'active' as const,
  active: true,
  client_limit: 3,
  unlimited_clients: false,
  demo: true,
  companies_count: 1,
  active_companies_count: 1,
  users_count: 1,
  org_admins: [pendingFailedAdmin],
  created_at: '',
  updated_at: '',
};

beforeEach(() => {
  vi.clearAllMocks();
  api.list.mockResolvedValue({
    data: [demoOrg],
    meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 25 },
  });
});

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  setClerkImpersonating(false);
});

describe('Organizations admin management', () => {
  it('lists firms during Sign in as but offers no new firm or client move, and says why once', async () => {
    setClerkImpersonating(true);
    render(<MemoryRouter><Organizations /></MemoryRouter>);
    expect((await screen.findAllByText('Tax Practice Demo')).length).toBeGreaterThan(0);
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(screen.queryByRole('button', { name: /New Organization|Move existing client/ })).toBeNull();
  });

  it('shows each firm and its admins during Sign in as but no Edit, Add Admin, Resend, Activate, Deactivate or Remove', async () => {
    setClerkImpersonating(true);
    api.list.mockResolvedValue({
      data: [{ ...demoOrg, org_admins: [pendingFailedAdmin, acceptedAdmin, { ...acceptedAdmin, id: 103, name: 'Off Owner', active: false }] }],
      meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 25 },
    });
    render(<MemoryRouter><Organizations /></MemoryRouter>);

    // The table and the mobile cards both list every admin.
    expect((await screen.findAllByText('Active Owner')).length).toBeGreaterThan(0);
    expect(screen.getAllByText('Off Owner').length).toBeGreaterThan(0);
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(screen.queryByRole('button', {
      name: /^(Edit|Add Admin|Resend invite)$|^Edit |^Activate |^Deactivate |^Remove /,
    })).toBeNull();
  });

  it('offers Edit, Add Admin and each admin action in a normal session', async () => {
    api.list.mockResolvedValue({
      data: [{ ...demoOrg, org_admins: [pendingFailedAdmin, acceptedAdmin] }],
      meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 25 },
    });
    render(<MemoryRouter><Organizations /></MemoryRouter>);

    expect((await screen.findAllByRole('button', { name: 'Edit' })).length).toBeGreaterThan(0);
    expect(screen.getAllByRole('button', { name: 'Add Admin' }).length).toBeGreaterThan(0);
    expect(screen.getAllByRole('button', { name: /Resend invite/ }).length).toBeGreaterThan(0);
    expect(screen.getAllByRole('button', { name: 'Deactivate Active Owner' }).length).toBeGreaterThan(0);
    expect(screen.getAllByRole('button', { name: 'Remove Active Owner' }).length).toBeGreaterThan(0);
    expect(screen.queryByText(SUPPORT_SESSION_ACCESS_NOTE)).toBeNull();
  });

  it('shows Invite failed badge and resends a failed invite through step-up', async () => {
    api.resendAdminInvitationWithToken.mockResolvedValue(
      json(200, {
        data: { ...pendingFailedAdmin, invite_email_status: 'queued' },
        invitation_delivery_status: 'queued',
        invitation_sent: false,
      }),
    );

    const user = userEvent.setup();
    render(<MemoryRouter><Organizations /></MemoryRouter>);

    expect((await screen.findAllByText('Invite failed')).length).toBeGreaterThan(0);
    const resendButtons = screen.getAllByRole('button', { name: /Resend invite/i });
    await user.click(resendButtons[0]);

    expect(api.resendAdminInvitationWithToken).toHaveBeenCalledWith('', 9, 101);
    expect(
      (await screen.findAllByText('Invitation resent to pending-owner@demo.example. Invitation queued for email delivery.')).length,
    ).toBeGreaterThan(0);
  });

  it('shows full org-admin management inside Edit, blocks removing the last active admin, and edits pending name and email', async () => {
    api.updateAdminUserWithToken.mockResolvedValue(
      json(200, {
        data: { ...pendingFailedAdmin, name: 'Renamed Owner', email: 'fixed-owner@demo.example' },
        invitation_delivery_status: 'queued',
        invitation_sent: false,
      }),
    );

    const user = userEvent.setup();
    render(<MemoryRouter><Organizations /></MemoryRouter>);

    const editOrgButtons = await screen.findAllByRole('button', { name: 'Edit' });
    await user.click(editOrgButtons[0]);

    expect((await screen.findAllByRole('heading', { name: 'Organization Admins' })).length).toBeGreaterThan(0);

    const removeButtons = screen.getAllByRole('button', { name: 'Remove Pending Owner' });
    expect((removeButtons[0] as HTMLButtonElement).disabled).toBe(true);

    const editAdminButtons = screen.getAllByRole('button', { name: 'Edit Pending Owner' });
    await user.click(editAdminButtons[0]);

    const nameInput = screen.getAllByLabelText('Admin name *')[0] as HTMLInputElement;
    const emailInput = screen.getAllByLabelText('Admin email *')[0] as HTMLInputElement;
    expect(emailInput.disabled).toBe(false);

    await user.clear(nameInput);
    await user.type(nameInput, 'Renamed Owner');
    await user.clear(emailInput);
    await user.type(emailInput, 'fixed-owner@demo.example');
    await user.click(screen.getAllByRole('button', { name: 'Save Admin' })[0]);

    expect(api.updateAdminUserWithToken).toHaveBeenCalledWith('', 9, 101, {
      name: 'Renamed Owner',
      email: 'fixed-owner@demo.example',
    });
    expect(
      (await screen.findAllByText('Organization admin updated. Invitation queued for email delivery.')).length,
    ).toBeGreaterThan(0);
  });

  it('locks email for accepted admins and allows removing an admin when two active admins exist', async () => {
    api.list.mockResolvedValue({
      data: [{ ...demoOrg, org_admins: [pendingFailedAdmin, acceptedAdmin] }],
      meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 25 },
    });
    api.deleteAdminUserWithToken.mockResolvedValue(json(200, { removed_mode: 'deleted', deleted_user_id: 101 }));
    vi.spyOn(window, 'confirm').mockReturnValue(true);

    const user = userEvent.setup();
    render(<MemoryRouter><Organizations /></MemoryRouter>);

    const editAcceptedButtons = await screen.findAllByRole('button', { name: 'Edit Active Owner' });
    await user.click(editAcceptedButtons[0]);
    const emailInput = screen.getAllByLabelText('Admin email *')[0] as HTMLInputElement;
    expect(emailInput.disabled).toBe(true);

    const removeButtons = screen.getAllByRole('button', { name: 'Remove Pending Owner' });
    expect((removeButtons[0] as HTMLButtonElement).disabled).toBe(false);
    await user.click(removeButtons[0]);

    expect(api.deleteAdminUserWithToken).toHaveBeenCalledWith('', 9, 101);
    expect((await screen.findAllByText('Removed pending-owner@demo.example.')).length).toBeGreaterThan(0);
  });

  it('adds another organization admin through the step-up endpoint', async () => {
    api.createAdminUserWithToken.mockResolvedValue(
      json(201, {
        data: { ...pendingFailedAdmin, id: 103, email: 'second@demo.example', name: 'Second Owner' },
        invitation_delivery_status: 'queued',
        invitation_sent: false,
      }),
    );

    const user = userEvent.setup();
    render(<MemoryRouter><Organizations /></MemoryRouter>);

    await user.click((await screen.findAllByRole('button', { name: 'Add Admin' }))[0]);
    await user.type(screen.getAllByLabelText('Admin email *')[0], 'second@demo.example');
    await user.type(screen.getAllByLabelText('Admin name (optional)')[0], 'Second Owner');
    await user.click(screen.getAllByRole('button', { name: 'Create Admin' })[0]);

    expect(api.createAdminUserWithToken).toHaveBeenCalledWith('', 9, {
      email: 'second@demo.example',
      name: 'Second Owner',
    });
    expect(
      (await screen.findAllByText('Organization admin created. Invitation queued for email delivery.')).length,
    ).toBeGreaterThan(0);
  });
});
