// @vitest-environment jsdom

import { cleanup, render as rtlRender, screen, waitFor, within, type RenderOptions } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import type { ReactNode } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { CompanyListItem } from '@/services/api';
import { Users } from './Users';
import { FeedbackProvider } from '@/components/ui/action-feedback';
const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions): ReturnType<typeof rtlRender> => rtlRender(ui, { wrapper: FeedbackProvider, ...options });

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

async function openInvite() {
  const user = userEvent.setup();
  render(<Users />);
  await user.click(await screen.findByRole('button', { name: 'Invite user' }));
  return user;
}

function describedBy(element: HTMLElement): string {
  const id = element.getAttribute('aria-describedby');
  return id ? document.getElementById(id)?.textContent ?? '' : '';
}

describe('Invite User field errors', () => {
  it('labels every field and shows a missing email under the field without sending', async () => {
    const user = await openInvite();
    const email = screen.getByLabelText('Email address');
    expect(screen.getByLabelText('Name (optional)')).toBeTruthy();
    expect(screen.getByRole('combobox', { name: 'Role' })).toBeTruthy();

    await user.click(screen.getByRole('button', { name: /Send invitation/ }));

    expect(email.getAttribute('aria-invalid')).toBe('true');
    expect(describedBy(email)).toBe('Enter the email address to send the invitation to.');
    expect(document.activeElement).toBe(email);
    expect(screen.queryByText(/What to do/)).toBeNull();
    expect(apiMocks.users.create).not.toHaveBeenCalled();

    await user.type(email, 'not-an-email');
    expect(email.getAttribute('aria-invalid')).toBe('false');
    await user.click(screen.getByRole('button', { name: /Send invitation/ }));
    expect(describedBy(email)).toBe('Enter a full email address, like name@example.com.');
  });

  it('requires a client for a client portal user before sending', async () => {
    apiMocks.users.create.mockResolvedValue({ data: { id: 9 }, invitation_delivery_status: 'queued', invitation_sent: false });
    const user = await openInvite();
    await user.type(screen.getByLabelText('Email address'), 'portal@example.test');
    await user.selectOptions(screen.getByRole('combobox', { name: 'Role' }), 'client');
    expect(screen.getByText('(choose at least one)')).toBeTruthy();

    await user.click(screen.getByRole('button', { name: /Send invitation/ }));
    expect((await screen.findByRole('alert')).textContent).toBe('Choose at least one company for this client login.');
    expect(apiMocks.users.create).not.toHaveBeenCalled();

    await user.click(await screen.findByRole('checkbox', { name: /Sample Bakery/ }));
    expect(screen.queryByText('Choose at least one company for this client login.')).toBeNull();
    await user.click(screen.getByRole('button', { name: /Send invitation/ }));
    await waitFor(() => expect(apiMocks.users.create).toHaveBeenCalledExactlyOnceWith({
      email: 'portal@example.test', name: 'portal', role: 'client', client_access_level: 'manager', company_ids: [1],
    }));
    expect((await screen.findByRole('status')).textContent).toMatch(/Account created\./);
  });

  it('clears a search and filter that would hide the new person', async () => {
    const before = { id: 41, name: 'Mina Example', email: 'mina@example.test', role: 'client', active: true, assigned_companies: [] } as never;
    const invited = { id: 42, name: null, email: 'newhire@example.test', role: 'accountant', active: true, assigned_companies: [] } as never;
    apiMocks.users.list.mockResolvedValue({ data: [before] });
    apiMocks.users.create.mockResolvedValue({ data: invited, invitation_delivery_status: 'queued', invitation_sent: false });
    const user = await openInvite();
    await user.type(screen.getByRole('searchbox', { name: 'Find a person' }), 'mina');
    await user.click(screen.getByRole('button', { name: /^Client logins/ }));
    apiMocks.users.list.mockResolvedValue({ data: [before, invited] });
    await user.type(screen.getByLabelText('Email address'), 'newhire@example.test');
    await user.click(screen.getByRole('button', { name: /Send invitation/ }));
    await waitFor(() => expect(document.getElementById('user-row-42')).toBeTruthy());
    expect((screen.getByRole('searchbox', { name: 'Find a person' }) as HTMLInputElement).value).toBe('');

    // A person with no name yet opens with an empty name, not a broken box.
    await user.click(within(document.getElementById('user-row-42')!).getByRole('button', { name: 'Edit' }));
    expect(screen.getAllByDisplayValue('').length).toBeGreaterThan(0);
  });

  it('puts server refusals that name a field under that field', async () => {
    apiMocks.users.create.mockRejectedValueOnce(new ApiError('Email has already been taken', 422, undefined, { error: ['Email has already been taken'] }));
    const user = await openInvite();
    const email = screen.getByLabelText('Email address');
    await user.type(email, 'taken@example.test');
    await user.click(screen.getByRole('button', { name: /Send invitation/ }));

    await waitFor(() => expect(describedBy(email)).toBe('This email can’t be invited right now. Try another email or contact support.'));
    expect(screen.queryByText('Email has already been taken')).toBeNull();
    expect(document.activeElement).toBe(email);
  });

  it('names the person in this firm who has the email and shows them in the list', async () => {
    const existing = { id: 41, name: 'Mina Cruz', email: 'mina@example.test', role: 'client', active: true } as never;
    apiMocks.users.list.mockResolvedValue({ data: [existing] });
    apiMocks.users.create.mockRejectedValueOnce(new ApiError('Mina Cruz already has a login with this email.', 422, undefined, {
      error: 'Mina Cruz already has a login with this email.', code: 'email_in_use',
      existing_user: { id: 41, name: 'Mina Cruz', email: 'mina@example.test' },
    }));
    const user = await openInvite();
    const email = screen.getByLabelText('Email address');
    await user.type(email, 'mina@example.test');
    await user.click(screen.getByRole('button', { name: /Send invitation/ }));

    await waitFor(() => expect(describedBy(email)).toBe('Mina Cruz already has a login with this email.'));
    expect(document.activeElement).toBe(email);
    await user.click(screen.getByRole('button', { name: 'Show Mina Cruz in the list' }));
    await waitFor(() => expect(document.activeElement?.id).toMatch(/^user-(row|card)-41$/));
  });

  it('refreshes the list once for a person who isn’t in it, then says so plainly', async () => {
    apiMocks.users.list.mockImplementation(() => Promise.resolve({ data: [] }));
    apiMocks.users.create.mockRejectedValueOnce(new ApiError('Mina Cruz already has a login with this email.', 422, undefined, {
      error: 'Mina Cruz already has a login with this email.', code: 'email_in_use',
      existing_user: { id: 41, name: 'Mina Cruz', email: 'mina@example.test' },
    }));
    const user = await openInvite();
    await user.type(screen.getByLabelText('Email address'), 'mina@example.test');
    await user.click(screen.getByRole('button', { name: /Send invitation/ }));
    const listCalls = apiMocks.users.list.mock.calls.length;

    await user.click(await screen.findByRole('button', { name: 'Show Mina Cruz in the list' }));

    const note = await screen.findByText('Mina Cruz isn’t in the list on this page, so there’s no one to show. Reload the page to check again.');
    expect(note.getAttribute('role')).toBe('status');
    expect(apiMocks.users.list.mock.calls.length).toBe(listCalls + 1);
  });

  it('shows a person after the one refresh brings them in', async () => {
    const existing = { id: 41, name: 'Mina Cruz', email: 'mina@example.test', role: 'client', active: true };
    apiMocks.users.list.mockResolvedValueOnce({ data: [] }).mockImplementation(() => Promise.resolve({ data: [{ ...existing }] }));
    apiMocks.users.create.mockRejectedValueOnce(new ApiError('Mina Cruz already has a login with this email.', 422, undefined, {
      error: 'Mina Cruz already has a login with this email.', code: 'email_in_use',
      existing_user: { id: 41, name: 'Mina Cruz', email: 'mina@example.test' },
    }));
    const user = await openInvite();
    await user.type(screen.getByLabelText('Email address'), 'mina@example.test');
    await user.click(screen.getByRole('button', { name: /Send invitation/ }));
    await user.click(await screen.findByRole('button', { name: 'Show Mina Cruz in the list' }));

    await waitFor(() => expect(document.activeElement?.id).toMatch(/^user-(row|card)-41$/));
    expect(screen.queryByText(/isn’t in the list on this page/)).toBeNull();
  });

  it('forgets an earlier match when the invite form is cancelled and opened again', async () => {
    apiMocks.users.create.mockRejectedValueOnce(new ApiError('Mina Cruz already has a login with this email.', 422, undefined, {
      error: 'Mina Cruz already has a login with this email.', code: 'email_in_use',
      existing_user: { id: 41, name: 'Mina Cruz', email: 'mina@example.test' },
    }));
    const user = await openInvite();
    await user.type(screen.getByLabelText('Email address'), 'mina@example.test');
    await user.click(screen.getByRole('button', { name: /Send invitation/ }));
    await screen.findByRole('button', { name: 'Show Mina Cruz in the list' });

    await user.click(screen.getByRole('button', { name: 'Cancel' }));
    await user.click(await screen.findByRole('button', { name: 'Invite user' }));
    expect(screen.queryByRole('button', { name: /in the list$/ })).toBeNull();
  });

  it('moves to the person once per press, and a list refresh leaves focus alone', async () => {
    const existing = { id: 41, name: 'Mina Cruz', email: 'mina@example.test', role: 'client', active: true };
    // A fresh list each time, as the server sends.
    apiMocks.users.list.mockImplementation(() => Promise.resolve({ data: [{ ...existing }] }));
    const clash = () => new ApiError('Mina Cruz already has a login with this email.', 422, undefined, {
      error: 'Mina Cruz already has a login with this email.', code: 'email_in_use',
      existing_user: { id: 41, name: 'Mina Cruz', email: 'mina@example.test' },
    });
    apiMocks.users.create
      .mockRejectedValueOnce(clash())
      .mockRejectedValueOnce(clash())
      .mockResolvedValueOnce({ data: { id: 60, name: 'New Person', email: 'new@example.test', role: 'accountant', active: true }, invitation_delivery_status: 'queued', invitation_sent: false });
    const user = await openInvite();
    const email = screen.getByLabelText('Email address');
    await user.type(email, 'mina@example.test');
    const isRow = (): boolean => /^user-(row|card)-41$/.test(document.activeElement?.id ?? '');

    await user.click(screen.getByRole('button', { name: /Send invitation/ }));
    await user.click(await screen.findByRole('button', { name: 'Show Mina Cruz in the list' }));
    await waitFor(() => expect(isRow()).toBe(true));

    // Pressed again after another answer: it moves again.
    await user.click(screen.getByRole('button', { name: /Send invitation/ }));
    await waitFor(() => expect(document.activeElement).toBe(email));
    await user.click(await screen.findByRole('button', { name: 'Show Mina Cruz in the list' }));
    await waitFor(() => expect(isRow()).toBe(true));

    // A successful invite refreshes the list; focus isn't pulled back to Mina.
    await user.clear(email);
    await user.type(email, 'new@example.test');
    const listCalls = apiMocks.users.list.mock.calls.length;
    await user.click(screen.getByRole('button', { name: /Send invitation/ }));
    await waitFor(() => expect(apiMocks.users.list.mock.calls.length).toBeGreaterThan(listCalls));
    await new Promise((resolve) => setTimeout(resolve, 50));
    expect(isRow()).toBe(false);
  });

  it('gives the same neutral answer for an email used in another firm', async () => {
    apiMocks.users.create.mockRejectedValueOnce(new ApiError('x', 422, undefined, {
      error: 'This email can’t be invited right now. Try another email or contact support.', code: 'email_unavailable',
    }));
    const user = await openInvite();
    const email = screen.getByLabelText('Email address');
    await user.type(email, 'elsewhere@example.test');
    await user.click(screen.getByRole('button', { name: /Send invitation/ }));

    await waitFor(() => expect(describedBy(email)).toBe('This email can’t be invited right now. Try another email or contact support.'));
    expect(screen.queryByRole('button', { name: /in the list$/ })).toBeNull();
  });
});

