// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ClientInviteCard } from './ClientInviteCard';
import { clientInviteAllowed } from '@/lib/client-invite';
import { SUPPORT_SESSION_ACCESS_NOTE, setClerkImpersonating } from '@/lib/support-session';

const mocks = vi.hoisted(() => ({ create: vi.fn() }));
const ApiError = vi.hoisted(() => class ApiError extends Error {
  status: number;
  data?: unknown;
  constructor(message: string, status = 422, _details?: unknown, data?: unknown) {
    super(message);
    this.status = status;
    this.data = data;
  }
});
vi.mock('@/services/api', () => ({ clientInvitesApi: { create: mocks.create }, ApiError }));

const NEUTRAL = 'This email can’t be invited right now. Try another email or contact support.';

function describedBy(element: HTMLElement): string {
  const id = element.getAttribute('aria-describedby');
  return id ? document.getElementById(id)?.textContent ?? '' : '';
}

async function openForm({ approvalRequired = true } = {}) {
  const user = userEvent.setup();
  render(<MemoryRouter><ClientInviteCard companyId={11} companyName="Harbor Finch Kitchen" approvalRequired={approvalRequired} /></MemoryRouter>);
  await user.click(screen.getByRole('button', { name: 'Invite someone' }));
  // The form moves focus to the name a frame after it opens; typing before that lands in the wrong box.
  await waitFor(() => expect(document.activeElement).toBe(screen.getByLabelText('Their name')));
  return user;
}

async function fillAndSend(user: ReturnType<typeof userEvent.setup>, { name = 'Mina Cruz', email = 'mina@harborfinch.example', access = 'Can send files and approve' } = {}) {
  if (name) await user.type(screen.getByLabelText('Their name'), name);
  if (email) await user.type(screen.getByLabelText('Their email'), email);
  if (access) await user.click(screen.getByRole('radio', { name: new RegExp(`^${access}`) }));
  await user.click(screen.getByRole('button', { name: 'Send invitation' }));
}

beforeEach(() => vi.resetAllMocks());
afterEach(cleanup);

