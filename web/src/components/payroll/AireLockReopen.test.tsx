// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { AireLockTimeControl } from './AireLockTimeControl';
import type { AireLockReopen, AirePayrollCalendarState } from '@/types';

const mocks = vi.hoisted(() => ({ capabilities: new Set<string>(), reopen: vi.fn() }));
vi.mock('@/hooks/useSelectedCompanyCapability', () => ({ useSelectedCompanyCapability: (capability: string) => mocks.capabilities.has(capability) }));
vi.mock('@/services/api', () => ({ payPeriodsApi: { changeAireCutoff: vi.fn(), reopenAireLock: mocks.reopen } }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 1 }) }));

const now = new Date('2026-12-23T09:00:00+10:00');
// The live clock a submit is checked against; the display `now` only ticks each minute.
let clockNow = now;
const clock = (): Date => clockNow;
const reopen: AireLockReopen = {
  available: true, unavailable_reason: null, locked: true, payroll_batch_id: 'AIRE-PAY-20261222-0F15A1B2C3D4',
  earliest_at: '2026-12-23T09:15:00+10:00', latest_at: '2026-12-29T23:59:00+10:00', used: 0, max: 2, refused_message: null, history: [],
};
const calendar = {
  enabled: true, source_id: 1, source_name: 'AIRE', eligible: true, needs_revision: false, can_publish: false, can_retry: false,
  cutoff_state: 'finalized', lock_mode: 'scheduled', cutoff_at: '2026-12-22T17:00:00+10:00', cutoff_source: 'policy',
  policy_cutoff_at: '2026-12-22T17:00:00+10:00', cutoff_override: null,
  cutoff_control: {
    available: false, lock_now_available: false, reset_available: false, earliest_at: '2026-12-23T09:15:00+10:00',
    latest_at: '2026-12-29T23:59:00+10:00', lock_now_available_at: '2026-12-16T00:00:00+10:00', unavailable_reason: 'Time tracking already locked this period',
  },
  lock_reopen: reopen,
} as AirePayrollCalendarState;

const entry = {
  override_id: 'r1', state: 'applied', reason: 'Give managers more time to approve the pending shifts', set_by_name: 'Alex Rivera',
  set_at: '2026-12-23T09:05:00+10:00', cutoff_at: '2026-12-26T12:00:00+10:00', previous_cutoff_at: '2026-12-22T17:00:00+10:00',
  superseded_payroll_batch_id: 'AIRE-PAY-20261222-0F15A1B2C3D4',
} as const;

function renderControl(state: AirePayrollCalendarState = calendar, onChanged = vi.fn()) {
  render(<AireLockTimeControl payPeriodId={42} calendar={state} companyId={1} clock={clock} now={now} onChanged={onChanged} />);
  return onChanged;
}

afterEach(() => { cleanup(); clockNow = now; mocks.capabilities = new Set(); mocks.reopen.mockReset(); });

