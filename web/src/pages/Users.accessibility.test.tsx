// @vitest-environment jsdom

import { cleanup, render as rtlRender, screen, waitFor, within, type RenderOptions } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import type { ReactNode } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { User } from '@/types';
import { Users } from './Users';
import { FeedbackProvider } from '@/components/ui/action-feedback';
const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions): ReturnType<typeof rtlRender> => rtlRender(ui, { wrapper: FeedbackProvider, ...options });

const apiMocks = vi.hoisted(() => ({
  users: {
    list: vi.fn(), create: vi.fn(), update: vi.fn(), delete: vi.fn(),
    activate: vi.fn(), deactivate: vi.fn(), resendInvitation: vi.fn(),
    lookupClerkId: vi.fn(), bindClerkId: vi.fn(),
  },
  companies: { list: vi.fn() },
  assignments: { list: vi.fn(), updateClientManagement: vi.fn() },
  auditLogs: { list: vi.fn() },
}));

vi.mock('@/services/api', () => ({
  usersApi: apiMocks.users,
  taxStaffAccessGrantsApi: { update: vi.fn() },
  companiesApi: apiMocks.companies,
  companyAssignmentsApi: apiMocks.assignments,
  auditLogsApi: apiMocks.auditLogs,
  ApiError: class ApiError extends Error {},
}));
vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ user: { id: 1, role: 'admin' } }),
}));
vi.mock('@/components/layout/Header', () => ({
  Header: ({ actions }: { actions?: ReactNode }) => <header>{actions}</header>,
}));

const originalUser: User = {
  id: 2,
  name: 'Ari Ledger',
  email: 'ari-ledger@example.invalid',
  role: 'accountant',
  active: true,
  assigned_company_ids: [1, 2],
  assigned_companies: [{ id: 1, name: 'Operator QA Live Client' }, { id: 2, name: 'Operator QA Sandbox', test_workspace: true, workspace_access_level: 'operator' }],
  created_at: '2026-10-14T00:00:00Z',
  updated_at: '2026-10-14T00:00:00Z',
};
const savedUser: User = { ...originalUser, name: 'Ari Verified', role: 'manager' };

type Presentation = 'mobile' | 'desktop';

// Both responsive branches exist in JSDOM; select the real controls in each
// presentation without pretending that JSDOM verifies viewport visibility.
function inPresentation(elements: HTMLElement[], presentation: Presentation): HTMLElement {
  const element = elements.find((candidate) => Boolean(candidate.closest('table')) === (presentation === 'desktop'));
  if (!element) throw new Error(`Named control missing from ${presentation} presentation`);
  return element;
}

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

beforeEach(() => {
  vi.resetAllMocks();
  apiMocks.users.list.mockResolvedValue({ data: [originalUser] });
  apiMocks.assignments.list.mockResolvedValue({ data: [{ id: 40, user_id: 2, company_id: 1, company_name: 'Operator QA Live Client', client_management: true }] });
  apiMocks.companies.list.mockResolvedValue({ companies: [
    { id: 1, name: 'Operator QA Live Client', active_employees: 5, payroll_environment: 'live' },
    { id: 2, name: 'Operator QA Sandbox', active_employees: 5, payroll_environment: 'migration_rehearsal', test_workspace: true },
  ] });
});

