// @vitest-environment jsdom

import { act, cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { UserRole } from '@/types';
import { ApiError } from '@/services/api';
import { employeeAppRolloutApi, type EmployeeAppAccess } from '@/services/employee-app-rollout-api';
import { EmployeeAppPanel } from './EmployeeAppPanel';

const mocks = vi.hoisted(() => ({ get: vi.fn(), post: vi.fn() }));
const auth = vi.hoisted(() => ({ isClientViewer: false, user: { role: 'client' as UserRole } }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => auth }));
vi.mock('@/services/api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/api')>()),
  apiClient: { get: mocks.get, post: mocks.post },
}));

const employee: EmployeeAppAccess = {
  id: 5, name: 'Sample Worker', email: 'worker@example.test', enabled: true, status: 'invited',
  staff_actions: false, can_manage_invites: true, access_id: 10, invite_expires_at: '2099-06-30T09:00:00Z',
  invite_delivery: 'code', locked_until: null, former_access_until: null, reset_pending: false, can_invite: false,
};

function openPanel(access: EmployeeAppAccess, audience: 'client' | 'admin' = 'client') {
  mocks.get.mockResolvedValue({ data: access });
  const user = userEvent.setup();
  render(<MemoryRouter><EmployeeAppPanel companyId={1} companyName="Example Bakery" employeeId={5} audience={audience} /></MemoryRouter>);
  return user;
}

