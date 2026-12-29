// @vitest-environment jsdom
import { ClerkInstanceContext } from '@clerk/shared/react';
import { act, cleanup, render as renderBase, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import type { ContextType, PropsWithChildren, ReactElement } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { MFA_REQUIRED_EVENT } from '@/services/api';
import { fetchTwoStepSetup, sendSignOutEverywhere, sendTwoStepReset, type TwoStepSetup } from '@/services/two-step-reset';
import type { User } from '@/types';
import { ResetTwoStepDialog } from './ResetTwoStepDialog';

vi.mock('@/services/two-step-reset', () => ({ fetchTwoStepSetup: vi.fn(), sendTwoStepReset: vi.fn(), sendSignOutEverywhere: vi.fn() }));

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
const enrolled: TwoStepSetup = {
  factors: {
    text_codes: { state: 'set_up', count: 1 }, phone_numbers: { state: 'set_up', count: 1 },
    authenticator_app: { state: 'set_up' }, backup_codes: { state: 'set_up' },
    passkeys: { state: 'set_up', count: 2 },
  },
  sessions: { state: 'known', items: [
    { id: 'sess_phone', status: 'active', last_active_at: null }, { id: 'sess_task', status: 'pending', last_active_at: null },
  ] },
  setup_token: 'token-1',
  read_at: '2026-12-05T10:00:00Z',
};
const allRemoved = {
  text_codes: 'removed', phone_numbers: 'removed', authenticator_app: 'removed', backup_codes: 'removed', passkeys: 'removed',
};
const ended = [
  { id: 'sess_phone', status: 'active', last_active_at: null, result: 'ended' },
  { id: 'sess_task', status: 'pending', last_active_at: null, result: 'ended' },
];
const completed = {
  operation_id: 'op', action: 'reset', outcome: 'completed', phone_numbers_removed: 1, passkeys_removed: 2, factors: allRemoved,
  sign_out: { status: 'signed_out', sessions: ended },
};
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const resetBodies = () => vi.mocked(sendTwoStepReset).mock.calls.map(call => call[2]);
const reverification = () => Response.json({
  clerk_error: { type: 'forbidden', reason: 'reverification-error', metadata: { reverification: { level: 'second_factor', afterMinutes: 10 } } },
}, { status: 403 });
const incomplete = (data: object) => Response.json({
  error: "Some steps didn't finish for Pat Example. Check what's listed below.", code: 'two_step_reset_incomplete', data,
}, { status: 502 });

async function openDialog() {
  const user = userEvent.setup();
  const onClose = vi.fn();
  render(<ResetTwoStepDialog user={person} onClose={onClose} />);
  const dialog = within(screen.getByRole('dialog'));
  await dialog.findByText('Checked', { exact: false });
  return { user, dialog, onClose };
}

async function confirmIdentity(method = 'I called them at a phone number already on file') {
  const opened = await openDialog();
  const { user, dialog } = opened;
  const submit = dialog.getByRole('button', { name: 'Reset two-step sign-in' });
  expect(submit).toHaveProperty('disabled', true);
  await user.click(dialog.getByRole('radio', { name: method }));
  expect(submit).toHaveProperty('disabled', true);
  await user.click(dialog.getByRole('checkbox', { name: /I confirmed this is really Pat Example/ }));
  expect(submit).toHaveProperty('disabled', false);
  return { ...opened, submit };
}

describe('ResetTwoStepDialog', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    getToken.mockResolvedValue('session-token');
    vi.mocked(fetchTwoStepSetup).mockResolvedValue({ data: enrolled });
  });
  afterEach(cleanup);

  it('shows their live setup before anything is confirmed, and reads it again on Check again', async () => {
    const { user, dialog } = await openDialog();

    expect(dialog.getByRole('heading', { name: 'Reset two-step sign-in for Pat Example' })).toBeTruthy();
    const setup = within(dialog.getByRole('region', { name: 'Their current setup' }));
    expect(setup.getByText('Text codes').nextElementSibling?.textContent).toBe('Set up');
    expect(setup.getByText('Passkeys').nextElementSibling?.textContent).toBe('Set up (2)');
    expect(setup.getByText('Open sign-ins').nextElementSibling?.textContent).toBe('2');
    expect(setup.getByText('Sign-in waiting on a setup step 2')).toBeTruthy();
    expect(dialog.getByRole('checkbox', { name: /Also sign them out everywhere/ })).toHaveProperty('checked', true);
    expect(dialog.getByRole('checkbox', { name: /I confirmed this is really/ })).toHaveProperty('checked', false);
    for (const button of dialog.getAllByRole('button')) expect(button.className).toContain('min-h-11');

    vi.mocked(fetchTwoStepSetup).mockResolvedValueOnce({ data: {
      ...enrolled, factors: { ...enrolled.factors, authenticator_app: { state: 'not_set_up' } },
    } });
    await user.click(setup.getByRole('button', { name: 'Check again' }));

    expect(await setup.findByText('Not set up')).toBeTruthy();
    expect(fetchTwoStepSetup).toHaveBeenCalledTimes(2);
    expect(sendTwoStepReset).not.toHaveBeenCalled();
  });

  it("won't reset when part of their setup couldn't be read", async () => {
    vi.mocked(fetchTwoStepSetup).mockResolvedValue({ data: {
      ...enrolled, setup_token: null, factors: { ...enrolled.factors, backup_codes: { state: 'unknown' } },
    } });
    const { user, dialog } = await openDialog();

    expect(dialog.getByText('Backup codes').nextElementSibling?.textContent).toBe("Couldn't read");
    await user.click(dialog.getByRole('radio', { name: 'I met with them in person' }));
    await user.click(dialog.getByRole('checkbox', { name: /I confirmed this is really/ }));
    const reset = dialog.getByRole('button', { name: 'Reset two-step sign-in' });
    expect(reset).toHaveProperty('disabled', true);
    expect(document.getElementById(reset.getAttribute('aria-describedby')!)?.textContent).toBe(
      'Reset is unavailable until Payroll can check their sign-in setup. Choose Check again.',
    );
  });

  it('sends the setup it showed with a new operation id, then says what happened and what to tell them', async () => {
    vi.mocked(sendTwoStepReset).mockResolvedValueOnce(Response.json({ data: completed }));
    const { user, submit, onClose } = await confirmIdentity('I met with them in person');

    await user.click(submit);

    expect(await screen.findByRole('heading', { name: 'Two-step sign-in reset for Pat Example' })).toBeTruthy();
    expect(vi.mocked(sendTwoStepReset)).toHaveBeenCalledExactlyOnceWith('session-token', 42, {
      identity_verified: true, identity_check_method: 'in_person', sign_out: true, setup_token: 'token-1',
      operation_id: expect.stringMatching(UUID),
    });
    const done = within(screen.getByRole('dialog'));
    for (const text of [
      'Text codes removed',
      'Phone number removed (free to use on another login)',
      'Authenticator app removed',
      'Backup codes removed',
      '2 passkeys removed',
      'Signed out of every sign-in we found',
    ]) {
      expect(done.getByText(text)).toBeTruthy();
    }
    expect(done.getByText('Ask them to sign in again. If two-step sign-in is required, Payroll will walk them through setting up text codes or an authenticator app.')).toBeTruthy();
    await user.click(done.getByRole('button', { name: 'Done' }));
    expect(onClose).toHaveBeenCalled();
  });

  it('keeps their sessions when sign out everywhere is unticked', async () => {
    vi.mocked(sendTwoStepReset).mockResolvedValueOnce(Response.json({ data: { ...completed, sign_out: { status: 'kept', sessions: [] } } }));
    const { user, dialog, submit } = await confirmIdentity();
    await user.click(dialog.getByRole('checkbox', { name: /Also sign them out everywhere/ }));

    await user.click(submit);

    expect(await screen.findByText('Left signed in where they already were')).toBeTruthy();
    expect(resetBodies()[0]).toMatchObject({ sign_out: false });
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

  it('shows the fresh setup when it changed since the admin checked, and resets only once they confirm it', async () => {
    const fresh = { ...enrolled, setup_token: 'token-2', factors: { ...enrolled.factors, passkeys: { state: 'set_up' as const, count: 3 } } };
    vi.mocked(sendTwoStepReset).mockResolvedValueOnce(Response.json({
      error: "Pat Example's setup changed since you checked. Nothing was changed. Here's what's there now.",
      code: 'setup_changed', nothing_changed: true, setup: fresh,
    }, { status: 409 })).mockResolvedValueOnce(Response.json({ data: completed }));
    const { user, dialog, submit } = await confirmIdentity();

    await user.click(submit);

    expect((await screen.findByRole('alert')).textContent).toContain('setup changed since you checked');
    expect(dialog.getByText('Passkeys').nextElementSibling?.textContent).toBe('Set up (3)');
    expect(sendTwoStepReset).toHaveBeenCalledTimes(1);

    await user.click(submit);
    expect(await screen.findByRole('heading', { name: 'Two-step sign-in reset for Pat Example' })).toBeTruthy();
    const [first, second] = resetBodies();
    expect([first.setup_token, second.setup_token]).toEqual(['token-1', 'token-2']);
    expect(second.operation_id).not.toBe(first.operation_id);
  });

  it('after a partial result shows what is removed, still there or unknown, and never retries blindly', async () => {
    vi.mocked(sendTwoStepReset).mockResolvedValueOnce(incomplete({
      ...completed, outcome: 'incomplete', passkeys_removed: 1,
      factors: {
        text_codes: 'removed', phone_numbers: 'still_present', authenticator_app: 'still_present',
        backup_codes: 'unknown', passkeys: 'still_present',
      },
      sign_out: { status: 'incomplete', sessions: [ended[0], { ...ended[1], result: 'still_live' }] },
    }));
    const { user, submit } = await confirmIdentity();

    await user.click(submit);

    const dialog = within(await screen.findByRole('dialog', { name: 'Not everything finished for Pat Example' }));
    expect(dialog.getByText('Text codes removed')).toBeTruthy();
    expect(dialog.getByText('Authenticator app still set up').parentElement?.textContent).toMatch(/^Not done:/);
    expect(dialog.getByText("Backup codes: couldn't confirm whether it's gone").parentElement?.textContent).toMatch(/^Unknown:/);
    expect(dialog.getByText('Signed-in device 1: signed out')).toBeTruthy();
    expect(dialog.getByText('Sign-in waiting on a setup step 2: still signed in').parentElement?.textContent).toMatch(/^Not done:/);
    expect(dialog.queryByText(/Ask them to sign in again/)).toBeNull();
    expect(dialog.queryByRole('button', { name: /Finish|Try again|Retry/ })).toBeNull();
    expect(dialog.getByRole('button', { name: 'Check again' })).toBeTruthy();
    expect(dialog.getByRole('button', { name: 'Sign them out everywhere' })).toBeTruthy();

    // Reset again shows the fresh live state and waits for an explicit confirmation.
    vi.mocked(fetchTwoStepSetup).mockResolvedValueOnce({ data: { ...enrolled, setup_token: 'token-2' } });
    await user.click(dialog.getByRole('button', { name: 'Reset again' }));
    const form = within(await screen.findByRole('dialog', { name: 'Reset two-step sign-in for Pat Example' }));
    await form.findByText('Checked', { exact: false });
    expect(fetchTwoStepSetup).toHaveBeenCalledTimes(2);
    expect(sendTwoStepReset).toHaveBeenCalledTimes(1);
    const again = form.getByRole('button', { name: 'Reset two-step sign-in' });
    expect(again).toHaveProperty('disabled', true);
    vi.mocked(sendTwoStepReset).mockResolvedValueOnce(Response.json({ data: completed }));
    await user.click(form.getByRole('checkbox', { name: /I confirmed this is really Pat Example/ }));
    await user.click(again);

    expect(await screen.findByRole('heading', { name: 'Two-step sign-in reset for Pat Example' })).toBeTruthy();
    const [first, second] = resetBodies();
    expect(second.setup_token).toBe('token-2');
    expect(second.operation_id).toMatch(UUID);
    expect(second.operation_id).not.toBe(first.operation_id);
  });

  it('says the outcome is unknown when the answer is lost, and offers Check again instead of a retry', async () => {
    vi.mocked(sendTwoStepReset).mockRejectedValueOnce(new TypeError('Failed to fetch'));
    const { user, submit } = await confirmIdentity();

    await user.click(submit);

    expect((await screen.findByRole('alert')).textContent).toBe(
      "Payroll didn't get an answer for Pat Example, so it may have partly run. " +
      'Choose Check again to see their setup now before doing anything else.');
    const dialog = within(screen.getByRole('dialog'));
    // The setup read before the reset is no longer shown as current.
    expect(dialog.getByText('Choose Check again to read their setup now.')).toBeTruthy();
    expect(dialog.queryByText('Set up (2)')).toBeNull();
    vi.mocked(fetchTwoStepSetup).mockResolvedValueOnce({ data: {
      ...enrolled, factors: { ...enrolled.factors, authenticator_app: { state: 'not_set_up' } },
    } });
    await user.click(dialog.getByRole('button', { name: 'Check again' }));
    expect(await dialog.findByText('Not set up')).toBeTruthy();
    expect(sendTwoStepReset).toHaveBeenCalledTimes(1);
    expect(dialog.queryByRole('button', { name: 'Reset two-step sign-in' })).toBeNull();
  });

  it('shows the server’s partly-run message when the result could not be recorded', async () => {
    vi.mocked(sendTwoStepReset).mockResolvedValueOnce(Response.json({
      error: "This may have partly run for Pat Example, but Payroll couldn't record what happened. Choose Check again to see their setup now.",
      code: 'two_step_reset_unrecorded', operation_id: 'op',
    }, { status: 500 }));
    const { user, submit } = await confirmIdentity();

    await user.click(submit);

    expect((await screen.findByRole('alert')).textContent).toContain('may have partly run');
    expect(within(screen.getByRole('dialog')).getByRole('button', { name: 'Check again' })).toHaveProperty('disabled', false);
  });

  it('signs them out everywhere on its own, without the identity check, and reports each sign-in', async () => {
    vi.mocked(sendSignOutEverywhere).mockResolvedValueOnce(incomplete({
      operation_id: 'op', action: 'sign_out', outcome: 'incomplete', factors: null, passkeys_removed: 0,
      sign_out: { status: 'incomplete', sessions: [ended[0], { ...ended[1], result: 'still_live' }] },
    })).mockResolvedValueOnce(Response.json({ data: {
      operation_id: 'op2', action: 'sign_out', outcome: 'completed', factors: null, passkeys_removed: 0,
      sign_out: { status: 'signed_out', sessions: [ended[1]] },
    } }));
    const { user, dialog } = await openDialog();

    await user.click(dialog.getByRole('button', { name: 'Sign them out everywhere' }));

    const partial = within(await screen.findByRole('dialog', { name: 'Not everything finished for Pat Example' }));
    expect(partial.getByText('Sign-in waiting on a setup step 2: still signed in')).toBeTruthy();
    expect(sendTwoStepReset).not.toHaveBeenCalled();
    await user.click(partial.getByRole('button', { name: 'Sign them out everywhere' }));

    expect(await screen.findByRole('heading', { name: 'Signed Pat Example out of every sign-in we found' })).toBeTruthy();
    const ids = vi.mocked(sendSignOutEverywhere).mock.calls.map(call => call[2].operation_id);
    expect(ids[0]).toMatch(UUID);
    expect(ids[1]).not.toBe(ids[0]);
  });

  it('says it could not confirm every sign-in ended when the sign-out is unknown, above each session', async () => {
    vi.mocked(sendSignOutEverywhere).mockResolvedValueOnce(incomplete({
      operation_id: 'op', action: 'sign_out', outcome: 'incomplete', factors: null, passkeys_removed: 0,
      sign_out: { status: 'unknown', sessions: [ended[0]] },
    }));
    const { user, dialog } = await openDialog();

    await user.click(dialog.getByRole('button', { name: 'Sign them out everywhere' }));

    const partial = within(await screen.findByRole('dialog', { name: 'Not everything finished for Pat Example' }));
    const lines = partial.getAllByRole('listitem').map(item => item.textContent);
    expect(lines).toEqual(["Unknown: Couldn't confirm that every sign-in ended", 'Signed-in device 1: signed out']);
  });

  it('drops a setup read that started before an action finished', async () => {
    let finishRead: (value: { data: TwoStepSetup }) => void = () => {};
    const { user, dialog } = await openDialog();
    vi.mocked(fetchTwoStepSetup).mockReturnValueOnce(new Promise(resolve => { finishRead = resolve; }));
    vi.mocked(sendSignOutEverywhere).mockResolvedValueOnce(incomplete({
      operation_id: 'op', action: 'sign_out', outcome: 'incomplete', factors: null, passkeys_removed: 0,
      sign_out: { status: 'incomplete', sessions: [{ ...ended[0], result: 'still_live' }] },
    }));

    await user.click(dialog.getByRole('button', { name: 'Check again' }));
    await user.click(dialog.getByRole('button', { name: 'Sign them out everywhere' }));
    const partial = within(await screen.findByRole('dialog', { name: 'Not everything finished for Pat Example' }));
    await act(async () => { finishRead({ data: enrolled }); });

    expect(partial.getByText('Choose Check again to read their setup now.')).toBeTruthy();
    expect(partial.queryByText('Set up (2)')).toBeNull();
  });

  it("doesn't let Check again start while an action is running", async () => {
    let finishSignOut: (value: Response) => void = () => {};
    const { user, dialog } = await openDialog();
    vi.mocked(sendSignOutEverywhere).mockReturnValueOnce(new Promise(resolve => { finishSignOut = resolve; }));

    await user.click(dialog.getByRole('button', { name: 'Sign them out everywhere' }));

    expect(dialog.getByRole('button', { name: 'Check again' })).toHaveProperty('disabled', true);
    await act(async () => {
      finishSignOut(incomplete({
        operation_id: 'op', action: 'sign_out', outcome: 'incomplete', factors: null, passkeys_removed: 0,
        sign_out: { status: 'incomplete', sessions: [{ ...ended[0], result: 'still_live' }] },
      }));
    });
    const partial = within(await screen.findByRole('dialog', { name: 'Not everything finished for Pat Example' }));
    expect(partial.getByRole('button', { name: 'Check again' })).toHaveProperty('disabled', false);
  });

  it('shows why nothing was changed and keeps the form usable', async () => {
    vi.mocked(sendTwoStepReset).mockResolvedValueOnce(Response.json({
      error: "Pat Example hasn't set up two-step sign-in or a passkey yet. Nothing was changed.", code: 'nothing_enrolled',
      nothing_changed: true,
    }, { status: 422 })).mockResolvedValueOnce(Response.json({ data: completed }));
    const { user, dialog, submit } = await confirmIdentity();

    await user.click(submit);

    expect((await screen.findByRole('alert')).textContent)
      .toBe("Pat Example hasn't set up two-step sign-in or a passkey yet. Nothing was changed.");
    expect(dialog.getByRole('checkbox', { name: /Also sign them out everywhere/ })).toHaveProperty('disabled', false);
    await user.click(submit);
    const [first, second] = resetBodies();
    expect(second.operation_id).not.toBe(first.operation_id);
  });
});