describe('Users accessible account controls', () => {
  it('keeps Edit and Resend on a phone card and puts the rarer actions under More, by name and keyboard', async () => {
    const user = userEvent.setup();
    apiMocks.users.list.mockResolvedValue({ data: [{ ...originalUser, invitation_pending: true, can_reset_two_step: true }] });
    render(<Users />);
    const more = inPresentation(await screen.findAllByLabelText('More actions for Ari Ledger'), 'mobile');
    const menu = more.closest('details') as HTMLDetailsElement;
    const card = menu.parentElement as HTMLElement;
    // Only the common actions sit outside More.
    const outside = Array.from(card.children).filter(child => child !== menu).map(child => child.textContent?.trim());
    expect(outside).toEqual(['Edit', 'Resend']);
    for (const name of ['Activity', 'Client management', 'Reset two-step sign-in', 'Deactivate', 'Delete user Ari Ledger (ari-ledger@example.invalid)']) {
      expect(within(menu).getByRole('button', { name, hidden: true })).toBeTruthy();
    }
    expect(menu.open).toBe(false);
    // JSDOM doesn't open <details> from the keyboard; the browser spec checks Enter.
    await user.click(more);
    expect(menu.open).toBe(true);
    more.focus();
    await user.keyboard('{Escape}');
    expect(menu.open).toBe(false);
    expect(document.activeElement).toBe(more);
    // The desktop row works the same way: nothing that takes a login away is one stray click from Edit.
    const row = inPresentation(screen.getAllByRole('button', { name: 'Edit' }), 'desktop').parentElement as HTMLElement;
    expect(Array.from(row.children).filter(child => child.tagName !== 'DETAILS').map(child => child.textContent?.trim())).toEqual(['Edit', 'Resend']);
    const remove = inPresentation(screen.getAllByRole('button', { name: /^Delete user Ari Ledger/, hidden: true }), 'desktop');
    expect(remove.closest('details')).toBeTruthy();
  });

  it('closes Activity before More, one Escape at a time, with focus in and back out', async () => {
    const user = userEvent.setup();
    apiMocks.auditLogs.list.mockResolvedValue({ data: [], meta: { current_page: 1, total_pages: 1 } });
    render(<Users />);
    const more = inPresentation(await screen.findAllByLabelText('More actions for Ari Ledger'), 'mobile');
    const menu = more.closest('details') as HTMLDetailsElement;
    await user.click(more);
    const activity = within(menu).getByRole('button', { name: 'Activity' });
    await user.click(activity);
    const panel = await screen.findByRole('dialog', { name: 'Activity for Ari Ledger' });
    await waitFor(() => expect(panel.contains(document.activeElement)).toBe(true));
    // The app's Dialog makes the page behind inert, so Tab stays in the panel.
    expect(menu.closest('[inert]')).toBeTruthy();
    expect(panel.closest('[inert]')).toBeNull();
    await user.keyboard('{Escape}');
    await waitFor(() => expect(screen.queryByRole('dialog', { name: 'Activity for Ari Ledger' })).toBeNull());
    expect(menu.open).toBe(true);
    expect(document.activeElement).toBe(activity);
    await user.keyboard('{Escape}');
    expect(menu.open).toBe(false);
    expect(document.activeElement).toBe(more);
  });

  it('finds a person by name, email, role or client, filters by kind of login, and says when nobody matches', async () => {
    const user = userEvent.setup();
    apiMocks.users.list.mockResolvedValue({ data: [
      originalUser,
      { ...originalUser, id: 3, name: 'Owner Example', email: 'owner@example.invalid', role: 'org_admin', assigned_companies: [] },
      { ...originalUser, id: 4, name: 'Cafe Example', email: 'cafe@example.invalid', role: 'client', assigned_companies: [{ id: 1, name: 'Operator QA Live Client' }] },
    ] });
    render(<Users />);
    const rows = () => within(screen.getByRole('table')).getAllByRole('button', { name: 'Edit' }).length;
    await screen.findByRole('table');
    expect(rows()).toBe(3);
    // An administrator's row says they see everyone, instead of showing no clients.
    expect(within(document.getElementById('user-row-3')!).getByText('All clients')).toBeTruthy();

    await user.type(screen.getByRole('searchbox', { name: 'Find a person' }), 'live client');
    expect(rows()).toBe(2);
    expect(screen.getByRole('button', { name: /^Everyone\s*2$/ })).toBeTruthy();
    await user.click(screen.getByRole('button', { name: /^Client logins\s*1$/ }));
    expect(rows()).toBe(1);
    expect(document.getElementById('user-row-4')).toBeTruthy();
    await user.type(screen.getByRole('searchbox', { name: 'Find a person' }), ' nobody');
    expect(screen.queryByRole('table')).toBeNull();
    await user.click(screen.getByRole('button', { name: 'Show everyone' }));
    expect(rows()).toBe(3);
  });

  it('searches a long client list and keeps clients picked while it is narrowed', async () => {
    const user = userEvent.setup();
    apiMocks.companies.list.mockResolvedValue({ companies: Array.from({ length: 12 }, (_, index) => ({ id: index + 1, name: `Example Client ${index + 1}`, active_employees: 1, payroll_environment: 'live' })) });
    apiMocks.users.update.mockResolvedValue({ data: originalUser });
    render(<Users />);
    await user.click(inPresentation(await screen.findAllByRole('button', { name: 'Edit' }), 'desktop'));
    const dialog = within(screen.getByRole('dialog', { name: 'Edit access for Ari Ledger' }));
    await user.type(await dialog.findByRole('searchbox', { name: 'Find a client' }), 'client 12');
    expect(dialog.getAllByRole('checkbox')).toHaveLength(1);
    await user.click(dialog.getByRole('checkbox', { name: /Example Client 12/ }));
    expect(dialog.getByText('3 selected')).toBeTruthy();
    await user.click(dialog.getByRole('button', { name: 'Save' }));
    await waitFor(() => expect(apiMocks.users.update).toHaveBeenCalledWith(2, expect.objectContaining({ company_ids: [1, 2, 12] })));
  });

  it('marks a legacy admin account in both the phone and desktop lists', async () => {
    apiMocks.users.list.mockResolvedValue({ data: [{ ...originalUser, id: 3, name: 'Legacy Admin', email: 'legacy-admin@example.invalid', role: 'admin' }, originalUser] });
    render(<Users />);

    const labels = await screen.findAllByText('Organization Admin (legacy)');
    expect(labels.some((label) => Boolean(label.closest('table')))).toBe(true);
    expect(labels.some((label) => !label.closest('table'))).toBe(true);
    expect(screen.getAllByText('Accountant').length).toBeGreaterThanOrEqual(2);
  });

  it('shows last activity in Guam time in both layouts and the desktop tooltip', async () => {
    apiMocks.users.list.mockResolvedValue({
      data: [{ ...originalUser, last_active_at: '2026-11-20T14:38:52Z' }],
    });
    render(<Users />);

    const labels = await screen.findAllByText('Nov 21, 2026, 12:38 AM Guam time');
    expect(inPresentation(labels, 'mobile')).toBeTruthy();
    expect(inPresentation(labels, 'desktop').title).toBe('Nov 21, 2026, 12:38:52 AM Guam time');
  });

  it.each(['mobile', 'desktop'] as const)('cancels named edits and saves the intended user and assignments in the %s presentation', async (presentation) => {
    const user = userEvent.setup();
    apiMocks.users.list.mockResolvedValueOnce({ data: [originalUser] }).mockResolvedValue({ data: [savedUser] });
    apiMocks.users.update.mockResolvedValue({ data: savedUser });
    render(<Users />);

    const edit = inPresentation(await screen.findAllByRole('button', { name: 'Edit' }), presentation);
    await user.click(edit);
    const panel = screen.getByRole('dialog', { name: 'Edit access for Ari Ledger' });
    expect(panel.closest('table')).toBeNull();
    const dialog = within(panel);
    const name = dialog.getByRole('textbox', { name: 'Name' });
    const role = dialog.getByRole('combobox', { name: 'Role' });
    await waitFor(() => expect(panel.contains(document.activeElement)).toBe(true));
    await user.clear(name);
    await user.type(name, 'Unsaved name');
    await user.selectOptions(role, 'client');
    await user.click(dialog.getByRole('button', { name: 'Cancel' }));
    expect(apiMocks.users.update).not.toHaveBeenCalled();
    expect(screen.queryByRole('textbox', { name: 'Name' })).toBeNull();
    expect(document.activeElement).toBe(edit);

    await user.click(edit);
    const reopened = within(screen.getByRole('dialog', { name: 'Edit access for Ari Ledger' }));
    const restoredName = reopened.getByRole('textbox', { name: 'Name' }) as HTMLInputElement;
    const restoredRole = reopened.getByRole('combobox', { name: 'Role' }) as HTMLSelectElement;
    expect(restoredName.value).toBe('Ari Ledger');
    expect(restoredRole.value).toBe('accountant');
    await user.clear(restoredName);
    await user.type(restoredName, 'Ari Verified');
    await user.selectOptions(restoredRole, 'manager');
    await user.click(reopened.getByRole('button', { name: 'Save' }));
    await waitFor(() => expect(apiMocks.users.update).toHaveBeenCalledExactlyOnceWith(2, {
      name: 'Ari Verified', role: 'manager', company_ids: [1, 2],
    }));
    expect(apiMocks.assignments.updateClientManagement).not.toHaveBeenCalled();
    await screen.findAllByText('Ari Verified');
    expect(screen.queryByRole('textbox', { name: 'Name' })).toBeNull();
    expect(document.activeElement).toBe(edit);
  }, 15000);

  it('lets an administrator choose the invitation role by name and cancel without creating a user', async () => {
    const user = userEvent.setup();
    render(<Users />);
    await user.click(screen.getByRole('button', { name: 'Invite user' }));
    const role = screen.getByRole('combobox', { name: 'Role' }) as HTMLSelectElement;
    await user.selectOptions(role, 'manager');
    expect(role.value).toBe('manager');
    await user.click(screen.getByRole('button', { name: 'Cancel' }));
    expect(screen.queryByRole('combobox', { name: 'Role' })).toBeNull();
    expect(apiMocks.users.create).not.toHaveBeenCalled();
  });

  it.each(['mobile', 'desktop'] as const)('identifies the deletion target and preserves confirmation cancellation in the %s presentation', async (presentation) => {
    const user = userEvent.setup();
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
    render(<Users />);
    await user.click(inPresentation(await screen.findAllByRole('button', { name: 'Delete user Ari Ledger (ari-ledger@example.invalid)' }), presentation));
    expect(confirm).toHaveBeenCalledExactlyOnceWith('Are you sure you want to delete Ari Ledger (ari-ledger@example.invalid)? This cannot be undone.');
    expect(apiMocks.users.delete).not.toHaveBeenCalled();
    expect(screen.getByRole('table')).toBeTruthy();
  });
  it.each(['mobile', 'desktop'] as const)('keeps client grants separate from ordinary profile Save in the %s presentation', async (presentation) => {
    const user = userEvent.setup();
    apiMocks.users.update.mockResolvedValue({ data: originalUser });
    render(<Users />);
    await user.click(inPresentation(await screen.findAllByRole('button', { name: 'Client management' }), presentation));
    await screen.findByRole('button', { name: 'Revoke Client management for Operator QA Live Client' });
    expect(screen.queryByRole('combobox', { name: 'Role' })).toBeNull();
    await user.click(screen.getByRole('button', { name: 'Close' }));
    await user.click(inPresentation(screen.getAllByRole('button', { name: 'Edit' }), presentation));
    await user.click(within(screen.getByRole('dialog', { name: 'Edit access for Ari Ledger' })).getByRole('button', { name: 'Save' }));
    await waitFor(() => expect(apiMocks.users.update).toHaveBeenCalledExactlyOnceWith(2, {
      name: 'Ari Ledger', role: 'accountant', company_ids: [1, 2],
    }));
    expect(apiMocks.assignments.updateClientManagement).not.toHaveBeenCalled();
    await user.click(inPresentation(await screen.findAllByRole('button', { name: 'Client management' }), presentation));
    await screen.findByRole('button', { name: 'Revoke Client management for Operator QA Live Client' });
  });

});


