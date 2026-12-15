// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import api, { ApiError } from '@/services/api';
import {
  timekeepingKiosksApi,
  type AdminKioskCredential,
  type AdminKioskDevice,
  type CreateKioskDeviceResponse,
  type TimekeepingKiosksWorkspace,
} from '@/services/timekeeping-kiosks';
import { staffKioskPinHelpApi } from '@/services/timekeeping-kiosk-pins';
import TimekeepingKiosks from './TimekeepingKiosks';

const baseWorkspace: TimekeepingKiosksWorkspace = {
  company_id: 1,
  module_open: true,
  sites: [
    { id: '5', name: 'Tamuning Clinic', code: 'TAM', timezone: 'Pacific/Guam', status: 'active' },
  ],
  devices: [
    {
      id: '10',
      name: 'Lobby Tablet',
      site_id: '5',
      site_name: 'Tamuning Clinic',
      status: 'paired',
      expired: false,
      pairing_expired: false,
      pairing_expires_at: null,
      paired_at: '2026-12-05T08:00:00+10:00',
      expires_at: '2027-01-04T08:00:00+10:00',
      last_seen_at: '2026-12-05T08:10:00+10:00',
      revoked_at: null,
      revocation_reason: null,
      pin_locked_until: null,
      re_pair_required: false,
      active_session_present: false,
    },
  ],
  workers: [
    {
      employee_id: '21',
      full_name: 'Ana Cruz',
      status: 'active',
      credential: null,
      assigned_sites: [{ id: '5', name: 'Tamuning Clinic' }],
    },
  ],
};

function renderPage(path = '/timekeeping-kiosks') {
  return render(<FeedbackProvider><MemoryRouter initialEntries={[path]}><TimekeepingKiosks /></MemoryRouter></FeedbackProvider>);
}

// The app's shared toasts (portaled to the body, above dialogs).
function toastRegion(): HTMLElement {
  return screen.getByRole('region', { name: 'Notifications' });
}

function openTab(name: RegExp) {
  fireEvent.click(screen.getByRole('tab', { name }));
}

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (reason: unknown) => void;
  const promise = new Promise<T>((res, rej) => { resolve = res; reject = rej; });
  return { promise, resolve, reject };
}

const savedCredential: AdminKioskCredential = {
  id: '30',
  employee_id: '21',
  worker_code: 'W101',
  status: 'active',
  configured_at: '2026-12-05T08:15:00+10:00',
  disabled_at: null,
  locked_until: null,
};

