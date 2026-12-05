// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { timekeepingKiosksApi, type TimekeepingKiosksWorkspace } from '@/services/timekeeping-kiosks';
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

describe('TimekeepingKiosks', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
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

    render(<TimekeepingKiosks />);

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
    fireEvent.click(screen.getByRole('button', { name: 'Set PIN' }));
    fireEvent.change(screen.getByLabelText('Worker code'), { target: { value: 'W101' } });
    fireEvent.change(screen.getByLabelText('PIN (4–8 digits)'), { target: { value: '2468' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save' }));

    await waitFor(() => {
      expect(credSpy).toHaveBeenCalledWith('21', { worker_code: 'W101', pin: '2468' });
    });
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

    render(<TimekeepingKiosks />);

    await waitFor(() => {
      expect(screen.getByText(/Phone clock is paused/)).toBeTruthy();
    });
    expect(screen.queryByRole('button', { name: 'Create pairing code' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Update PIN' })).toBeNull();
    expect(screen.getByRole('button', { name: 'Disable' })).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Revoke kiosk' }));
    await waitFor(() => {
      expect(revokeSpy).toHaveBeenCalledWith('10', 'Revoked by site operator');
    });
  });
});