it('offers a separate practice login and prevents selecting real clients alongside it', async () => {
  apiMocks.companies.list.mockResolvedValue({ companies: [
    { id: 1, name: 'Real client', payroll_environment: 'live' },
    { id: 2, name: 'Practice client', payroll_environment: 'migration_rehearsal', test_workspace: true,
      test_workspace_purpose: 'sandbox', migration_rehearsal_status: 'ready' },
  ] });
  const user = userEvent.setup();
  render(<Users />);
  await user.click(await screen.findByRole('button', { name: 'Invite user' }));
  await user.selectOptions(screen.getByRole('combobox', { name: 'Role' }), 'client');
  await user.click(await screen.findByRole('checkbox', { name: /Real client/ }));
  await user.click(screen.getByRole('checkbox', { name: /Practice client/ }));
  expect((screen.getByRole('checkbox', { name: /Practice client/ }) as HTMLInputElement).checked).toBe(true);
  expect((screen.getByRole('checkbox', { name: /Real client/ }) as HTMLInputElement).checked).toBe(false);
  expect(screen.getByText(/This login cannot access real clients/)).toBeTruthy();
  await user.click(screen.getByRole('checkbox', { name: /Real client/ }));
  expect((screen.getByRole('checkbox', { name: /Practice client/ }) as HTMLInputElement).checked).toBe(false);
});