describe('ClientInviteCard', () => {
  it('opens in place with the name field focused and nothing chosen for access', async () => {
    await openForm();
    await waitFor(() => expect(document.activeElement).toBe(screen.getByLabelText('Their name')));
    expect(screen.getByRole('group', { name: 'What can they do?' })).toBeTruthy();
    expect(screen.getAllByRole('radio').every((radio) => !(radio as HTMLInputElement).checked)).toBe(true);
  });

  it('shows each missing field beside it, focuses the first, and sends nothing', async () => {
    const user = await openForm();
    await fillAndSend(user, { name: '', email: 'not-an-email', access: '' });

    expect(describedBy(screen.getByLabelText('Their name'))).toBe('Enter their name.');
    expect(describedBy(screen.getByLabelText('Their email'))).toBe('Enter an email address like name@example.com.');
    expect(describedBy(screen.getByRole('group', { name: 'What can they do?' }))).toBe('Choose what they can do.');
    expect(document.activeElement).toBe(screen.getByLabelText('Their name'));
    expect(mocks.create).not.toHaveBeenCalled();
  });

  it('sends only the name, email and access for this client, then says where the invitation went', async () => {
    mocks.create.mockResolvedValue({ data: { id: 52, name: 'Mina Cruz' }, invitation_delivery_status: 'queued', invitation_sent: false });
    const user = await openForm();
    await fillAndSend(user, { email: ' mina@harborfinch.example ', access: 'Can only look' });

    await waitFor(() => expect(mocks.create).toHaveBeenCalledWith(11, { name: 'Mina Cruz', email: 'mina@harborfinch.example', access: 'viewer' }));
    const status = await screen.findByRole('status');
    // Queued, not sent: the email hasn't gone out yet.
    expect(status.textContent).toBe('Invitation queued for mina@harborfinch.example.');
    expect(screen.getByText(/It goes out in a minute or two\. Then Mina Cruz gets an email/)).toBeTruthy();
    expect(document.activeElement).toBe(status);
    expect(screen.getByRole('link', { name: 'See Mina Cruz in Users & access' }).getAttribute('href')).toBe('/settings/users?person=52');
    expect(screen.getByRole('button', { name: 'Invite someone else' })).toBeTruthy();
  });

  it('says sent once the email provider has the invitation', async () => {
    mocks.create.mockResolvedValue({ data: { id: 52, name: 'Mina Cruz' }, invitation_delivery_status: 'submitted', invitation_sent: true });
    const user = await openForm();
    await fillAndSend(user, { access: 'Can only look' });

    expect((await screen.findByRole('status')).textContent).toBe('Invitation sent to mina@harborfinch.example.');
    expect(screen.queryByText(/It goes out in a minute/)).toBeNull();
  });

  it('says plainly when the login was made but the email did not go out', async () => {
    mocks.create.mockResolvedValue({ data: { id: 52, name: 'Mina Cruz' }, invitation_delivery_status: 'failed', invitation_sent: false, invitation_error: 'Invitation email could not be submitted or queued' });
    const user = await openForm();
    await fillAndSend(user);

    expect((await screen.findByRole('status')).textContent).toBe('Mina Cruz can sign in once the email goes out.');
    expect(screen.getByText(/You can retry from Users & access\./)).toBeTruthy();
  });

  it('links to the person in this firm who already has the email, beside the email field', async () => {
    mocks.create.mockRejectedValue(new ApiError('Mina Cruz already has a login with this email.', 422, undefined, {
      error: 'Mina Cruz already has a login with this email.', code: 'email_in_use',
      existing_user: { id: 41, name: 'Mina Cruz', email: 'mina@harborfinch.example' },
    }));
    const user = await openForm();
    await fillAndSend(user);

    const email = screen.getByLabelText('Their email');
    await waitFor(() => expect(describedBy(email)).toBe('Mina Cruz already has a login with this email.'));
    expect(document.activeElement).toBe(email);
    expect(screen.getByRole('link', { name: 'See Mina Cruz in Users & access' }).getAttribute('href')).toBe('/settings/users?person=41');
  });

  it('gives the neutral answer, with no link, for an email used elsewhere', async () => {
    mocks.create.mockRejectedValue(new ApiError(NEUTRAL, 422, undefined, { error: NEUTRAL, code: 'email_unavailable' }));
    const user = await openForm();
    await fillAndSend(user);

    const email = screen.getByLabelText('Their email');
    await waitFor(() => expect(describedBy(email)).toBe(NEUTRAL));
    expect(document.activeElement).toBe(email);
    expect(screen.queryByRole('link', { name: /Users & access/ })).toBeNull();
  });

  it('puts the server’s field answers beside their fields', async () => {
    mocks.create.mockRejectedValue(new ApiError('Choose what they can do.', 422, undefined, {
      error: 'Choose what they can do.', code: 'invalid_invite', field_errors: { access: 'Choose what they can do.' },
    }));
    const user = await openForm();
    await fillAndSend(user);

    await waitFor(() => expect(describedBy(screen.getByRole('group', { name: 'What can they do?' }))).toBe('Choose what they can do.'));
    expect(document.activeElement).toBe(screen.getByRole('radio', { name: /^Can send files and approve/ }));
  });

  it('shows any other refusal next to the button', async () => {
    mocks.create.mockRejectedValue(new ApiError('Open the client you’re inviting this person to, then try again.', 403, undefined, { code: 'client_invite_company_mismatch' }));
    const user = await openForm();
    await fillAndSend(user);

    expect((await screen.findByRole('alert')).textContent).toBe('Open the client you’re inviting this person to, then try again.');
  });

  it('leaves approving out when this client doesn’t approve payroll', async () => {
    mocks.create.mockResolvedValue({ data: { id: 52, name: 'Mina Cruz' }, invitation_delivery_status: 'queued', invitation_sent: false });
    const user = await openForm({ approvalRequired: false });

    const manager = screen.getByRole('radio', { name: /^Can send files/ });
    expect(manager.closest('label')?.textContent).toBe('Can send filesSends payroll files and messages, and asks for staff changes.');
    expect(screen.queryByText(/approve/i)).toBeNull();
    await fillAndSend(user, { access: 'Can send files' });
    await waitFor(() => expect(mocks.create).toHaveBeenCalledWith(11, { name: 'Mina Cruz', email: 'mina@harborfinch.example', access: 'manager' }));
  });

  it('names approving when this client approves payroll', async () => {
    await openForm({ approvalRequired: true });
    expect(screen.getByRole('radio', { name: /^Can send files and approve/ }).closest('label')?.textContent)
      .toBe('Can send files and approveSends payroll files and messages, asks for staff changes, and approves payroll.');
  });

  it('doesn’t call a staging-captured invite sent', async () => {
    mocks.create.mockResolvedValue({ data: { id: 52, name: 'Mina Cruz' }, invitation_delivery_status: 'captured', invitation_sent: false });
    const user = await openForm();
    await fillAndSend(user);

    expect((await screen.findByRole('status')).textContent).toBe('Mina Cruz can sign in once the email goes out.');
    expect(screen.getByText('Captured in staging (not sent).')).toBeTruthy();
    expect(screen.queryByText(/^Invitation sent/)).toBeNull();
  });

  it('drops the old answer and its link when a different email is pasted', async () => {
    mocks.create.mockRejectedValue(new ApiError('Mina Cruz already has a login with this email.', 422, undefined, {
      error: 'Mina Cruz already has a login with this email.', code: 'email_in_use',
      existing_user: { id: 41, name: 'Mina Cruz', email: 'mina@harborfinch.example' },
    }));
    const user = await openForm();
    await fillAndSend(user);
    const email = screen.getByLabelText('Their email');
    await waitFor(() => expect(screen.getByRole('link', { name: 'See Mina Cruz in Users & access' })).toBeTruthy());

    await user.clear(email);
    await user.click(email);
    await user.paste('other@harborfinch.example');
    await waitFor(() => expect(screen.queryByRole('link', { name: /Users & access/ })).toBeNull());
    expect(describedBy(email)).toBe('');
  });

  it('ties the access error to each radio button', async () => {
    const user = await openForm();
    await fillAndSend(user, { access: '' });

    for (const radio of screen.getAllByRole('radio')) {
      expect(describedBy(radio)).toBe('Choose what they can do.');
      expect(radio.getAttribute('aria-invalid')).toBe('true');
    }
  });
});

