// @vitest-environment jsdom
import { ClerkInstanceContext } from '@clerk/shared/react';
import { cleanup, render as renderBase, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import type { ContextType, PropsWithChildren, ReactElement } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { MFA_REQUIRED_EVENT } from '@/services/api';
import { sendTwoStepReset } from '@/services/two-step-reset';
import type { User } from '@/types';
import { ResetTwoStepDialog } from './ResetTwoStepDialog';

vi.mock('@/services/two-step-reset', () => ({ sendTwoStepReset: vi.fn() }));

// The real Clerk step-up hook against a stubbed Clerk instance (as in CompanyModules.test.tsx).
const { getToken } = vi.hoisted(() => ({ getToken: vi.fn() }));
vi.mock('@clerk/react', async (importOriginal) => ({
  ...await importOriginal<typeof import('@clerk/react')>(),
  useAuth: () => ({ getToken }),
}));
vi.mock('@/lib/useOptionalStepUpRequest', async () => ({
  useOptionalStepUpRequest: (await import('@/lib/useStepUpRequest')).useStepUpRequest,
}));

type Clerk = NonNullable<ContextType<typeof ClerkInstanceContext>>['value'];
const openReverification = vi.fn<Clerk['__internal_openReverification']>();
const clerk = {
  __internal_openReverification: openReverification,
  session: { reload: () => Promise.resolve() },
} as unknown as Clerk;
const wrapper = ({ children }: PropsWithChildren) =>
  <ClerkInstanceContext.Provider value={{ value: clerk }}>{children}</ClerkInstanceContext.Provider>;
const render = (ui: ReactElement) => renderBase(ui, { wrapper });

const person: User = { id: 42, email: 'pat@example.test', name: 'Pat Example', role: 'accountant', can_reset_two_step: true,
  created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z',
};
const allRemoved = { text_codes: 'removed', authenticator_app: 'removed', backup_codes: 'removed', passkeys: 'removed' };
const completed = {
  operation_id: 'op', outcome: 'completed', passkeys_removed: 1, sessions_revoked: 2, resumed: false, next_step: null,
  factors: allRemoved, sessions: 'signed_out',
};
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const sentOperationIds = () => vi.mocked(sendTwoStepReset).mock.calls.map(call => call[2].operation_id);
const reverification = () => Response.json({
  clerk_error: { type: 'forbidden', reason: 'reverification-error', metadata: { reverification: { level: 'second_factor', afterMinutes: 10 } } },
}, { status: 403 });

async function confirmIdentity(method = 'I called them at a phone number already on file') {
  const user = userEvent.setup();
  const onClose = vi.fn();
  render(<ResetTwoStepDialog user={person} onClose={onClose} />);
  const dialog = within(screen.getByRole('dialog'));
  const submit = dialog.getByRole('button', { name: 'Reset two-step sign-in' });
  expect(submit).toHaveProperty('disabled', true);
  await user.click(dialog.getByRole('radio', { name: method }));
  expect(submit).toHaveProperty('disabled', true);
  await user.click(dialog.getByRole('checkbox', { name: /I confirmed this is really Pat Example/ }));
  expect(submit).toHaveProperty('disabled', false);
  return { user, dialog, submit, onClose };
}

describe('ResetTwoStepDialog', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    getToken.mockResolvedValue('session-token');
  });
  afterEach(cleanup);

  it('explains the reset in plain language and signs them out everywhere by default', () => {
    render(<ResetTwoStepDialog user={person} onClose={vi.fn()} />);
    const dialog = within(screen.getByRole('dialog'));

    expect(dialog.getByRole('heading', { name: 'Reset two-step sign-in for Pat Example' })).toBeTruthy();
    expect(dialog.getByText(/This removes their text-code setup, passkeys and backup codes\. They’ll set up two-step sign-in again/))
      .toBeTruthy();
    expect(dialog.getByRole('checkbox', { name: /Sign them out everywhere/ })).toHaveProperty('checked', true);
    expect(dialog.getByRole('checkbox', { name: /I confirmed this is really/ })).toHaveProperty('checked', false);
    for (const button of dialog.getAllByRole('button', { name: /Cancel|Reset two-step sign-in/ })) {
      expect(button.className).toContain('min-h-11');
    }
  });

  it('sends the identity check and shows what happened and what to tell them', async () => {
    vi.mocked(sendTwoStepReset).mockResolvedValueOnce(Response.json({ data: completed }));
    const { user, submit, onClose } = await confirmIdentity('I met with them in person');

    await user.click(submit);

    expect(await screen.findByRole('heading', { name: 'Two-step sign-in reset for Pat Example' })).toBeTruthy();
    expect(vi.mocked(sendTwoStepReset)).toHaveBeenCalledExactlyOnceWith('session-token', 42,
      { identity_verified: true, identity_check_method: 'in_person', sign_out: true, operation_id: expect.stringMatching(UUID) });
    const done = within(screen.getByRole('dialog'));
    for (const text of ['Text codes removed', 'Authenticator app removed', 'Backup codes removed', '1 passkey removed']) {
      expect(done.getByText(text)).toBeTruthy();
    }
    expect(done.getByText('Signed out on every device')).toBeTruthy();
    expect(done.getByText('Ask them to sign in again. Payroll will walk them through setting up text codes.')).toBeTruthy();
    await user.click(done.getByRole('button', { name: 'Done' }));
    expect(onClose).toHaveBeenCalled();
  });

  it('keeps their sessions when sign out everywhere is unticked', async () => {
    vi.mocked(sendTwoStepReset).mockResolvedValueOnce(Response.json({
      data: { ...completed, sessions: 'kept', sessions_revoked: 0 },
    }));
    const { user, dialog, submit } = await confirmIdentity();
    await user.click(dialog.getByRole('checkbox', { name: /Sign them out everywhere/ }));

    await user.click(submit);

    expect(await screen.findByText('Left signed in where they already were')).toBeTruthy();
    expect(vi.mocked(sendTwoStepReset).mock.calls[0][2]).toMatchObject({ sign_out: false });
  });

  it('asks Clerk for the admin’s second factor and retries with the verified token', async () => {
    getToken.mockResolvedValueOnce('session-token').mockResolvedValueOnce('verified-token');
    openReverification.mockImplementation(props => props?.afterVerification?.({}));
    vi.mocked(sendTwoStepReset).mockResolvedValueOnce(reverification()).mockResolvedValueOnce(Response.json({ data: completed }));
    const { user, submit } = await confirmIdentity();

    await user.click(submit);

    expect(await screen.findByRole('heading', { name: 'Two-step sign-in reset for Pat Example' })).toBeTruthy();
    expect(openReverification).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({ level: 'second_factor' }));
    expect(vi.mocked(sendTwoStepReset).mock.calls.map(call => call[0])).toEqual(['session-token', 'verified-token']);
  });

  it('reports a cancelled sign-in check without changing anything', async () => {
    openReverification.mockImplementation(props => props?.afterVerificationCancelled?.());
    vi.mocked(sendTwoStepReset).mockResolvedValueOnce(reverification());
    const { user, submit } = await confirmIdentity();

    await user.click(submit);

    expect((await screen.findByRole('alert')).textContent).toBe('Sign-in check cancelled. Nothing was changed.');
    expect(sendTwoStepReset).toHaveBeenCalledTimes(1);
  });

  it('explains enrollment in place without starting the app-wide setup prompt', async () => {
    const onMfa = vi.fn();
    window.addEventListener(MFA_REQUIRED_EVENT, onMfa);
    vi.mocked(sendTwoStepReset).mockResolvedValueOnce(Response.json({
      error: "Set up two-step sign-in on your own account before resetting someone else's.", code: 'mfa_enrollment_required',
    }, { status: 403 }));
    try {
      const { user, submit } = await confirmIdentity();
      await user.click(submit);

      expect((await screen.findByRole('alert')).textContent)
        .toBe("Set up two-step sign-in on your own account before resetting someone else's.");
      expect(onMfa).not.toHaveBeenCalled();
    } finally {
      window.removeEventListener(MFA_REQUIRED_EVENT, onMfa);
    }
  });

  it('lists each kind of factor from the read-back and finishes the same reset on retry', async () => {
    vi.mocked(sendTwoStepReset).mockResolvedValueOnce(Response.json({
      error: "Some steps didn't finish for Pat Example. Check what's listed below.",
      code: 'two_step_reset_incomplete',
      data: { ...completed, outcome: 'incomplete', next_step: 'retry', sessions: 'failed',
        factors: { text_codes: 'removed', authenticator_app: 'still_present', backup_codes: 'unverified', passkeys: 'set_up_again' } },
    }, { status: 502 })).mockResolvedValueOnce(Response.json({ data: { ...completed, resumed: true } }));
    const { user, submit } = await confirmIdentity();

    await user.click(submit);

    expect((await screen.findByRole('alert')).textContent).toContain("Some steps didn't finish for Pat Example.");
    const dialog = within(screen.getByRole('dialog'));
    expect(dialog.getByText('Text codes removed')).toBeTruthy();
    expect(dialog.getByText('Authenticator app still set up').parentElement?.textContent).toMatch(/^Not done:/);
    expect(dialog.getByText("Backup codes: couldn't confirm they're gone").parentElement?.textContent).toMatch(/^Not done:/);
    expect(dialog.getByText('Passkeys set up again since the reset started, so left in place')).toBeTruthy();
    expect(dialog.getByText("They couldn't be signed out everywhere").parentElement?.textContent).toMatch(/^Not done:/);
    expect(dialog.queryByText(/Ask them to sign in again/)).toBeNull();
    expect(dialog.getByRole('checkbox', { name: /Sign them out everywhere/ })).toHaveProperty('disabled', true);

    await user.click(dialog.getByRole('button', { name: 'Finish the reset' }));

    expect(await screen.findByRole('heading', { name: 'Two-step sign-in reset for Pat Example' })).toBeTruthy();
    const [first, second] = sentOperationIds();
    expect(first).toMatch(UUID);
    expect(second).toBe(first);
  });

  it('says the outcome is unknown when the answer is lost, and checks again with the same reset', async () => {
    vi.mocked(sendTwoStepReset)
      .mockRejectedValueOnce(new TypeError('Failed to fetch'))
      .mockResolvedValueOnce(Response.json({}, { status: 504 }))
      .mockResolvedValueOnce(Response.json({ data: { ...completed, resumed: true } }));
    const { user, dialog, submit } = await confirmIdentity();

    await user.click(submit);

    expect((await screen.findByRole('alert')).textContent).toBe(
      "Payroll didn't get an answer about the reset for Pat Example, so it may have partly run. " +
      'Choose Check again to finish it. That won’t clear anything they set up since.');
    expect(dialog.getByRole('radio', { name: 'I met with them in person' }).matches(':disabled')).toBe(true);
    await user.click(dialog.getByRole('button', { name: 'Check again' }));
    expect((await screen.findByRole('alert')).textContent).toContain('may have partly run');
    await user.click(dialog.getByRole('button', { name: 'Check again' }));

    expect(await screen.findByRole('heading', { name: 'Two-step sign-in reset for Pat Example' })).toBeTruthy();
    expect(new Set(sentOperationIds()).size).toBe(1);
  });

  it('shows the server’s partly-run message when the result could not be recorded', async () => {
    vi.mocked(sendTwoStepReset).mockResolvedValueOnce(Response.json({
      error: "The reset for Pat Example may have partly run, but Payroll couldn't record what happened. Choose Check again to finish it and record the result.",
      code: 'two_step_reset_unrecorded', operation_id: 'op',
    }, { status: 500 }));
    const { user, dialog, submit } = await confirmIdentity();

    await user.click(submit);

    expect((await screen.findByRole('alert')).textContent).toContain('may have partly run');
    expect(dialog.getByRole('button', { name: 'Check again' })).toHaveProperty('disabled', false);
  });

  it('offers a new reset when a retry could clear something they set up since', async () => {
    vi.mocked(sendTwoStepReset).mockResolvedValueOnce(Response.json({
      error: "Some steps didn't finish for Pat Example. Check what's listed below.", code: 'two_step_reset_incomplete',
      data: { ...completed, outcome: 'incomplete', next_step: 'new_reset', factors: { ...allRemoved, authenticator_app: 'still_present' } },
    }, { status: 502 })).mockResolvedValueOnce(Response.json({ data: completed }));
    const { user, dialog, submit } = await confirmIdentity();

    await user.click(submit);
    await user.click(await dialog.findByRole('button', { name: 'Start a new reset' }));

    const fresh = dialog.getByRole('button', { name: 'Reset two-step sign-in' });
    expect(fresh).toHaveProperty('disabled', true);
    await user.click(dialog.getByRole('radio', { name: 'I called them at a phone number already on file' }));
    await user.click(dialog.getByRole('checkbox', { name: /I confirmed this is really Pat Example/ }));
    await user.click(fresh);

    expect(await screen.findByRole('heading', { name: 'Two-step sign-in reset for Pat Example' })).toBeTruthy();
    const [first, second] = sentOperationIds();
    expect(second).toMatch(UUID);
    expect(second).not.toBe(first);
  });

  it('shows why nothing was changed and starts a fresh reset next time', async () => {
    vi.mocked(sendTwoStepReset).mockResolvedValueOnce(Response.json({
      error: "Pat Example hasn't set up two-step sign-in or a passkey yet. Nothing was changed.", code: 'nothing_enrolled',
      nothing_changed: true,
    }, { status: 422 })).mockResolvedValueOnce(Response.json({ data: completed }));
    const { user, dialog, submit } = await confirmIdentity();

    await user.click(submit);

    expect((await screen.findByRole('alert')).textContent)
      .toBe("Pat Example hasn't set up two-step sign-in or a passkey yet. Nothing was changed.");
    expect(dialog.getByRole('checkbox', { name: /Sign them out everywhere/ })).toHaveProperty('disabled', false);
    await user.click(submit);
    const [first, second] = sentOperationIds();
    expect(second).not.toBe(first);
  });
});