it('recovers an eligible pending login after the operator reviews and confirms a verified email', async () => {
  const pending = { ...originalUser, invitation_pending: true, can_recover_clerk_invitation: true };
  apiMocks.users.list.mockResolvedValue({ data: [
    pending,
    { ...pending, id: 3, name: 'Pending Org Admin', role: 'org_admin', can_recover_clerk_invitation: false },
  ] });
  apiMocks.users.lookupClerkId
    .mockRejectedValueOnce(new Error('Clerk user ID could not be verified'))
    .mockResolvedValue({ data: { id: 'user_recipient', name: 'Clerk Recipient', verified_emails: ['verified@example.test'] } });
  apiMocks.users.bindClerkId
    .mockRejectedValueOnce(new Error('This Clerk user ID is already bound'))
    .mockResolvedValue({ data: { ...pending, invitation_pending: false, can_recover_clerk_invitation: false } });
  const user = userEvent.setup();
  render(<Users />);

  const actions = await screen.findAllByRole('button', { name: 'Recover login' });
  expect(actions).toHaveLength(2);
  await user.click(inPresentation(actions, 'mobile'));
  const dialog = within(screen.getByRole('dialog', { name: 'Recover login for Ari Ledger' }));
  await user.type(dialog.getByRole('textbox', { name: 'Clerk user ID' }), 'user_recipient');
  await user.click(dialog.getByRole('button', { name: 'Look up account' }));
  await screen.findByText('Clerk user ID could not be verified');
  await user.click(dialog.getByRole('button', { name: 'Look up account' }));
  await dialog.findByText('Clerk Recipient');
  expect(apiMocks.users.lookupClerkId).toHaveBeenLastCalledWith(2, 'user_recipient');
  const bindButton = dialog.getByRole('button', { name: 'Bind account' }) as HTMLButtonElement;
  expect(bindButton.disabled).toBe(true);
  await user.click(dialog.getByRole('radio', { name: 'verified@example.test' }));
  await user.click(bindButton);
  await screen.findByText('This Clerk user ID is already bound');
  await user.click(bindButton);

  expect(apiMocks.users.bindClerkId).toHaveBeenLastCalledWith(2, {
    clerk_id: 'user_recipient', confirm_email: 'verified@example.test',
  });
  await screen.findByText('Clerk account linked for Ari Ledger.');
  expect(screen.queryByRole('dialog')).toBeNull();
  expect(screen.queryByRole('button', { name: 'Recover login' })).toBeNull();
});
