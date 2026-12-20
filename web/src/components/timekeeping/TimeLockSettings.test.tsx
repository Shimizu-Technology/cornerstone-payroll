// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TimeLockSettings } from '@/components/timekeeping/TimeLockSettings';
import { ApiError } from '@/services/api';
import { timeLockSettingsApi, type TimeCutoffModeSettings, type TimeLockGrant } from '@/services/timekeeping-lock-settings';

vi.mock('@/services/timekeeping-lock-settings', () => ({
  timeLockSettingsApi: { mode: vi.fn(), changeMode: vi.fn(), grants: vi.fn(), grant: vi.fn(), revoke: vi.fn() },
}));

const api = vi.mocked(timeLockSettingsApi);
const settings = (over: Partial<TimeCutoffModeSettings> = {}): TimeCutoffModeSettings => ({
  mode: 'off', modes: ['off', 'remind', 'lock'], lock_enforced: false, version: 3, clock_on: true, ...over,
});
const grant = (over: Partial<TimeLockGrant> = {}): TimeLockGrant => ({
  id: '4', status: 'active', in_effect: true, kind: 'client', user: { id: '9', name: 'Demo Manager', email: 'manager@example.test' },
  reason: 'Runs payroll review', granted_by: 'Demo Admin', granted_at: '2026-12-10T10:00:00+10:00', expires_on: '2027-01-31',
  revoked_by: null, revoked_at: null, revocation_reason: null, ...over,
});

beforeEach(() => {
  api.mode.mockResolvedValue(settings());
  api.grants.mockResolvedValue({ grants: [], candidates: [{ id: '9', name: 'Demo Manager', email: 'manager@example.test', kind: 'client' }] });
});
afterEach(() => { cleanup(); vi.resetAllMocks(); });

describe('TimeLockSettings (W-D)', () => {
  it('saves a new mode with a reason and the version it was based on', async () => {
    api.changeMode.mockResolvedValue(settings({ mode: 'remind', version: 4 }));
    render(<TimeLockSettings />);
    expect(await screen.findByText(/Works like Remind for now/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Save time cutoff' })).toBeNull();

    fireEvent.click(screen.getByRole('radio', { name: /^Remind/ }));
    const save = screen.getByRole('button', { name: 'Save time cutoff' }) as HTMLButtonElement;
    expect(save.disabled).toBe(true);
    fireEvent.change(screen.getByLabelText(/Reason for the change/), { target: { value: ' Starting January ' } });
    fireEvent.click(save);

    expect(await screen.findByText('The time cutoff is set to Remind.')).toBeTruthy();
    expect(api.changeMode).toHaveBeenCalledWith({ mode: 'remind', reason: 'Starting January', expected_version: 3 }, expect.any(Function));
  });

  it('shows why a stale save failed, and reloads the version for the next one', async () => {
    api.changeMode.mockRejectedValueOnce(new ApiError('These settings changed. Refresh and try again.', 409));
    render(<TimeLockSettings />);
    fireEvent.click(await screen.findByRole('radio', { name: /^Lock/ }));
    fireEvent.change(screen.getByLabelText(/Reason for the change/), { target: { value: 'Stricter' } });
    let reloaded: (value: TimeCutoffModeSettings) => void = () => {};
    api.mode.mockReturnValue(new Promise((resolve) => { reloaded = resolve; }));
    fireEvent.click(screen.getByRole('button', { name: 'Save time cutoff' }));
    expect(await screen.findByText('These settings changed. Refresh and try again.')).toBeTruthy();
    await waitFor(() => expect(api.mode).toHaveBeenCalledTimes(2));
    // Save waits for the reload, so it can't send the old version again.
    const save = screen.getByRole('button', { name: 'Save time cutoff' }) as HTMLButtonElement;
    expect(save.disabled).toBe(true);
    reloaded(settings({ version: 5 }));
    await waitFor(() => expect(save.disabled).toBe(false));
    expect(api.changeMode).toHaveBeenCalledTimes(1);
    api.changeMode.mockResolvedValue(settings({ mode: 'lock', version: 6 }));
    fireEvent.click(save);
    await waitFor(() => expect(api.changeMode).toHaveBeenLastCalledWith(expect.objectContaining({ expected_version: 5 }), expect.any(Function)));
  });

  it('adds a person with a reason and an optional last day', async () => {
    api.grant.mockResolvedValue({ grant: grant() });
    render(<TimeLockSettings />);
    expect(await screen.findByText('Only organization admins can lock this client’s time.')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Add person' }));
    const dialog = await screen.findByRole('dialog', { name: 'Let someone lock time' });
    fireEvent.change(within(dialog).getByLabelText('Person'), { target: { value: '9' } });
    fireEvent.change(within(dialog).getByLabelText(/^Reason/), { target: { value: 'Runs payroll review' } });
    api.grants.mockResolvedValue({ grants: [grant()], candidates: [] });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Add person' }));

    expect(await screen.findByText('Demo Manager can now lock time for this client.')).toBeTruthy();
    expect(api.grant).toHaveBeenCalledWith({ user_id: '9', reason: 'Runs payroll review' }, expect.any(Function));
    expect(await screen.findByText(/Added by Demo Admin on Dec 10, 2026 · last day Jan 31, 2027 · Runs payroll review/)).toBeTruthy();
  });

  it('removes a person only with a reason, and flags one whose access no longer works', async () => {
    api.grants.mockResolvedValue({ grants: [grant({ in_effect: false })], candidates: [] });
    api.revoke.mockResolvedValue({ grant: grant({ status: 'revoked' }) });
    render(<TimeLockSettings />);
    expect(await screen.findByText('Not working now')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Remove Demo Manager' }));
    const dialog = await screen.findByRole('dialog', { name: 'Stop Demo Manager from locking time?' });
    expect((within(dialog).getByRole('button', { name: 'Remove' }) as HTMLButtonElement).disabled).toBe(true);
    expect(api.revoke).not.toHaveBeenCalled();
    fireEvent.change(within(dialog).getByLabelText(/^Reason/), { target: { value: 'Left the role' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Remove' }));
    expect(await screen.findByText('Demo Manager can no longer lock time for this client.')).toBeTruthy();
    expect(api.revoke).toHaveBeenCalledWith('4', 'Left the role', expect.any(Function));
  });

  it('offers a retry when a setting cannot be loaded', async () => {
    api.mode.mockRejectedValueOnce(new Error('offline'));
    render(<TimeLockSettings />);
    expect(await screen.findByText('The time cutoff setting couldn’t be loaded.')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByRole('radio', { name: /^Off/ })).toBeTruthy();
  });
});