describe('Invite email that never went out', () => {
  it('says the email was skipped, not queued, and offers a retry', async () => {
    apiMocks.users.create.mockResolvedValue({
      data: { id: 9, email: 'new@example.test', name: 'New Person', role: 'accountant', invitation_pending: true },
      invitation_delivery_status: 'skipped', invitation_sent: false,
      invitation_error: "Email delivery isn't set up on this server, so no invitation email was sent",
    });
    const user = await openInvite();
    await user.type(screen.getByLabelText('Email address'), 'new@example.test');
    await user.click(screen.getByRole('button', { name: /Send invitation/ }));

    expect((await screen.findAllByText(/cannot sign in yet because no invitation was sent/)).length).toBeGreaterThan(0);
    expect(screen.getAllByText(/Email delivery isn't set up on this server/).length).toBeGreaterThan(0);
    expect(screen.getByRole('button', { name: 'Retry invitation' })).toBeTruthy();
    expect(screen.queryByText(/queued/i)).toBeNull();
  });

  it.each(['skipped', 'failed'])('marks a pending login whose invite email was %s in the list', async (status) => {
    apiMocks.users.list.mockResolvedValue({ data: [
      { id: 4, email: 'pending@example.test', name: 'Pending Person', role: 'manager', active: true, invitation_pending: true, invite_email_status: status },
      { id: 5, email: 'queued@example.test', name: 'Queued Person', role: 'manager', active: true, invitation_pending: true, invite_email_status: 'queued' },
    ] });
    render(<Users />);

    expect((await screen.findAllByText('Invite email not sent')).length).toBeGreaterThan(0);
    // Desktop table and phone cards each show the one affected login.
    for (const badge of screen.getAllByText('Invite email not sent')) {
      expect(badge.closest('tr, li, article, [data-user-row]')?.textContent ?? badge.parentElement?.parentElement?.textContent).toContain('Pending Person');
    }
  });

  it('shows one status per login: Invited until they accept, then Active', async () => {
    apiMocks.users.list.mockResolvedValue({ data: [
      { id: 4, email: 'owner@example.test', name: 'Restaurant Owner', role: 'client', active: true, invitation_pending: true, invite_email_status: 'sent' },
      { id: 5, email: 'admin@example.test', name: 'Payroll Admin', role: 'admin', active: true, invitation_pending: false },
    ] });
    render(<Users />);

    const invited = await screen.findAllByText('Invited');
    for (const badge of invited) {
      const status = badge.parentElement?.parentElement as HTMLElement;
      expect(status.textContent).not.toContain('Active');
      expect(status.textContent).not.toContain('Pending invite');
    }
    expect(screen.getAllByText('Active').length).toBeGreaterThan(0);
    expect(screen.queryByText('Pending invite')).toBeNull();
  });

  it.each(['sent', 'failed'])('shows only Inactive for a turned-off login with an unaccepted invite (email %s)', async (status) => {
    apiMocks.users.list.mockResolvedValue({ data: [
      { id: 4, email: 'former@example.test', name: 'Former Manager', role: 'manager', active: false, invitation_pending: true, invite_email_status: status },
    ] });
    render(<Users />);

    expect((await screen.findAllByText('Inactive')).length).toBeGreaterThan(0);
    expect(screen.queryByText('Invited')).toBeNull();
    expect(screen.queryByText('Invite email not sent')).toBeNull();
  });
});