describe('TimekeepingKiosks', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
    vi.spyOn(staffKioskPinHelpApi, 'getHelp').mockResolvedValue({
      scope: 'company', review_groups_assigned: true, module_open: true, can_reset: true, identification_mode: 'worker_code_and_pin', kiosk_pauses: { company_paused: false, paused_device_count: 0, requires_manager: false }, locked_count: 0, workers: [],
    });
  });

  afterEach(() => {
    cleanup();
  });

  it('creates a one-time pairing code, revokes a kiosk, and configures a worker PIN', async () => {
    vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(baseWorkspace);
    const createSpy = vi.spyOn(timekeepingKiosksApi, 'createDevice').mockResolvedValue({
      device: { ...baseWorkspace.devices[0], id: '11', name: 'Back Desk', status: 'pending_pairing' },
      pairing_code: 'K7M9P-2Q4WX',
      pairing_expires_at: '2026-12-05T08:25:00+10:00',
    });
    const revokeSpy = vi.spyOn(timekeepingKiosksApi, 'revokeDevice').mockResolvedValue({
      device: { ...baseWorkspace.devices[0], status: 'revoked' },
    });
    const credSpy = vi.spyOn(timekeepingKiosksApi, 'configureWorkerCredential').mockResolvedValue({
      credential: {
        id: '30',
        employee_id: '21',
        worker_code: 'W101',
        status: 'active',
        configured_at: '2026-12-05T08:15:00+10:00',
        disabled_at: null,
        locked_until: null,
      },
    });

    renderPage();

    await waitFor(() => {
      expect(screen.getByText('Time-clock kiosks')).toBeTruthy();
    });

    // Create pairing code
    fireEvent.change(screen.getByLabelText('Kiosk name'), { target: { value: 'Back Desk' } });
    fireEvent.click(screen.getByRole('button', { name: 'Create pairing code' }));

    await waitFor(() => {
      expect(screen.getByText('K7M9P-2Q4WX')).toBeTruthy();
    });
    expect(createSpy).toHaveBeenCalledWith({ site_id: '5', name: 'Back Desk' });

    // Revoke existing kiosk
    fireEvent.click(screen.getByRole('button', { name: 'Revoke kiosk' }));
    await waitFor(() => {
      expect(revokeSpy).toHaveBeenCalledWith('10', 'Revoked by site operator');
    });

    // Set worker PIN
    openTab(/Workers/);
    fireEvent.click(screen.getByRole('button', { name: 'Set PIN' }));
    fireEvent.change(screen.getByLabelText('Worker code'), { target: { value: 'W101' } });
    fireEvent.change(screen.getByLabelText('PIN (4–8 digits)'), { target: { value: '2468' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save' }));

    await waitFor(() => {
      expect(credSpy).toHaveBeenCalledWith('21', { worker_code: 'W101', pin: '2468' });
    });
  });

  it('replaces an expired pending pairing with a fresh code from the device row', async () => {
    const pending = { ...baseWorkspace.devices[0], status: 'pending_pairing' as const, paired_at: null, expires_at: null, pairing_expired: true, pairing_expires_at: '2026-12-01T00:00:00Z' };
    vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue({ ...baseWorkspace, kiosk_url: 'https://harbor.example.test/kiosk', devices: [pending] });
    const revoke = vi.spyOn(timekeepingKiosksApi, 'revokeDevice').mockResolvedValue({ device: { ...pending, status: 'revoked', revoked_at: '2026-12-09T00:00:00Z' } });
    vi.spyOn(timekeepingKiosksApi, 'createDevice').mockResolvedValue({
      device: { ...pending, id: '11', status: 'pending_pairing', pairing_expired: false, pairing_expires_at: '2026-12-11T00:00:00Z' },
      pairing_code: 'N3W-C0DE', pairing_expires_at: '2026-12-11T00:00:00Z',
    });
    renderPage();
    const row = await screen.findByTestId('device-row-10');
    fireEvent.click(within(row).getByRole('button', { name: 'New code' }));
    await waitFor(() => expect(revoke).toHaveBeenCalledWith('10', 'Pairing code replaced', { pendingOnly: true }));
    expect(await screen.findByText('N3W-C0DE')).toBeTruthy();
    expect(within(toastRegion()).getByText(`New pairing code ready for "${pending.name}".`)).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Copy link' })).toBeTruthy();
    expect(screen.getByText(/https:\/\/harbor\.example\.test\/kiosk/)).toBeTruthy();
    expect(screen.getByText(/Step 1:/)).toBeTruthy();
    expect(screen.getByText(/Step 3:/)).toBeTruthy();
  });

  describe('pairing follow-ups', () => {
    const issued = { ...baseWorkspace.devices[0], id: '11', name: 'Back Desk', status: 'pending_pairing' as const, paired_at: null, expires_at: null };
    const issuedPairing: CreateKioskDeviceResponse = { device: issued, pairing_code: 'K7M9P-2Q4WX', pairing_expires_at: '2099-01-01T00:00:00Z' };
    const waiting = { ...baseWorkspace, devices: [baseWorkspace.devices[0], issued] };
    const paired = { ...baseWorkspace, devices: [baseWorkspace.devices[0], { ...issued, status: 'paired' as const, paired_at: '2026-12-10T08:00:00+10:00' }] };

    async function issueCode() {
      fireEvent.change(await screen.findByLabelText('Kiosk name'), { target: { value: 'Back Desk' } });
      fireEvent.click(screen.getByRole('button', { name: 'Create pairing code' }));
      expect(await screen.findByText('K7M9P-2Q4WX')).toBeTruthy();
    }

    async function tick(ms: number) {
      await act(async () => { await vi.advanceTimersByTimeAsync(ms); });
    }

    afterEach(() => {
      vi.useRealTimers();
      Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => 'visible' });
    });

    it('checks every 15 seconds while the code is shown and flips to paired without a reload', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      const get = vi.spyOn(timekeepingKiosksApi, 'getWorkspace')
        .mockResolvedValueOnce(baseWorkspace)
        .mockResolvedValueOnce(waiting)
        .mockResolvedValueOnce(waiting)
        .mockResolvedValue(paired);
      vi.spyOn(timekeepingKiosksApi, 'createDevice').mockResolvedValue(issuedPairing);
      renderPage();
      await issueCode();
      expect(within(screen.getByRole('region', { name: 'New kiosk pairing code' })).getByRole('button', { name: 'New code' })).toBeTruthy();
      expect(get).toHaveBeenCalledTimes(2);

      await tick(15_000);
      expect(get).toHaveBeenCalledTimes(3);
      expect(screen.getByText('K7M9P-2Q4WX')).toBeTruthy();

      await tick(15_000);
      expect(await screen.findByText('Back Desk is paired and ready.')).toBeTruthy();
      expect(screen.queryByText('K7M9P-2Q4WX')).toBeNull();
      expect(screen.queryByRole('region', { name: 'New kiosk pairing code' })).toBeNull();
      expect(screen.queryByRole('button', { name: 'New code' })).toBeNull();
      const callsWhenPaired = get.mock.calls.length;

      // Paired: no more checks.
      await tick(60_000);
      expect(get).toHaveBeenCalledTimes(callsWhenPaired);
      fireEvent.click(screen.getByRole('button', { name: 'Done' }));
      expect(screen.queryByText('Back Desk is paired and ready.')).toBeNull();
    });

    it('skips checks while the tab is hidden and stops when the page closes', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      const get = vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValueOnce(baseWorkspace).mockResolvedValue(waiting);
      vi.spyOn(timekeepingKiosksApi, 'createDevice').mockResolvedValue(issuedPairing);
      const { unmount } = renderPage();
      await issueCode();
      expect(get).toHaveBeenCalledTimes(2);

      Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => 'hidden' });
      await tick(45_000);
      expect(get).toHaveBeenCalledTimes(2);

      Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => 'visible' });
      await tick(15_000);
      expect(get).toHaveBeenCalledTimes(3);

      unmount();
      await tick(60_000);
      expect(get).toHaveBeenCalledTimes(3);
    });

    it('stops the 15s pairing follow-up once the code is revoked and returns to 30s live refresh', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      const get = vi.spyOn(timekeepingKiosksApi, 'getWorkspace')
        .mockResolvedValueOnce(baseWorkspace)
        .mockResolvedValueOnce(waiting)
        .mockResolvedValue({ ...baseWorkspace, devices: [baseWorkspace.devices[0], { ...issued, status: 'revoked' as const }] });
      vi.spyOn(timekeepingKiosksApi, 'createDevice').mockResolvedValue(issuedPairing);
      vi.spyOn(timekeepingKiosksApi, 'revokeDevice').mockResolvedValue({ device: { ...issued, status: 'revoked' } });
      renderPage();
      await issueCode();
      fireEvent.click(within(await screen.findByTestId('device-row-11')).getByRole('button', { name: 'Revoke kiosk' }));
      await waitFor(() => expect(screen.queryByText('K7M9P-2Q4WX')).toBeNull());
      const callsAfterRevoke = get.mock.calls.length;

      // 15s pairing follow-up no longer fires.
      await tick(20_000);
      expect(get).toHaveBeenCalledTimes(callsAfterRevoke);

      // Standard 30s live refresh resumes cleanly.
      await tick(10_000);
      expect(get).toHaveBeenCalledTimes(callsAfterRevoke + 1);
    });

    it('sends no unconditional revoke for a device that paired after the page loaded', async () => {
      const pending = { ...baseWorkspace.devices[0], status: 'pending_pairing' as const, paired_at: null, expires_at: null };
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace')
        .mockResolvedValueOnce({ ...baseWorkspace, devices: [pending] })
        .mockResolvedValue(baseWorkspace);
      const revoke = vi.spyOn(timekeepingKiosksApi, 'revokeDevice').mockRejectedValue(new ApiError(
        'This time clock is already paired. Refresh the list before revoking it.', 409, undefined,
        { code: 'already_paired', error: 'This time clock is already paired. Refresh the list before revoking it.' },
      ));
      const create = vi.spyOn(timekeepingKiosksApi, 'createDevice');
      renderPage();
      fireEvent.click(within(await screen.findByTestId('device-row-10')).getByRole('button', { name: 'New code' }));
      expect(await screen.findByText('This time clock is already paired. Refresh the list before revoking it.')).toBeTruthy();
      // The only revoke is the pending-only one the server refused, and no new code is made.
      expect(revoke).toHaveBeenCalledTimes(1);
      expect(revoke).toHaveBeenCalledWith('10', 'Pairing code replaced', { pendingOnly: true });
      expect(create).not.toHaveBeenCalled();
      await waitFor(() => expect(screen.getByTestId('device-status-10').textContent).toBe('Paired'));
      expect(within(screen.getByTestId('device-row-10')).queryByRole('button', { name: 'New code' })).toBeNull();
    });

    it('refreshes and lets the admin retry when the old code is revoked but the new one fails', async () => {
      const pending = { ...baseWorkspace.devices[0], status: 'pending_pairing' as const, name: 'Front Tablet', paired_at: null, expires_at: null };
      const get = vi.spyOn(timekeepingKiosksApi, 'getWorkspace')
        .mockResolvedValueOnce({ ...baseWorkspace, devices: [pending] })
        .mockResolvedValue({ ...baseWorkspace, devices: [{ ...pending, status: 'revoked' as const }] });
      vi.spyOn(timekeepingKiosksApi, 'revokeDevice').mockResolvedValue({ device: { ...pending, status: 'revoked' } });
      const create = vi.spyOn(timekeepingKiosksApi, 'createDevice')
        .mockRejectedValueOnce(new Error('Server busy.'))
        .mockResolvedValueOnce({ ...issuedPairing, device: { ...issued, name: 'Front Tablet' } });
      renderPage();
      fireEvent.click(within(await screen.findByTestId('device-row-10')).getByRole('button', { name: 'New code' }));
      expect(await screen.findByText('Server busy. The previous pending code was revoked; create a new code above.')).toBeTruthy();
      expect(get).toHaveBeenCalledTimes(2);
      const revokedToggle = await screen.findByTestId('revoked-kiosks-section-toggle');
      expect(revokedToggle.getAttribute('aria-expanded')).toBe('false');
      expect(screen.queryByTestId('device-row-10')).toBeNull();
      fireEvent.click(revokedToggle);
      await waitFor(() => expect(screen.getByTestId('device-status-10').textContent).toBe('Revoked'));
      expect(within(screen.getByTestId('device-row-10')).queryByRole('button', { name: 'New code' })).toBeNull();

      fireEvent.change(screen.getByLabelText('Kiosk name'), { target: { value: 'Front Tablet' } });
      fireEvent.click(screen.getByRole('button', { name: 'Create pairing code' }));
      expect(await screen.findByText('K7M9P-2Q4WX')).toBeTruthy();
      expect(create).toHaveBeenLastCalledWith({ site_id: '5', name: 'Front Tablet' });
    });

    it('reports a copied kiosk link only after the clipboard write resolves', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue({ ...baseWorkspace, kiosk_url: 'https://harbor.example.test/kiosk' });
      vi.spyOn(timekeepingKiosksApi, 'createDevice').mockResolvedValue(issuedPairing);
      const write = deferred<void>();
      const writeText = vi.fn().mockReturnValueOnce(write.promise).mockRejectedValueOnce(new Error('denied'));
      Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText } });
      renderPage();
      await issueCode();

      fireEvent.click(screen.getByRole('button', { name: 'Copy link' }));
      expect(writeText).toHaveBeenCalledWith('https://harbor.example.test/kiosk');
      await act(async () => { await Promise.resolve(); });
      expect(screen.queryByText('Time clock link copied.')).toBeNull();
      write.resolve();
      expect(await screen.findByText('Time clock link copied.')).toBeTruthy();

      fireEvent.click(screen.getByRole('button', { name: 'Copy link' }));
      expect(await screen.findByText('Could not copy automatically. Copy the link shown in Step 1.')).toBeTruthy();
      // The shared toasts stack, newest first, so the refusal sits above the earlier success.
      const messages = within(toastRegion()).getAllByText(/Could not copy automatically|Time clock link copied/).map((node) => node.textContent);
      expect(messages[0]).toBe('Could not copy automatically. Copy the link shown in Step 1.');
    });
  });

  it('marks a pairing from an earlier activation as re-pair required and removes it', async () => {
    const stale = {
      ...baseWorkspace.devices[0],
      id: '12',
      name: 'Old Lobby Tablet',
      re_pair_required: true,
    };
    const stalePending = {
      ...baseWorkspace.devices[0],
      id: '13',
      name: 'Old Unpaired Tablet',
      status: 'pending_pairing' as const,
      paired_at: null,
      re_pair_required: true,
    };
    vi.spyOn(timekeepingKiosksApi, 'getWorkspace')
      .mockResolvedValueOnce({ ...baseWorkspace, devices: [baseWorkspace.devices[0], stale, stalePending] })
      .mockResolvedValue({
        ...baseWorkspace,
        devices: [baseWorkspace.devices[0], { ...stale, status: 'revoked', re_pair_required: false }, stalePending],
      });
    const revokeSpy = vi.spyOn(timekeepingKiosksApi, 'revokeDevice').mockResolvedValue({
      device: { ...stale, status: 'revoked', re_pair_required: false },
    });

    renderPage();

    await waitFor(() => {
      expect(screen.getByText('Old Lobby Tablet')).toBeTruthy();
    });
    expect(screen.getAllByText('Re-pair required')).toHaveLength(2);
    expect(screen.getByText('Paired')).toBeTruthy();
    expect(screen.queryByText('Pending pairing')).toBeNull();
    expect(screen.getAllByRole('button', { name: 'Remove old pairing' })).toHaveLength(2);

    fireEvent.click(screen.getAllByRole('button', { name: 'Remove old pairing' })[0]);
    await waitFor(() => {
      expect(revokeSpy).toHaveBeenCalledWith('12', 'Old pairing removed; re-pair required');
    });
    await waitFor(() => {
      expect(screen.getByText(/Removed old pairing for "Old Lobby Tablet"/)).toBeTruthy();
    });
    expect(screen.getAllByRole('button', { name: 'Remove old pairing' })).toHaveLength(1);
  });

  it('keeps revoke and disable available while the switch is paused but hides new pairings and PINs', async () => {
    vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue({
      ...baseWorkspace,
      module_open: false,
      workers: [{
        ...baseWorkspace.workers[0],
        credential: {
          id: '30',
          employee_id: '21',
          worker_code: 'W101',
          status: 'active',
          configured_at: '2026-12-05T08:15:00+10:00',
          disabled_at: null,
          locked_until: null,
        },
      }],
    });
    const revokeSpy = vi.spyOn(timekeepingKiosksApi, 'revokeDevice').mockResolvedValue({
      device: { ...baseWorkspace.devices[0], status: 'revoked' },
    });

    renderPage();

    await waitFor(() => {
      expect(screen.getByText(/Phone clock is paused/)).toBeTruthy();
    });
    expect(screen.queryByRole('button', { name: 'Create pairing code' })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Revoke kiosk' }));
    await waitFor(() => {
      expect(revokeSpy).toHaveBeenCalledWith('10', 'Revoked by site operator');
    });

    openTab(/Workers/);
    expect(screen.queryByRole('button', { name: 'Update PIN' })).toBeNull();
    expect(screen.getByRole('button', { name: 'Disable' })).toBeTruthy();
  });

  it('shows loading, then the load error', async () => {
    const pending = deferred<TimekeepingKiosksWorkspace>();
    vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockReturnValue(pending.promise);

    renderPage();
    expect(screen.getByRole('status').textContent).toContain('Loading site kiosks');

    pending.reject(new Error('Phone clock is switched off for this company.'));
    await waitFor(() => {
      expect(screen.getByRole('alert').textContent).toContain('switched off');
    });
  });

  it('explains empty sites, kiosks and workers and offers no pairing form without a site', async () => {
    vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue({
      ...baseWorkspace,
      sites: [],
      devices: [],
      workers: [],
    });

    renderPage();

    await waitFor(() => {
      expect(screen.getByText(/Create an active site/)).toBeTruthy();
    });
    expect(screen.queryByRole('button', { name: 'Create pairing code' })).toBeNull();
    expect(screen.getByText('No kiosks paired yet.')).toBeTruthy();
    openTab(/Workers/);
    expect(screen.getByText('No workers found in this company.')).toBeTruthy();
  });

  it('keeps a newer pairing code and the refreshed list when an older revoke and load finish late', async () => {
    const revoked = { ...baseWorkspace.devices[0], status: 'revoked' as const };
    const second = deferred<TimekeepingKiosksWorkspace>();
    const third = deferred<TimekeepingKiosksWorkspace>();
    vi.spyOn(timekeepingKiosksApi, 'getWorkspace')
      .mockResolvedValueOnce(baseWorkspace)
      .mockReturnValueOnce(second.promise)
      .mockReturnValueOnce(third.promise);
    const revoke = deferred<{ device: AdminKioskDevice }>();
    vi.spyOn(timekeepingKiosksApi, 'revokeDevice').mockReturnValue(revoke.promise);
    const newPairing: CreateKioskDeviceResponse = {
      device: { ...baseWorkspace.devices[0], id: '11', name: 'Back Desk', status: 'pending_pairing' },
      pairing_code: 'B4CKD-3SK00',
      pairing_expires_at: '2026-12-05T08:25:00+10:00',
    };
    vi.spyOn(timekeepingKiosksApi, 'createDevice').mockResolvedValue(newPairing);

    renderPage();
    await waitFor(() => {
      expect(screen.getByText('Lobby Tablet')).toBeTruthy();
    });

    fireEvent.click(screen.getByRole('button', { name: 'Revoke kiosk' }));
    fireEvent.change(screen.getByLabelText('Kiosk name'), { target: { value: 'Back Desk' } });
    fireEvent.click(screen.getByRole('button', { name: 'Create pairing code' }));
    await waitFor(() => {
      expect(screen.getByText('B4CKD-3SK00')).toBeTruthy();
    });

    // The revoke for Lobby Tablet finishes after Back Desk's code was issued.
    revoke.resolve({ device: revoked });
    await waitFor(() => {
      expect(screen.getByText(/Revoked kiosk "Lobby Tablet"/)).toBeTruthy();
    });
    expect(screen.getByText('B4CKD-3SK00')).toBeTruthy();

    // The post-revoke load lands first; the older post-create load must not replace it.
    third.resolve({ ...baseWorkspace, devices: [revoked, newPairing.device] });
    const revokedToggle = await screen.findByTestId('revoked-kiosks-section-toggle');
    fireEvent.click(revokedToggle);
    await waitFor(() => {
      expect(screen.getByTestId('device-status-10').textContent).toBe('Revoked');
    });
    second.resolve(baseWorkspace);
    await Promise.resolve();
    await waitFor(() => {
      expect(screen.getByTestId('device-status-10').textContent).toBe('Revoked');
    });
  });

  it('keeps the worker editor fixed while a credential save is in flight', async () => {
    vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue({
      ...baseWorkspace,
      workers: [
        baseWorkspace.workers[0],
        { employee_id: '22', full_name: 'Ben Santos', status: 'active', credential: null, assigned_sites: [] },
      ],
    });
    const save = deferred<{ credential: AdminKioskCredential }>();
    vi.spyOn(timekeepingKiosksApi, 'configureWorkerCredential').mockReturnValue(save.promise);

    renderPage('/timekeeping-kiosks?tab=workers');
    await waitFor(() => {
      expect(screen.getByText('Ben Santos')).toBeTruthy();
    });

    fireEvent.click(screen.getAllByRole('button', { name: 'Set PIN' })[0]);
    fireEvent.change(screen.getByLabelText('Worker code'), { target: { value: 'W101' } });
    fireEvent.change(screen.getByLabelText('PIN (4–8 digits)'), { target: { value: '2468' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save' }));

    await waitFor(() => {
      expect(screen.getByRole('button', { name: 'Saving…' })).toBeTruthy();
    });
    for (const button of screen.getAllByRole('button', { name: 'Set PIN' })) {
      expect((button as HTMLButtonElement).disabled).toBe(true);
    }
    expect((screen.getByRole('button', { name: 'Cancel' }) as HTMLButtonElement).disabled).toBe(true);

    save.resolve({ credential: savedCredential });
    await waitFor(() => {
      expect(screen.getByText('Saved worker kiosk credential.')).toBeTruthy();
    });
    expect(screen.queryByLabelText('Worker code')).toBeNull();
  });
  it('reloads the PIN help panel after a credential save on the same page (#877)', async () => {
    vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(baseWorkspace);
    vi.spyOn(timekeepingKiosksApi, 'configureWorkerCredential').mockResolvedValue({ credential: savedCredential });
    const helpSpy = vi.spyOn(staffKioskPinHelpApi, 'getHelp');
    renderPage();
    await screen.findByRole('heading', { name: 'Time clock PINs' });
    await waitFor(() => expect(helpSpy).toHaveBeenCalledTimes(1));

    openTab(/Workers/);
    fireEvent.click(screen.getByRole('button', { name: 'Set PIN' }));
    fireEvent.change(screen.getByLabelText('Worker code'), { target: { value: 'W101' } });
    fireEvent.change(screen.getByLabelText('PIN (4–8 digits)'), { target: { value: '2468' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save' }));
    await screen.findByText('Saved worker kiosk credential.');
    await waitFor(() => expect(helpSpy).toHaveBeenCalledTimes(2));
  });

  it('puts the locked-PIN alert and PIN help on the page (#877)', async () => {
    vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(baseWorkspace);
    vi.spyOn(staffKioskPinHelpApi, 'getHelp').mockResolvedValue({
      scope: 'company', review_groups_assigned: true, module_open: true, can_reset: true, identification_mode: 'worker_code_and_pin', kiosk_pauses: { company_paused: false, paused_device_count: 0, requires_manager: false }, locked_count: 1,
      workers: [{ employee_id: '21', full_name: 'Ana Cruz', worker_code: 'W101', locked_until: '2026-12-07T23:15:00Z' }],
    });
    renderPage();
    expect(await screen.findByRole('heading', { name: 'Time clock PINs' })).toBeTruthy();
    expect((await screen.findByRole('alert')).textContent).toContain('1 worker is locked out of the time clock');
    expect(screen.getByRole('button', { name: "Unlock Ana Cruz's number" })).toBeTruthy();
  });

  describe('revoked kiosks archived section', () => {
    const revokedDevice: AdminKioskDevice = {
      ...baseWorkspace.devices[0],
      id: '99',
      name: 'Audit Tablet 20261210',
      status: 'revoked',
      paired_at: '2026-12-01T08:00:00+10:00',
      expires_at: null,
      revoked_at: '2026-12-10T14:15:00+10:00',
      revocation_reason: 'Revoked by site operator',
    };

    it('keeps revoked devices collapsed by default while showing active devices in the primary table', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue({
        ...baseWorkspace,
        devices: [baseWorkspace.devices[0], revokedDevice],
      });

      renderPage();

      await screen.findByTestId('device-row-10');
      expect(screen.queryByTestId('device-row-99')).toBeNull();
      expect(screen.queryByText('Audit Tablet 20261210')).toBeNull();

      const toggle = screen.getByTestId('revoked-kiosks-section-toggle');
      expect(toggle.getAttribute('aria-expanded')).toBe('false');
      expect(toggle.textContent).toContain('Revoked');
      expect(toggle.textContent).toContain('(1)');
      expect(toggle.textContent).toContain('Kept for audit history');

      fireEvent.click(toggle);
      expect(toggle.getAttribute('aria-expanded')).toBe('true');

      const revokedRow = screen.getByTestId('device-row-99');
      expect(within(revokedRow).getByText('Audit Tablet 20261210')).toBeTruthy();
      expect(within(revokedRow).getByText('Tamuning Clinic')).toBeTruthy();
      expect(within(revokedRow).getByTestId('device-status-99').textContent).toBe('Revoked');
      expect(within(revokedRow).getByText('Revoked by site operator')).toBeTruthy();
      expect(within(revokedRow).getByText(/Revoked Dec 10, 2026/)).toBeTruthy();
    });

    it('shows the pairing empty state instead of a wall of revoked rows when 0 active kiosks exist', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue({
        ...baseWorkspace,
        devices: [
          revokedDevice,
          { ...revokedDevice, id: '100', name: 'Audit Tablet 20261210 B', revocation_reason: null },
        ],
      });

      renderPage();

      await screen.findByTestId('devices-empty-state');
      expect(screen.getByText('No kiosks paired yet.')).toBeTruthy();
      expect(screen.getByText(/Create a pairing code in Pair a new kiosk above/)).toBeTruthy();
      expect(screen.queryByTestId('devices-table-scroll')).toBeNull();
      expect(screen.queryByText('Audit Tablet 20261210')).toBeNull();

      const toggle = screen.getByTestId('revoked-kiosks-section-toggle');
      expect(toggle.getAttribute('aria-expanded')).toBe('false');
      expect(toggle.textContent).toContain('(2)');

      fireEvent.click(toggle);
      expect(screen.getByText('Audit Tablet 20261210')).toBeTruthy();
      expect(screen.getByText('Audit Tablet 20261210 B')).toBeTruthy();
    });

    it('omits the revoked section when there are no revoked kiosks', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(baseWorkspace);

      renderPage();

      await screen.findByTestId('device-row-10');
      expect(screen.queryByTestId('revoked-kiosks-section')).toBeNull();
    });
  });

  describe('site management shortcut and kiosk site reassignment (p1.16)', () => {
    const secondSite = {
      id: '6',
      name: 'Hagatna Annex',
      code: 'HAG',
      timezone: 'Pacific/Guam',
      status: 'active' as const,
    };

    it('links to Manage sites and hides Change site when only one active site exists', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(baseWorkspace);

      renderPage();

      const row = await screen.findByTestId('device-row-10');
      const manageLink = screen.getByRole('link', { name: 'Manage sites' });
      expect(manageLink.getAttribute('href')).toBe('/companies/1/timekeeping-assignments');
      expect(within(row).queryByRole('button', { name: 'Change site' })).toBeNull();
    });

    it('moves a paired kiosk to another active site with warning copy, inline error handling, and success toast', async () => {
      const twoSiteWorkspace: TimekeepingKiosksWorkspace = {
        ...baseWorkspace,
        sites: [...baseWorkspace.sites, secondSite],
      };
      const movedDevice: AdminKioskDevice = {
        ...baseWorkspace.devices[0],
        id: '15',
        site_id: '6',
        site_name: 'Hagatna Annex',
      };
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace')
        .mockResolvedValueOnce(twoSiteWorkspace)
        .mockResolvedValue({ ...twoSiteWorkspace, devices: [movedDevice] });
      const changeSiteSpy = vi.spyOn(timekeepingKiosksApi, 'changeDeviceSite')
        .mockRejectedValueOnce(new ApiError('Archived sites can’t receive time clocks.', 422))
        .mockResolvedValueOnce({ device: movedDevice });

      renderPage();

      const row = await screen.findByTestId('device-row-10');
      fireEvent.click(within(row).getByRole('button', { name: 'Change site' }));

      const dialog = await screen.findByRole('dialog');
      expect(within(dialog).getByText('Change site for Lobby Tablet')).toBeTruthy();
      expect(
        within(dialog).getByText(
          'Moving a time clock signs out anyone currently on its screen. Past shifts stay on the original site.',
        ),
      ).toBeTruthy();

      const select = within(dialog).getByLabelText<HTMLSelectElement>('New site');
      expect(select.value).toBe('6');

      // First attempt fails and displays error inline inside the dialog.
      fireEvent.click(within(dialog).getByRole('button', { name: 'Move time clock' }));
      await waitFor(() => {
        expect(within(dialog).getByRole('alert').textContent).toContain('Archived sites can’t receive time clocks.');
      });

      // Second attempt succeeds, closes dialog, shows toast, and reloads workspace.
      fireEvent.click(within(dialog).getByRole('button', { name: 'Move time clock' }));
      await waitFor(() => {
        expect(changeSiteSpy).toHaveBeenLastCalledWith('10', '6');
      });
      expect(within(toastRegion()).getByText('Moved "Lobby Tablet" to Hagatna Annex.')).toBeTruthy();
      const updatedRow = await screen.findByTestId('device-row-15');
      expect(within(updatedRow).getByText('Hagatna Annex')).toBeTruthy();
    });

    it('applies the moved device ID and site immediately even if the post-move workspace refresh fails', async () => {
      const twoSiteWorkspace: TimekeepingKiosksWorkspace = {
        ...baseWorkspace,
        sites: [...baseWorkspace.sites, secondSite],
      };
      const movedDevice: AdminKioskDevice = {
        ...baseWorkspace.devices[0],
        id: '15',
        site_id: '6',
        site_name: 'Hagatna Annex',
      };
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace')
        .mockResolvedValueOnce(twoSiteWorkspace)
        .mockRejectedValueOnce(new Error('Refresh failed'));
      vi.spyOn(timekeepingKiosksApi, 'changeDeviceSite').mockResolvedValueOnce({ device: movedDevice });
      const revokeSpy = vi.spyOn(timekeepingKiosksApi, 'revokeDevice').mockResolvedValueOnce({
        device: { ...movedDevice, status: 'revoked' },
      });

      renderPage();

      const row = await screen.findByTestId('device-row-10');
      fireEvent.click(within(row).getByRole('button', { name: 'Change site' }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.click(within(dialog).getByRole('button', { name: 'Move time clock' }));

      // Even though reload failed, the live row shows the moved device (id 15) and new site,
      // and the revoked predecessor (id 10) is collapsed into Revoked (1).
      const movedRow = await screen.findByTestId('device-row-15');
      expect(within(movedRow).getByText('Hagatna Annex')).toBeTruthy();
      expect(screen.queryByTestId('device-row-10')).toBeNull();
      expect(screen.getByTestId('revoked-kiosks-section-toggle').textContent).toContain('(1)');

      // A follow-up Revoke targets the new device ID ('15'), not the already-revoked old ID ('10').
      fireEvent.click(within(movedRow).getByRole('button', { name: 'Revoke kiosk' }));
      await waitFor(() => {
        expect(revokeSpy).toHaveBeenCalledWith('15', 'Revoked by site operator');
      });
    });
  });

  describe('live background refresh (useLiveRefresh)', () => {
    afterEach(() => {
      vi.useRealTimers();
    });

    it('silently refreshes kiosk statuses every 30s without flashing loading or error toasts on failure', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      const updatedWorkspace: TimekeepingKiosksWorkspace = {
        ...baseWorkspace,
        unsaved_open_count: 2,
        devices: [
          ...baseWorkspace.devices,
          {
            ...baseWorkspace.devices[0],
            id: '12',
            name: 'Kitchen Tablet',
            status: 'paired',
          },
        ],
      };
      const getSpy = vi.spyOn(timekeepingKiosksApi, 'getWorkspace')
        .mockResolvedValueOnce(baseWorkspace)
        .mockResolvedValueOnce(updatedWorkspace)
        .mockRejectedValueOnce(new Error('Background kiosk fetch failed'));

      renderPage();
      expect(await screen.findByTestId('device-row-10')).toBeTruthy();
      expect(getSpy).toHaveBeenCalledTimes(1);

      await act(async () => {
        await vi.advanceTimersByTimeAsync(30_000);
      });
      expect(getSpy).toHaveBeenCalledTimes(2);
      expect(screen.queryByText('Loading site kiosks…')).toBeNull();
      expect(await screen.findByTestId('device-row-12')).toBeTruthy();
      expect(screen.getByTestId('kiosk-tab-count-unsaved').textContent).toBe('2');

      // Background failure stays silent: existing kiosks stay visible and no error toast appears.
      await act(async () => {
        await vi.advanceTimersByTimeAsync(30_000);
      });
      expect(getSpy).toHaveBeenCalledTimes(3);
      expect(screen.getByTestId('device-row-12')).toBeTruthy();
      expect(screen.queryByText('Background kiosk fetch failed')).toBeNull();
    });

    it('pauses live polling while the Change site modal is open or Settings has unsaved edits', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      const twoSiteWorkspace: TimekeepingKiosksWorkspace = {
        ...baseWorkspace,
        sites: [
          ...baseWorkspace.sites,
          { id: '6', name: 'Hagatna Annex', code: 'HAG', timezone: 'Pacific/Guam', status: 'active' },
        ],
        settings: {
          identification_mode: 'worker_code_and_pin',
          break_types: ['paid_rest', 'unpaid_meal'],
          pairing_duration_days: 30,
        },
      };
      const getSpy = vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(twoSiteWorkspace);

      renderPage();
      const row = await screen.findByTestId('device-row-10');
      expect(getSpy).toHaveBeenCalledTimes(1);

      // Open site-move modal -> pauses live refresh
      fireEvent.click(within(row).getByRole('button', { name: 'Change site' }));
      expect(await screen.findByRole('dialog')).toBeTruthy();
      await act(async () => {
        await vi.advanceTimersByTimeAsync(90_000);
      });
      expect(getSpy).toHaveBeenCalledTimes(1);

      // Close modal -> resumes on 30s cadence
      fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      await act(async () => {
        await vi.advanceTimersByTimeAsync(30_000);
      });
      expect(getSpy).toHaveBeenCalledTimes(2);

      // Dirty settings form -> pauses live refresh
      vi.spyOn(api, 'get').mockResolvedValue({
        version: 4, break_types: ['paid_rest', 'unpaid_meal'],
        settings: { rest_break_minutes: 10, minimum_unpaid_meal_minutes: 30,
          long_rest_threshold_minutes: 20, long_meal_threshold_minutes: 60 },
      });
      openTab(/Settings/);
      const mealCheckbox = await screen.findByRole('checkbox', { name: /Lunch break/ });
      fireEvent.click(mealCheckbox);
      await act(async () => {
        await vi.advanceTimersByTimeAsync(90_000);
      });
      expect(getSpy).toHaveBeenCalledTimes(2);
    });

    it('updates Didn’t save rows silently every 30s and pauses while the Mark handled dialog is open', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      const unsavedOne = {
        id: 'u1',
        worker: { employee_id: '21', display_name: 'Ana Cruz' },
        action_kind: 'clock_in' as const,
        at: '2026-12-10T08:05:00+10:00',
        outcome: 'dropped' as const,
        outcome_reason: 'Connection lost',
        site: { id: '5', name: 'Tamuning Clinic' },
        tablet: { id: '10', name: 'Lobby Tablet' },
        worker_told_at: null,
        leaving_reported_at: null,
        handled: null,
      };
      const unsavedTwo = {
        ...unsavedOne,
        id: 'u2',
        worker: { employee_id: '22', display_name: 'Marco Reyes' },
      };

      const getSpy = vi.spyOn(timekeepingKiosksApi, 'getWorkspace')
        .mockResolvedValueOnce({ ...baseWorkspace, unsaved_open_count: 1 })
        .mockResolvedValue({ ...baseWorkspace, unsaved_open_count: 2 });
      const unsavedSpy = vi.spyOn(timekeepingKiosksApi, 'listUnsavedActions')
        .mockResolvedValueOnce({ unsaved_actions: [unsavedOne], next_cursor: null })
        .mockResolvedValue({ unsaved_actions: [unsavedTwo, unsavedOne], next_cursor: null });

      renderPage('/timekeeping-kiosks?tab=unsaved');
      expect(await screen.findByTestId('unsaved-row-u1')).toBeTruthy();
      expect(getSpy).toHaveBeenCalledTimes(1);
      expect(unsavedSpy).toHaveBeenCalledTimes(1);
      await act(async () => {});

      // 30s silent poll updates Didn't save items without flashing Loading…
      await act(async () => {
        await vi.advanceTimersByTimeAsync(30_000);
      });
      expect(getSpy).toHaveBeenCalledTimes(2);
      expect(unsavedSpy).toHaveBeenCalledTimes(2);
      expect(await screen.findByTestId('unsaved-row-u2')).toBeTruthy();

      // Open Mark handled dialog -> pauses live refresh
      fireEvent.click(within(screen.getByTestId('unsaved-row-u2')).getByRole('button', { name: 'Mark handled' }));
      expect(await screen.findByRole('dialog')).toBeTruthy();
      await act(async () => {
        await vi.advanceTimersByTimeAsync(90_000);
      });
      expect(getSpy).toHaveBeenCalledTimes(2);
      expect(unsavedSpy).toHaveBeenCalledTimes(2);
    });
  });
});