describe('clientInviteAllowed', () => {
  it('matches the server: own firm only, and no test workspace but a sandbox copy', () => {
    expect(clientInviteAllowed({ organization_id: 1, test_workspace: false }, 1)).toBe(true);
    expect(clientInviteAllowed({ organization_id: 2, test_workspace: false }, 1)).toBe(false);
    expect(clientInviteAllowed({ organization_id: 1, test_workspace: true, test_workspace_purpose: 'sandbox' }, 1)).toBe(true);
    expect(clientInviteAllowed({ organization_id: 1, test_workspace: true, test_workspace_purpose: 'migration_rehearsal' }, 1)).toBe(false);
    expect(clientInviteAllowed({ organization_id: 1, test_workspace: true, test_workspace_purpose: 'training_replay' }, 1)).toBe(false);
    expect(clientInviteAllowed({ organization_id: 1, test_workspace: false }, undefined)).toBe(false);
    expect(clientInviteAllowed(null, 1)).toBe(false);
  });
});

describe('ClientInviteCard during a support session', () => {
  afterEach(() => setClerkImpersonating(false));

  it('shows no Invite button and says why once', () => {
    setClerkImpersonating(true);
    render(<MemoryRouter><ClientInviteCard companyId={11} companyName="Harbor Finch Kitchen" approvalRequired /></MemoryRouter>);

    expect(screen.queryByRole('button', { name: 'Invite someone' })).toBeNull();
    expect(screen.getByRole('note').textContent).toBe(SUPPORT_SESSION_ACCESS_NOTE);
    expect(mocks.create).not.toHaveBeenCalled();
  });

  it('offers Invite someone in a normal session', () => {
    render(<MemoryRouter><ClientInviteCard companyId={11} companyName="Harbor Finch Kitchen" approvalRequired /></MemoryRouter>);

    expect(screen.getByRole('button', { name: 'Invite someone' })).toBeTruthy();
    expect(screen.queryByRole('note')).toBeNull();
  });
});
