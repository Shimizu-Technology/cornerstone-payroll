// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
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
  return render(<MemoryRouter initialEntries={[path]}><TimekeepingKiosks /></MemoryRouter>);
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
      expect(screen.getByText('Site Kiosks')).toBeTruthy();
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
    expect(within(screen.getByTestId('kiosk-toast-region')).getByText(`New pairing code ready for "${pending.name}".`)).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Copy link' })).toBeTruthy();
    expect(screen.getByText(/https:\/\/harbor\.example\.test\/kiosk/)).toBeTruthy();
    expect(screen.getByText(/Step 1:/)).toBeTruthy();
    expect(screen.getByText(/Step 3:/)).toBeTruthy();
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
});