describe('Employee app panel', () => {
  afterEach(() => { cleanup(); vi.resetAllMocks(); vi.restoreAllMocks(); vi.unstubAllGlobals(); auth.isClientViewer = false; auth.user.role = 'client'; });

  it.each([
    ['org_admin', 'admin', true],
    ['super_admin', 'admin', true],
    ['accountant', 'admin', false],
    ['client', 'client', false],
  ] as const)('offers the existing sign-in helper to %s only when allowed', async (role, audience, allowed) => {
    auth.user.role = role;
    openPanel({ ...employee, status: 'active' }, audience);
    await screen.findByText('Active');
    const help = screen.queryByRole('link', { name: 'Sign-in help' });
    if (allowed) expect(help?.getAttribute('href')).toBe('/settings/users#sign-in-help');
    else expect(help).toBeNull();
  });

  it('lets a client manager unlock and turn off access, and sends resets and printed codes to Cornerstone', async () => {
    const manager = { ...employee, invite_delivery: 'email' as const, status: 'locked' as const, locked_until: '2099-06-30T09:00:00Z', can_unlock: true, can_revoke: true };
    const user = openPanel(manager);
    expect(await screen.findByRole('button', { name: 'Unlock sign-up' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Reset sign-up' })).toBeNull();
    expect(screen.getByText('If they need to start their sign-up over, ask Cornerstone to reset this sign-up.')).toBeTruthy();

    mocks.post.mockResolvedValueOnce({ data: { ...manager, status: 'invited', locked_until: null } });
    await user.click(screen.getByRole('button', { name: 'Unlock sign-up' }));
    await user.click(within(screen.getByRole('dialog', { name: 'Unlock sign-up' })).getByRole('button', { name: 'Unlock sign-up' }));
    expect(mocks.post).toHaveBeenCalledWith('/client/employees/5/employee_app/unlock',
      { access_id: 10, delivery: undefined, reason: undefined, confirm_same_person_email: false }, { companyId: 1 });
    expect(await screen.findByText('Sign-up unlocked.')).toBeTruthy();

    mocks.post.mockResolvedValue({ data: { ...manager, status: 'revoked' } });
    await user.click(screen.getByRole('button', { name: 'Turn off app access' }));
    const dialog = within(screen.getByRole('dialog', { name: 'Turn off app access' }));
    expect(dialog.getByText(/including their pay stubs and tax forms there.*You can invite them again later\./)).toBeTruthy();
    const confirm = dialog.getByRole('button', { name: 'Turn off app access' });
    expect(confirm).toHaveProperty('disabled', true);
    await user.type(dialog.getByRole('textbox', { name: 'Reason (required)' }), 'Left the restaurant');
    await user.click(confirm);
    expect(mocks.post).toHaveBeenCalledWith('/client/employees/5/employee_app/revoke',
      { access_id: 10, delivery: undefined, reason: 'Left the restaurant', confirm_same_person_email: false }, { companyId: 1 });
    expect(await screen.findByText('App access turned off.')).toBeTruthy();
  });

  it('tells a manager when only Cornerstone can give a signed-up employee their access back', async () => {
    const user = openPanel({ ...employee, status: 'active', invite_delivery: 'email', can_unlock: true, can_revoke: true, reinvite_needs_staff: true });
    await user.click(await screen.findByRole('button', { name: 'Turn off app access' }));
    const dialog = within(screen.getByRole('dialog', { name: 'Turn off app access' }));
    expect(dialog.getByText(/To give it back later, ask Cornerstone to invite them again\./)).toBeTruthy();
    expect(dialog.queryByText(/You can invite them again later/)).toBeNull();
  });

  it('tells a client manager to ask Cornerstone for a printed code when there is no email', async () => {
    openPanel({ ...employee, status: 'not_invited', access_id: null, email: null, can_invite: true, can_unlock: true, can_revoke: true });
    expect(await screen.findByText('No personal email? Ask Cornerstone for a printed code.')).toBeTruthy();
  });

  it('gives a client viewer no unlock or turn-off actions', async () => {
    auth.isClientViewer = true;
    openPanel({ ...employee, status: 'locked', locked_until: '2099-06-30T09:00:00Z', can_manage_invites: false, can_unlock: false, can_revoke: false });
    expect(await screen.findByText(/A manager on your team can unlock it/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Unlock sign-up|Turn off app access|Reset sign-up/ })).toBeNull();
  });

  it('explains why an invite cannot be sent while the company is off', async () => {
    openPanel({ ...employee, enabled: false, status: 'not_invited', can_invite: true });
    expect(await screen.findByText("The employee app isn't turned on for this company yet.")).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Invite' })).toBeNull();
  });

  it('keeps the code until Done, confirms closing before Print, and clears it after printing', async () => {
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
    const print = vi.spyOn(window, 'print').mockImplementation(() => {});
    const user = openPanel({ ...employee, staff_actions: true, can_print_codes: true }, 'admin');
    mocks.post.mockResolvedValue({
      data: employee,
      print: { name: employee.name, code: 'ABCDEFGHJK', url: 'https://employees.example.test/activate', expires_at: employee.invite_expires_at },
    });
    const resend = await screen.findByRole('button', { name: 'Resend invite' });
    await user.click(resend);
    await user.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Create code' }));

    const printView = await screen.findByRole('dialog', { name: 'Print sign-up code' });
    expect(within(printView).getByText('ABCDE-FGHJK')).toBeTruthy();
    expect(within(printView).getByText("You'll also set up two-step sign-in, so keep your phone with you.")).toBeTruthy();
    expect(mocks.post).toHaveBeenCalledWith('/admin/employees/5/employee_app/resend',
      { access_id: 10, delivery: 'code', confirm_same_person_email: false, reason: undefined }, { companyId: 1 });

    const backdrop = printView.closest('[data-dialog-portal]')?.querySelector('[data-dialog-backdrop]');
    expect(backdrop).toBeInstanceOf(HTMLElement);
    await user.click(backdrop as HTMLElement);
    await user.keyboard('{Escape}');
    expect(confirm).not.toHaveBeenCalled();
    expect(within(printView).getByText('ABCDE-FGHJK')).toBeTruthy();

    const done = within(printView).getByRole('button', { name: 'Done' });
    await user.click(done);
    expect(confirm).toHaveBeenCalledWith(expect.stringContaining('Close without printing?'));
    expect(within(printView).getByText('ABCDE-FGHJK')).toBeTruthy();

    await user.click(within(printView).getByRole('button', { name: 'Print code' }));
    expect(print).toHaveBeenCalledOnce();
    await user.click(done);
    expect(confirm).toHaveBeenCalledTimes(1);
    expect(screen.queryByText('ABCDE-FGHJK')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Turn off app access' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Reset sign-up' })).toBeNull();
  });

  it('shows a pending reset without offering an unavailable action while the app is off', async () => {
    openPanel({ ...employee, staff_actions: true, enabled: false, reset_pending: true }, 'admin');
    expect(await screen.findByText('Sign-up reset is waiting to finish.')).toBeTruthy();
    expect(screen.queryByText(/Choose Reset sign-up/)).toBeNull();
    expect(screen.queryByRole('button', { name: 'Reset sign-up' })).toBeNull();
  });

  it('tells the client to have the employee sign in when their account already exists', async () => {
    const user = openPanel(employee);
    const message = 'This person already created their account. Ask them to sign in to finish.';
    mocks.post.mockRejectedValue(new ApiError(message, 409, undefined, { code: 'sign_up_accepted' }));
    await user.click(await screen.findByRole('button', { name: 'Resend invite' }));
    const dialog = screen.getByRole('dialog');
    await user.click(within(dialog).getByRole('button', { name: 'Resend invite' }));
    expect(await within(dialog).findByRole('status')).toHaveProperty('textContent', message);
    expect(within(dialog).queryByRole('button', { name: 'Resend invite' })).toBeNull();
    await user.click(within(dialog).getByRole('button', { name: 'Done' }));
  });

  it('offers a client manager email invites to the address on file only, never a printed code', async () => {
    const user = openPanel({ ...employee, can_print_codes: false });
    mocks.post.mockResolvedValue({ data: employee, email_status: 'sent' });
    await user.click(await screen.findByRole('button', { name: 'Resend invite' }));
    const dialog = within(screen.getByRole('dialog'));
    expect(dialog.queryByRole('radio', { name: 'Printed code' })).toBeNull();
    expect(dialog.getByText('worker@example.test')).toBeTruthy();
    await user.click(dialog.getByRole('button', { name: 'Resend invite' }));
    expect(mocks.post).toHaveBeenCalledWith('/client/employees/5/employee_app/resend',
      { access_id: 10, delivery: 'email', confirm_same_person_email: false, reason: undefined }, { companyId: 1 });
    cleanup();

    const next = openPanel({ ...employee, email: null, status: 'not_invited', access_id: null, can_invite: true, can_print_codes: false });
    await next.click(await screen.findByRole('button', { name: 'Invite' }));
    const invite = within(screen.getByRole('dialog'));
    expect(invite.queryByRole('radio')).toBeNull();
    expect(invite.getByText(/The invite goes only to the email on file/)).toBeTruthy();
    expect(invite.getByRole('button', { name: 'Invite' })).toHaveProperty('disabled', true);
  });

  it('keeps staff printed-code delivery available', async () => {
    const user = openPanel({ ...employee, staff_actions: true, can_print_codes: true }, 'admin');
    await user.click(await screen.findByRole('button', { name: 'Resend invite' }));
    expect(within(screen.getByRole('dialog')).getByRole('radio', { name: 'Printed code' })).toBeTruthy();
  });

  it('shows a client viewer the status with a view-only note instead of invite or edit controls', async () => {
    auth.isClientViewer = true;
    openPanel({ ...employee, can_manage_invites: false, can_print_codes: false });
    expect(await screen.findByText('A manager at your company can do this.')).toBeTruthy();
    expect(screen.getByText('Invited')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Resend invite' })).toBeNull();
    expect(screen.queryByRole('link', { name: 'Edit contact details' })).toBeNull();
  });

  it('opens the page’s contact editor from Edit contact details when the page offers one', async () => {
    mocks.get.mockResolvedValue({ data: employee });
    const onEditContact = vi.fn();
    const user = userEvent.setup();
    render(<MemoryRouter><EmployeeAppPanel companyId={1} companyName="Example Bakery" employeeId={5} audience="client" onEditContact={onEditContact} /></MemoryRouter>);
    await user.click(await screen.findByRole('button', { name: 'Edit contact details' }));
    expect(onEditContact).toHaveBeenCalledTimes(1);
    expect(screen.queryByRole('link', { name: 'Edit contact details' })).toBeNull();
  });

  it('hides Edit contact details when contact can’t be edited, instead of falling back to the employee form', async () => {
    mocks.get.mockResolvedValue({ data: employee });
    render(<MemoryRouter><EmployeeAppPanel companyId={1} companyName="Example Bakery" employeeId={5} audience="admin" canEditContact={false} onEditContact={vi.fn()} /></MemoryRouter>);
    expect(await screen.findByText('worker@example.test')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Edit contact details' })).toBeNull();
    expect(screen.queryByRole('link', { name: 'Edit contact details' })).toBeNull();
  });

  it('lets staff replace a phone login only after an in-person check and a reason, with their own step-up, then prints the new code', async () => {
    const active = { ...employee, status: 'active' as const, staff_actions: true, can_print_codes: true, activated_at: '2026-12-01T00:00:00Z',
      sign_in_method: 'phone' as const, sign_in_phone_last4: '0123', can_replace_phone_login: true };
    const fetchMock = vi.fn<typeof fetch>(async () => Response.json({
      data: { ...active, status: 'invited' },
      print: { name: employee.name, code: 'ABCDEFGHJK', url: 'https://employees.example.test/activate', expires_at: employee.invite_expires_at },
    }));
    vi.stubGlobal('fetch', fetchMock);
    const user = openPanel(active, 'admin');
    expect(await screen.findByText('Signs in with phone ending 0123')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Replace phone login' }));
    const dialog = screen.getByRole('dialog');
    const submit = within(dialog).getByRole('button', { name: 'Replace and create code' });
    await user.type(within(dialog).getByLabelText('Reason (required)'), 'New number');
    expect((submit as HTMLButtonElement).disabled).toBe(true);
    await user.click(within(dialog).getByRole('checkbox', { name: 'I checked who this employee is in person.' }));
    await user.click(submit);

    expect(await screen.findByRole('dialog', { name: 'Print sign-up code' })).toBeTruthy();
    const [url, init] = fetchMock.mock.calls[0];
    expect(String(url)).toMatch(/\/admin\/employees\/5\/employee_app\/replace_phone_login$/);
    expect(JSON.parse(String(init?.body))).toEqual({ access_id: 10, reason: 'New number', identity_check_method: 'in_person' });
    expect(mocks.post).not.toHaveBeenCalled();
  });

  it('never offers Replace phone login to staff who may not reset two-step sign-in', async () => {
    openPanel({ ...employee, status: 'active', staff_actions: true, can_print_codes: true, sign_in_method: 'phone',
      sign_in_phone_last4: '0123', can_replace_phone_login: false }, 'admin');
    await screen.findByText('Signs in with phone ending 0123');
    expect(screen.queryByRole('button', { name: 'Replace phone login' })).toBeNull();
  });

  it('never offers Replace phone login on the client portal', async () => {
    openPanel({ ...employee, status: 'active', staff_actions: true, can_print_codes: true, sign_in_method: 'phone' }, 'client');
    await screen.findByText('Signs in with phone');
    expect(screen.queryByRole('button', { name: 'Replace phone login' })).toBeNull();
  });

  it('never offers Replace phone login for an email login', async () => {
    openPanel({ ...employee, status: 'active', staff_actions: true, sign_in_method: 'email' }, 'admin');
    await screen.findByRole('button', { name: 'Turn off app access' });
    expect(screen.queryByRole('button', { name: 'Replace phone login' })).toBeNull();
  });

  it('requires a reason before staff can revoke', async () => {
    const user = openPanel({ ...employee, staff_actions: true }, 'admin');
    mocks.post.mockResolvedValue({ data: { ...employee, staff_actions: true, status: 'revoked' } });
    await user.click(await screen.findByRole('button', { name: 'Turn off app access' }));
    const dialog = within(screen.getByRole('dialog'));
    const revoke = dialog.getByRole('button', { name: 'Turn off app access' });
    expect(revoke).toHaveProperty('disabled', true);
    await user.type(dialog.getByRole('textbox', { name: 'Reason (required)' }), 'Employee request');
    await user.click(revoke);
    expect(await screen.findByText('App access turned off.')).toBeTruthy();
    expect(mocks.post).toHaveBeenCalledWith('/admin/employees/5/employee_app/revoke',
      { access_id: 10, delivery: undefined, confirm_same_person_email: false, reason: 'Employee request' }, { companyId: 1 });
  });

  it.each(['resolves', 'rejects'] as const)('ignores an older access refresh that %s after a successful retry', async (outcome) => {
    const access = { ...employee, staff_actions: true };
    const user = openPanel(access, 'admin');
    await user.click(await screen.findByRole('button', { name: 'Turn off app access' }));
    const dialog = within(screen.getByRole('dialog', { name: 'Turn off app access' }));

    let resolveRefresh!: (value: { data: EmployeeAppAccess }) => void;
    let rejectRefresh!: (error: Error) => void;
    mocks.get.mockReturnValueOnce(new Promise((resolve, reject) => {
      resolveRefresh = resolve;
      rejectRefresh = reject;
    }));
    mocks.post.mockRejectedValueOnce(new Error('Could not revoke access.')).mockResolvedValueOnce({
      data: { ...access, status: 'revoked' },
    });
    await user.type(dialog.getByRole('textbox', { name: 'Reason (required)' }), 'Employee request');
    const revoke = dialog.getByRole('button', { name: 'Turn off app access' });
    await user.click(revoke);
    expect(await dialog.findByRole('alert')).toHaveProperty('textContent', 'Could not revoke access.');
    await waitFor(() => expect(mocks.get).toHaveBeenCalledTimes(2));

    await user.click(revoke);
    expect(await screen.findByText('Revoked')).toBeTruthy();
    await act(async () => {
      if (outcome === 'resolves') resolveRefresh({ data: access });
      else rejectRefresh(new Error('The old status request failed.'));
    });
    expect(screen.getByText('Revoked')).toBeTruthy();
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('keeps a rejected action and its reason in the same dialog when the refresh fails', async () => {
    const user = openPanel({ ...employee, staff_actions: true }, 'admin');
    await user.click(await screen.findByRole('button', { name: 'Turn off app access' }));
    const dialog = screen.getByRole('dialog', { name: 'Turn off app access' });
    const form = within(dialog);
    const reason = form.getByRole('textbox', { name: 'Reason (required)' });
    mocks.post.mockRejectedValueOnce(new Error('Could not revoke access.'));
    mocks.get.mockRejectedValueOnce(new Error('The status request failed.'));

    await user.type(reason, 'Employee request');
    await user.click(form.getByRole('button', { name: 'Turn off app access' }));

    expect(await screen.findByText(/Could not refresh employee app status/)).toBeTruthy();
    expect(screen.getByRole('dialog', { name: 'Turn off app access' })).toBe(dialog);
    expect(form.getByRole('alert')).toHaveProperty('textContent', 'Could not revoke access.');
    expect(form.getByRole('textbox', { name: 'Reason (required)' })).toHaveProperty('value', 'Employee request');
    await user.click(form.getByRole('button', { name: 'Cancel' }));
    expect(screen.getByText('Invited')).toBeTruthy();
  });

  it('shows staff who issued the printed code next to an active employee link', async () => {
    openPanel({
      ...employee,
      status: 'active',
      staff_actions: true,
      invite_delivery: 'code',
      activated_at: '2026-11-26T20:00:00Z',
      invited_by_name: 'Pat Issuer',
    } as EmployeeAppAccess, 'admin');

    expect(await screen.findByText(/Printed code issued by Pat Issuer/)).toBeTruthy();
  });

  it('shows when they last opened the app, the terms version and both paperless answers, with dates', async () => {
    openPanel({
      ...employee, status: 'active',
      agreements: {
        account: { status: 'active', label: 'Signed up', signed_up: true, invite_sent_at: '2026-11-01T00:00:00Z', signed_up_at: '2026-11-05T00:00:00Z', last_opened_at: '2026-11-26T03:00:00Z' },
        terms: { version: 'terms-2026-10', accepted_at: '2026-10-05T00:00:00Z', current: false },
        pay_statements: { answer: 'paperless', answered_at: '2026-11-06T00:00:00Z' },
        w2gu: { answer: 'not_answered', answered_at: null },
        current_terms_version: 'terms-2026-11', opens_recorded_since: '2026-11-25', delivery_consent_enabled: true,
      },
    });
    const facts = await screen.findByLabelText('Agreements');
    expect(facts.textContent).toContain('Opened the app');
    expect(facts.textContent).toMatch(/Last opened Nov 26, 2026/);
    expect(facts.textContent).toContain('App opens are recorded since Nov 25, 2026.');
    expect(facts.textContent).toContain('Older version');
    expect(facts.textContent).toContain('terms-2026-10 · Oct 5, 2026');
    expect(facts.textContent).toContain('Paperless');
    expect(facts.textContent).toContain('Not answered');
    expect(screen.getByRole('link', { name: 'Company report' }).getAttribute('href')).toBe('/companies/1/employee-app/status');
  });

  it('notes a rehire’s earlier-employment app open without counting it', async () => {
    openPanel({
      ...employee, status: 'active',
      agreements: {
        account: {
          status: 'active', label: 'Signed up', signed_up: true, invite_sent_at: null, signed_up_at: '2026-11-26T01:00:00Z',
          last_opened_at: null, earlier_employment_last_opened_at: '2026-11-25T05:00:00Z',
        },
        terms: { version: null, accepted_at: null, current: false },
        pay_statements: { answer: 'not_answered', answered_at: null },
        w2gu: { answer: 'not_answered', answered_at: null },
        current_terms_version: 'terms-2026-11', opens_recorded_since: '2026-11-25', delivery_consent_enabled: true,
      },
    });
    const facts = await screen.findByLabelText('Agreements');
    expect(facts.textContent).toContain('No recorded opens');
    expect(facts.textContent).toContain('During an earlier employment, last opened Nov 25, 2026. Not counted now.');
  });

  it('says Not asked yet for terms when the employee was never invited', async () => {
    openPanel({
      ...employee, status: 'not_invited', access_id: null, invite_expires_at: null, can_invite: true,
      agreements: {
        account: { status: 'not_invited', label: 'Not invited', signed_up: false, invite_sent_at: null, signed_up_at: null, last_opened_at: null },
        terms: { version: null, accepted_at: null, current: false },
        pay_statements: { answer: 'not_answered', answered_at: null },
        w2gu: { answer: 'not_answered', answered_at: null },
        current_terms_version: 'terms-2026-11', opens_recorded_since: '2026-11-25', delivery_consent_enabled: false,
      },
    });
    const facts = await screen.findByLabelText('Agreements');
    expect(facts.textContent).toContain('Not asked yet');
    // Nobody is asked while paperless is off, so it isn't a missing answer.
    expect(within(facts).getAllByText('Not applicable')).toHaveLength(2);
    expect(facts.textContent).not.toContain('Not answered');
    expect(facts.textContent).not.toContain('Not accepted');
  });

  it('gives a client viewer the same facts and still no actions', async () => {
    auth.isClientViewer = true;
    openPanel({
      ...employee, can_manage_invites: false,
      agreements: {
        account: { status: 'invited', label: 'Invited', signed_up: false, invite_sent_at: '2026-11-01T00:00:00Z', signed_up_at: null, last_opened_at: null },
        terms: { version: null, accepted_at: null, current: false },
        pay_statements: { answer: 'not_answered', answered_at: null },
        w2gu: { answer: 'not_answered', answered_at: null },
        current_terms_version: 'terms-2026-11', opens_recorded_since: '2026-11-25', delivery_consent_enabled: false,
      },
    });
    const facts = await screen.findByLabelText('Agreements');
    expect(facts.textContent).toContain('No recorded opens');
    expect(facts.textContent).not.toContain('Never');
    expect(facts.textContent).toContain('Not accepted');
    expect(facts.textContent).toContain('Employees aren’t asked about paperless yet.');
    expect(screen.queryByRole('button', { name: 'Resend invite' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Invite' })).toBeNull();
  });

  it('labels a turned-off login "Deactivated" like the report, while revoke still follows the active link', async () => {
    openPanel({
      ...employee, status: 'active', staff_actions: true, activated_at: '2026-11-05T00:00:00Z',
      agreements: {
        account: { status: 'deactivated', label: 'Deactivated', signed_up: false, invite_sent_at: null, signed_up_at: null, last_opened_at: null },
        terms: { version: null, accepted_at: null, current: false },
        pay_statements: { answer: 'not_answered', answered_at: null },
        w2gu: { answer: 'not_answered', answered_at: null },
        current_terms_version: 'terms-2026-11', opens_recorded_since: '2026-11-25', delivery_consent_enabled: true,
      },
    }, 'admin');
    expect(await screen.findByText('Deactivated')).toBeTruthy();
    expect(screen.queryByText('Active')).toBeNull();
    expect(screen.getByRole('button', { name: 'Turn off app access' })).toBeTruthy();
  });

  it('sends the explicit company and employee IDs in its read and wave requests', async () => {
    const api = employeeAppRolloutApi(7, 'client');
    await api.get();
    await api.employee(55);
    await api.inviteWave([55, 56], 'code');
    expect(mocks.get).toHaveBeenCalledWith('/client/employee_app_rollout/7', undefined, { companyId: 7 });
    expect(mocks.get).toHaveBeenCalledWith('/client/employees/55/employee_app', undefined, { companyId: 7 });
    expect(mocks.post).toHaveBeenCalledWith('/client/employee_app_rollout/7/invite',
      { employee_ids: [55, 56], delivery: 'code' }, { companyId: 7 });
  });
});