describe('Reopen lock', () => {
  it('is offered only to people who can change the lock', () => {
    renderControl();
    expect(screen.queryByRole('button', { name: /Reopen lock/ })).toBeNull();
  });

  it('hides the lock card from other roles once hours are locked, unless a reopen is on record', () => {
    const locked = { ...calendar, finalized_batch: { payroll_batch_id: reopen.payroll_batch_id } } as unknown as AirePayrollCalendarState;
    renderControl(locked);
    expect(screen.queryByText('AIRE lock time')).toBeNull();
    cleanup();
    mocks.capabilities.add('manage_time_tracking_lock');
    renderControl(locked);
    expect(screen.getByRole('button', { name: /Reopen lock/ })).toBeTruthy();
  });

  it('needs a reason, states what happens, and posts the new lock time', async () => {
    mocks.capabilities.add('manage_time_tracking_lock');
    mocks.reopen.mockResolvedValue({ aire_payroll_calendar: calendar, idempotent: false });
    const onChanged = renderControl();
    const user = userEvent.setup();

    await user.click(screen.getByRole('button', { name: /Reopen lock/ }));
    const dialog = screen.getByRole('dialog', { name: 'Reopen the lock?' });
    expect(dialog.textContent).toContain("AIRE locked this period's hours at Tue, Dec 22 at 5:00 PM.");
    expect(dialog.textContent).toContain("They can't go into a pay run.");
    expect(dialog.textContent).toContain('You can reopen a period 2 times. 2 left.');
    const input = screen.getByLabelText(/New lock time/) as HTMLInputElement;
    expect(input.min).toBe('2026-12-23T09:15');
    expect(input.max).toBe('2026-12-29T23:59');

    await user.click(screen.getAllByRole('button', { name: 'Reopen lock' }).at(-1)!);
    expect(screen.getByRole('alert').textContent).toBe('Enter a reason of at least 10 characters.');

    await user.type(screen.getByLabelText(/Reason/), 'Managers still have shifts to approve');
    await user.clear(input);
    await user.type(input, '2026-12-30T09:00');
    await user.click(screen.getAllByRole('button', { name: 'Reopen lock' }).at(-1)!);
    expect(screen.getByRole('alert').textContent).toBe('Choose a time between Wed, Dec 23 at 9:15 AM and Tue, Dec 29 at 11:59 PM.');
    expect(mocks.reopen).not.toHaveBeenCalled();

    await user.clear(input);
    await user.type(input, '2026-12-26T12:00');
    await user.click(screen.getAllByRole('button', { name: 'Reopen lock' }).at(-1)!);
    await waitFor(() => expect(onChanged).toHaveBeenCalled());
    expect(mocks.reopen).toHaveBeenCalledWith(42, expect.objectContaining({ cutoff_at: '2026-12-26T12:00:00+10:00', reason: 'Managers still have shifts to approve',
      expected_payroll_batch_id: 'AIRE-PAY-20261222-0F15A1B2C3D4' }));
  });

  it('keeps the dialog open with the refusal when Payroll says no', async () => {
    mocks.capabilities.add('manage_time_tracking_lock');
    mocks.reopen.mockRejectedValue(new Error("These hours were already added to a pay run, so the lock can't be reopened. Use Pay late hours instead."));
    renderControl();
    const user = userEvent.setup();
    await user.click(screen.getByRole('button', { name: /Reopen lock/ }));
    await user.type(screen.getByLabelText(/New lock time/), '2026-12-26T12:00');
    await user.type(screen.getByLabelText(/Reason/), 'Managers still have shifts to approve');
    await user.click(screen.getAllByRole('button', { name: 'Reopen lock' }).at(-1)!);
    expect((await screen.findByRole('alert')).textContent).toContain('already added to a pay run');
    expect(screen.getByRole('dialog')).toBeTruthy();
  });

  it('explains why reopening is not available', () => {
    mocks.capabilities.add('manage_time_tracking_lock');
    renderControl({ ...calendar, lock_reopen: { ...reopen, available: false, unavailable_reason: "These hours were already added to a pay run, so the lock can't be reopened. Use Pay late hours instead." } });
    expect(screen.queryByRole('button', { name: /Reopen lock/ })).toBeNull();
    expect(screen.getByText(/Reopen lock isn't available\. These hours were already added to a pay run/)).toBeTruthy();
  });

  it('shows who reopened it, why, and the new lock to everyone', () => {
    renderControl({
      ...calendar, applied_cutoff_at: '2026-12-26T12:00:00+10:00', cutoff_at: '2026-12-26T12:00:00+10:00', cutoff_source: 'override',
      applied_cutoff_override: { action: 'reopen', reason: entry.reason, set_by_name: 'Alex Rivera', requested_via: 'cornerstone_payroll', policy_cutoff_at: '2026-12-22T17:00:00+10:00' },
      lock_reopen: { ...reopen, available: false, locked: false, used: 1, history: [entry] },
    });
    expect(screen.getByText('Locks Sat, Dec 26 at 12:00 PM')).toBeTruthy();
    expect(screen.getByText('Reopened by Alex Rivera on Wed, Dec 23 at 9:05 AM:')).toBeTruthy();
    expect(screen.getByText(/New lock Sat, Dec 26 at 12:00 PM/)).toBeTruthy();
    expect(screen.queryByText(/Changed by/)).toBeNull();
  });

  it('shows each refused reopen with its own message', () => {
    renderControl({ ...calendar, lock_reopen: { ...reopen, refused_message: 'Newest refusal', history: [
      { ...entry, override_id: 'r2', state: 'refused', refused_message: 'Newest refusal' },
      { ...entry, override_id: 'r1', state: 'refused', refused_message: 'Older refusal' },
    ] } });
    expect(screen.getByText("AIRE didn't reopen the lock: Newest refusal")).toBeTruthy();
    expect(screen.getByText("AIRE didn't reopen the lock: Older refusal")).toBeTruthy();
  });

  it('shows a reopen that can never be sent again as blocked, with its reason', () => {
    renderControl({ ...calendar, lock_reopen: { ...reopen, available: false, history: [
      { ...entry, state: 'blocked', blocked_message: 'Late hours from this period are already being paid, so this reopen won\'t be sent.' },
    ] } });
    expect(screen.getByText(/This reopen couldn.t finish: Late hours from this period/)).toBeTruthy();
    expect(screen.getByText(/stay out of pay runs until Cornerstone checks it/)).toBeTruthy();
  });

  it('shows a reopen still waiting for AIRE, and one AIRE refused', () => {
    renderControl({ ...calendar, lock_reopen: { ...reopen, available: false, history: [{ ...entry, state: 'pending' }] } });
    expect(screen.getByText(/Waiting for AIRE to confirm/)).toBeTruthy();
    cleanup();
    renderControl({ ...calendar, lock_reopen: { ...reopen, refused_message: 'A late-hours payment was recorded after the lock', history: [{ ...entry, state: 'refused' }] } });
    expect(screen.getByText("AIRE didn't reopen the lock: A late-hours payment was recorded after the lock")).toBeTruthy();
    expect(screen.getByText(/still stand/)).toBeTruthy();
  });
});
