// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import { ApiError } from '@/services/api';
import {
  timekeepingKiosksApi,
  type AdminKioskCredential,
  type AdminKioskDevice,
  type AdminKioskWorkerRow,
  type KioskUnsavedAction,
  type TimekeepingKiosksWorkspace,
} from '@/services/timekeeping-kiosks';
import TimekeepingKiosks from '../TimekeepingKiosks';

const DAY = 24 * 60 * 60 * 1000;
const iso = (offsetMs: number) => new Date(Date.now() + offsetMs).toISOString();

const device: AdminKioskDevice = {
  id: '10',
  name: 'Lobby Tablet',
  site_id: '5',
  site_name: 'Tamuning Clinic',
  status: 'paired',
  expired: false,
  pairing_expired: false,
  pairing_expires_at: null,
  paired_at: iso(-10 * DAY),
  expires_at: iso(20 * DAY),
  last_seen_at: iso(-60_000),
  revoked_at: null,
  revocation_reason: null,
  pin_locked_until: null,
  re_pair_required: false,
  active_session_present: false,
  lock: { state: 'open' },
  pause_count_24h: 0,
};

function credential(overrides: Partial<AdminKioskCredential> = {}): AdminKioskCredential {
  return {
    id: '30',
    employee_id: '21',
    worker_code: '1001',
    status: 'active',
    configured_at: iso(-DAY),
    disabled_at: null,
    locked_until: null,
    pin_assigned: true,
    code_typable: true,
    ...overrides,
  };
}

function worker(id: string, name: string, cred: AdminKioskCredential | null): AdminKioskWorkerRow {
  return { employee_id: id, full_name: name, status: 'active', credential: cred, assigned_sites: [{ id: '5', name: 'Tamuning Clinic' }] };
}

function workspace(overrides: Partial<TimekeepingKiosksWorkspace> = {}): TimekeepingKiosksWorkspace {
  return {
    company_id: 1,
    module_open: true,
    sites: [{ id: '5', name: 'Tamuning Clinic', code: 'TAM', timezone: 'Pacific/Guam', status: 'active' }],
    devices: [device],
    workers: [worker('21', 'Ana Cruz', null)],
    settings: { identification_mode: 'pin_only', pin_length: 6, break_types: ['paid_rest', 'unpaid_meal'], configured: true },
    pin_only_limit: 100,
    pin_only_warning_at: 90,
    active_credential_count: 12,
    company_lock: { state: 'open', pause_count_24h: 0 },
    unsaved_open_count: 0,
    ...overrides,
  };
}

function apiError(status: number, data: Record<string, unknown>) {
  return new ApiError(String(data.error ?? 'Request failed'), status, undefined, data);
}

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (reason: unknown) => void;
  const promise = new Promise<T>((res, rej) => { resolve = res; reject = rej; });
  return { promise, resolve, reject };
}

function renderPage(path = '/timekeeping-kiosks') {
  return render(<MemoryRouter initialEntries={[path]}><TimekeepingKiosks /></MemoryRouter>);
}

// Position of an element in document order. If feedback were inserted above a
// tapped control, its index would grow (UI-07).
function docIndex(element: Element): number {
  return Array.from(document.body.querySelectorAll('*')).indexOf(element);
}

function expectUnmoved(button: HTMLElement, before: { index: number; className: string }) {
  expect(button.isConnected).toBe(true);
  expect(docIndex(button)).toBe(before.index);
  expect(button.className).toBe(before.className);
}

const unsavedEntry: KioskUnsavedAction = {
  id: 'i1',
  worker: { employee_id: '21', display_name: 'Ana Cruz' },
  action_kind: 'clock_in',
  at: '2026-12-06T21:00:00Z',
  outcome: 'unresolved',
  outcome_reason: 'tablet_gave_up',
  site: { id: '5', name: 'Tamuning Clinic' },
  tablet: { id: '10', name: 'Lobby Tablet' },
  worker_told_at: null,
  leaving_reported_at: '2026-12-07T05:32:00Z',
  handled: null,
};

describe('Site kiosks admin (kiosk spec A1)', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  afterEach(() => {
    cleanup();
  });

  describe('settings card', () => {
    it('switches to PIN only with the chosen break types and refreshes', async () => {
      const getSpy = vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        settings: { identification_mode: 'worker_code_and_pin', break_types: ['paid_rest', 'unpaid_meal'] },
      }));
      const saveSpy = vi.spyOn(timekeepingKiosksApi, 'updateSettings').mockResolvedValue({
        settings: { identification_mode: 'pin_only', break_types: ['paid_rest'] },
      });

      renderPage('/timekeeping-kiosks?tab=settings');
      await screen.findByText('Sign-in settings');
      const save = screen.getByRole('button', { name: 'Save settings' }) as HTMLButtonElement;
      expect(save.disabled).toBe(true);

      fireEvent.click(screen.getByRole('radio', { name: /PIN only/ }));
      fireEvent.click(screen.getByRole('checkbox', { name: /Meal break/ }));
      expect(screen.queryByRole('checkbox', { name: /On-duty/i })).toBeNull();
      expect(screen.getByText(/On-duty meals aren’t offered at the time clock/)).toBeTruthy();
      fireEvent.click(save);

      await waitFor(() => {
        expect(saveSpy).toHaveBeenCalledWith({ identification_mode: 'pin_only', break_types: ['paid_rest'] });
      });
      await waitFor(() => {
        expect(screen.getByTestId('settings-status').textContent).toContain('Settings saved');
      });
      expect(getSpy).toHaveBeenCalledTimes(2);
    });

    it('offers Give PINs to workers who need one when the switch is blocked', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        settings: { identification_mode: 'worker_code_and_pin', break_types: ['paid_rest', 'unpaid_meal'] },
      }));
      vi.spyOn(timekeepingKiosksApi, 'updateSettings').mockRejectedValue(apiError(409, {
        code: 'pin_only_blocked',
        error: 'Some workers need a new PIN before the switch. Give PINs to workers who need one.',
        missing_digest_count: 3,
        duplicate_digest_count: 2,
      }));
      const assignAll = vi.spyOn(timekeepingKiosksApi, 'assignAllWorkerPins').mockResolvedValue({
        pins: [{ employee_id: '21', full_name: 'Ana Cruz', worker_code: '1001', credential_id: '30', pin: '246810' }],
        assigned_count: 1,
      });

      renderPage('/timekeeping-kiosks?tab=settings');
      await screen.findByText('Sign-in settings');
      fireEvent.click(screen.getByRole('radio', { name: /PIN only/ }));
      fireEvent.click(screen.getByRole('button', { name: 'Save settings' }));

      const panel = await screen.findByText('Some workers need a new PIN before the switch');
      expect(panel.parentElement?.textContent).toContain('3 workers have no PIN yet, and 2 workers share a PIN with someone else');

      fireEvent.click(screen.getByRole('button', { name: /Give PINs to workers who need one/ }));
      await waitFor(() => {
        expect(assignAll).toHaveBeenCalledWith();
      });
      const dialog = await screen.findByRole('dialog');
      expect(within(dialog).getByText('246 810')).toBeTruthy();
      await waitFor(() => {
        expect(screen.getByTestId('settings-status').textContent).toContain('Save again to switch to PIN only');
      });
    });

    it('explains the PIN-only worker limit in plain English', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        settings: { identification_mode: 'worker_code_and_pin', break_types: ['paid_rest', 'unpaid_meal'] },
        active_credential_count: 130,
      }));
      vi.spyOn(timekeepingKiosksApi, 'updateSettings').mockRejectedValue(apiError(409, {
        code: 'pin_only_too_many_workers',
        error: 'PIN only allows at most 100 workers. Keep worker number + PIN.',
        active_count: 130,
        limit: 100,
      }));

      renderPage('/timekeeping-kiosks?tab=settings');
      await screen.findByText('Sign-in settings');
      fireEvent.click(screen.getByRole('radio', { name: /PIN only/ }));
      fireEvent.click(screen.getByRole('button', { name: 'Save settings' }));

      const heading = await screen.findByText('Too many workers for PIN only');
      expect(heading.parentElement?.textContent).toContain('PIN only works for up to 100 workers');
      expect(heading.parentElement?.textContent).toContain('You have 130 workers set up for the time clock, so keep worker number + PIN.');
      expect(screen.queryByText(/pin_only_too_many_workers/)).toBeNull();
    });

    it('warns from pin_only_warning_at and stays quiet below it', async () => {
      const get = vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({ active_credential_count: 90 }));
      renderPage('/timekeeping-kiosks?tab=settings');
      await screen.findByText('Sign-in settings');
      const warning = "You're close to the PIN-only limit of 100 workers. Plan to switch to worker number + PIN.";
      expect(screen.getByText(warning)).toBeTruthy();
      expect(screen.getByTestId('pin-only-count').textContent).toContain('90 of 100');
      fireEvent.click(screen.getByRole('tab', { name: /Workers/ }));
      expect(screen.getByText(warning)).toBeTruthy();
      cleanup();

      get.mockResolvedValue(workspace({ active_credential_count: 89 }));
      renderPage('/timekeeping-kiosks?tab=settings');
      await screen.findByText('Sign-in settings');
      expect(screen.queryByText(warning)).toBeNull();
    });

    it('keeps working against a server without settings', async () => {
      const legacy = workspace();
      delete legacy.settings;
      delete legacy.pin_only_limit;
      delete legacy.pin_only_warning_at;
      delete legacy.active_credential_count;
      delete legacy.company_lock;
      delete legacy.unsaved_open_count;
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue({
        ...legacy,
        devices: [{ ...device, lock: undefined, pause_count_24h: undefined, pin_locked_until: iso(10 * 60_000) }],
        workers: [worker('21', 'Ana Cruz', credential({ pin_assigned: undefined, code_typable: undefined, worker_code: 'W101' }))],
      });

      renderPage('/timekeeping-kiosks?tab=settings');
      await screen.findByText(/Sign-in settings aren’t available yet/);
      expect(screen.queryByTestId('kiosk-tab-count-unsaved')).toBeNull();
      // pin_locked_until still shows as a pause.
      expect(screen.getByTestId('kiosk-tab-count-devices').textContent).toBe('1');
      fireEvent.click(screen.getByRole('tab', { name: /Workers/ }));
      // Older credentials have no code_typable flag; the page checks the code itself.
      expect(screen.getByText(/This code has letters/)).toBeTruthy();
      expect(screen.getByRole('button', { name: 'Update PIN' })).toBeTruthy();
    });
  });

  describe('worker PINs', () => {
    it('assigns a PIN and shows it once on a slip that is never stored', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace());
      const assign = vi.spyOn(timekeepingKiosksApi, 'assignWorkerPin').mockResolvedValue({
        pin: '246810',
        credential: credential(),
      });
      const setItem = vi.spyOn(Storage.prototype, 'setItem');
      const print = vi.fn();
      const clipboard = vi.fn().mockResolvedValue(undefined);
      Object.defineProperty(navigator, 'clipboard', { value: { writeText: clipboard }, configurable: true });

      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      fireEvent.click(screen.getByRole('button', { name: 'Assign PIN' }));

      await waitFor(() => expect(assign).toHaveBeenCalledWith('21'));
      const dialog = await screen.findByRole('dialog');
      expect(within(dialog).getByText('PIN slip for Ana Cruz')).toBeTruthy();
      expect(dialog.textContent).toContain('Your time clock PIN: 246 810. Keep it private. If you forget it, ask your manager.');
      expect(dialog.textContent).toContain('Shown once.');

      fireEvent.click(within(dialog).getByRole('button', { name: 'Copy' }));
      await waitFor(() => expect(clipboard).toHaveBeenCalledWith(expect.stringContaining('246 810')));

      // Print goes through a throwaway iframe, never the page itself.
      const proto = HTMLIFrameElement.prototype;
      const windowDescriptor = Object.getOwnPropertyDescriptor(proto, 'contentWindow');
      const documentDescriptor = Object.getOwnPropertyDescriptor(proto, 'contentDocument');
      const write = vi.fn();
      Object.defineProperty(proto, 'contentWindow', {
        configurable: true,
        get() { return { print, focus: vi.fn(), addEventListener: vi.fn() }; },
      });
      Object.defineProperty(proto, 'contentDocument', {
        configurable: true,
        get() { return { open: vi.fn(), write, close: vi.fn() }; },
      });
      try {
        fireEvent.click(within(dialog).getByRole('button', { name: /Print slips/ }));
      } finally {
        if (windowDescriptor) Object.defineProperty(proto, 'contentWindow', windowDescriptor);
        if (documentDescriptor) Object.defineProperty(proto, 'contentDocument', documentDescriptor);
      }
      expect(print).toHaveBeenCalled();
      expect(write.mock.calls[0][0]).toContain('Your time clock PIN: 246 810.');

      fireEvent.click(within(dialog).getByRole('button', { name: 'Done' }));
      await waitFor(() => expect(screen.queryByText('246 810')).toBeNull());
      for (const call of setItem.mock.calls) {
        expect(String(call[1])).not.toContain('246810');
      }
    });

    it('confirms before resetting an existing PIN', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        workers: [worker('21', 'Ana Cruz', credential())],
      }));
      const assign = vi.spyOn(timekeepingKiosksApi, 'assignWorkerPin').mockResolvedValue({ pin: '135792', credential: credential() });

      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      fireEvent.click(screen.getByRole('button', { name: 'Reset PIN' }));
      const confirm = await screen.findByRole('dialog');
      expect(within(confirm).getByText('Reset Ana Cruz’s PIN?')).toBeTruthy();
      expect(assign).not.toHaveBeenCalled();
      fireEvent.click(within(confirm).getByRole('button', { name: 'Reset PIN' }));

      await waitFor(() => expect(assign).toHaveBeenCalledWith('21'));
      expect(await screen.findByText('135 792')).toBeTruthy();
    });

    it('refuses a 101st worker and offers Switch to worker number + PIN', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({ active_credential_count: 100 }));
      vi.spyOn(timekeepingKiosksApi, 'assignWorkerPin').mockRejectedValue(apiError(422, {
        code: 'pin_only_size_limit',
        error: 'PIN only allows at most 100 workers. Switch to worker number + PIN to add more.',
        active_count: 100,
        limit: 100,
      }));
      const save = vi.spyOn(timekeepingKiosksApi, 'updateSettings').mockResolvedValue({
        settings: { identification_mode: 'worker_code_and_pin', break_types: ['paid_rest', 'unpaid_meal'] },
      });

      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      fireEvent.click(screen.getByRole('button', { name: 'Assign PIN' }));

      const alert = await screen.findByRole('alert');
      expect(alert.textContent).toContain('PIN only allows at most 100 workers');
      fireEvent.click(within(alert).getByRole('button', { name: 'Switch to worker number + PIN' }));
      await waitFor(() => {
        expect(save).toHaveBeenCalledWith({ identification_mode: 'worker_code_and_pin' });
      });
      expect(await screen.findByText(/Switched to worker number \+ PIN/)).toBeTruthy();
    });

    it('gives PINs only to workers who need one by default', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        workers: [
          worker('21', 'Ana Cruz', credential({ pin_assigned: false })),
          worker('22', 'Ben Santos', credential({ id: '31', employee_id: '22', worker_code: '1002' })),
        ],
      }));
      const assignAll = vi.spyOn(timekeepingKiosksApi, 'assignAllWorkerPins').mockResolvedValue({
        pins: [{ employee_id: '21', full_name: 'Ana Cruz', worker_code: '1001', credential_id: '30', pin: '482913' }],
        assigned_count: 1,
      });

      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      expect(screen.getByTestId('workers-pin-count').textContent).toContain('1 worker needs a PIN');
      expect(screen.getByText('Needs a PIN')).toBeTruthy();
      fireEvent.click(screen.getByRole('button', { name: /Give PINs to workers who need one/ }));

      await waitFor(() => expect(assignAll).toHaveBeenCalledWith());
      const dialog = await screen.findByRole('dialog');
      expect(within(dialog).getByText('482 913')).toBeTruthy();
      expect(within(dialog).queryByText('Ben Santos')).toBeNull();
    });

    it('rotates every PIN only after the exact ROTATE <n> confirmation', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        workers: [
          worker('21', 'Ana Cruz', credential()),
          worker('22', 'Ben Santos', credential({ id: '31', employee_id: '22', worker_code: '1002' })),
        ],
      }));
      const assignAll = vi.spyOn(timekeepingKiosksApi, 'assignAllWorkerPins')
        .mockRejectedValueOnce(apiError(422, {
          code: 'rotation_confirmation_mismatch',
          error: 'Type ROTATE 3 to give every worker a new PIN.',
          valid_pin_count: 3,
        }))
        .mockResolvedValueOnce({
          pins: [
            { employee_id: '21', full_name: 'Ana Cruz', worker_code: '1001', pin: '111222' },
            { employee_id: '22', full_name: 'Ben Santos', worker_code: '1002', pin: '333444' },
          ],
          assigned_count: 2,
        });

      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      fireEvent.click(screen.getByRole('button', { name: /Rotate all PINs/ }));
      const dialog = await screen.findByRole('dialog');
      const input = within(dialog).getByLabelText(/Type ROTATE 2 to confirm/);
      const submit = within(dialog).getByRole('button', { name: 'Rotate 2 PINs' }) as HTMLButtonElement;
      expect(submit.disabled).toBe(true);
      fireEvent.change(input, { target: { value: 'rotate 2' } });
      expect(submit.disabled).toBe(true);
      fireEvent.change(input, { target: { value: 'ROTATE 1' } });
      expect(submit.disabled).toBe(true);
      fireEvent.change(input, { target: { value: 'ROTATE 2' } });
      expect(submit.disabled).toBe(false);
      fireEvent.click(submit);

      await waitFor(() => expect(assignAll).toHaveBeenCalledWith({ rotate_valid: true, confirm: 'ROTATE 2' }));
      // The server counted a duplicate too; the gate moves to its number.
      await waitFor(() => {
        expect(within(dialog).getByTestId('rotate-status').textContent).toContain('Type ROTATE 3 to confirm');
      });
      const retryInput = within(dialog).getByLabelText(/Type ROTATE 3 to confirm/) as HTMLInputElement;
      expect(retryInput.value).toBe('');
      fireEvent.change(retryInput, { target: { value: 'ROTATE 3' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Rotate 3 PINs' }));

      await waitFor(() => expect(assignAll).toHaveBeenLastCalledWith({ rotate_valid: true, confirm: 'ROTATE 3' }));
      expect(await screen.findByText('2 PIN slips')).toBeTruthy();
      expect(screen.getByText('333 444')).toBeTruthy();
    });

    it('flags letter codes and suggests a 4-digit number code', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        settings: { identification_mode: 'worker_code_and_pin', break_types: ['paid_rest', 'unpaid_meal'] },
        workers: [
          worker('21', 'Ana Cruz', credential({ worker_code: 'W-101', code_typable: false })),
          worker('22', 'Ben Santos', credential({ id: '31', employee_id: '22', worker_code: '1004' })),
        ],
      }));

      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      const row = screen.getByTestId('worker-row-21');
      expect(within(row).getByText("This code has letters, so it can't be typed on the kiosk keypad. Assign a number code.")).toBeTruthy();
      expect(within(screen.getByTestId('worker-row-22')).queryByText(/This code has letters/)).toBeNull();

      fireEvent.click(within(row).getByRole('button', { name: 'Update PIN' }));
      const code = screen.getByLabelText('Worker code') as HTMLInputElement;
      expect(code.value).toBe('1005');
      expect(screen.getByText('Numbers only. Suggested: 1005')).toBeTruthy();
      fireEvent.change(code, { target: { value: 'AB12' } });
      expect(screen.getAllByText(/This code has letters/)).toHaveLength(2);
    });

    it('unlocks a locked worker number', async () => {
      const locked = credential({ worker_code: '1001', locked_until: iso(10 * 60_000) });
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace')
        .mockResolvedValueOnce(workspace({
          settings: { identification_mode: 'worker_code_and_pin', break_types: ['paid_rest'] },
          workers: [worker('21', 'Ana Cruz', locked)],
        }))
        .mockResolvedValue(workspace({
          settings: { identification_mode: 'worker_code_and_pin', break_types: ['paid_rest'] },
          workers: [worker('21', 'Ana Cruz', { ...locked, locked_until: null })],
        }));
      const unlock = vi.spyOn(timekeepingKiosksApi, 'unlockWorkerCredential').mockResolvedValue({
        credential: { ...locked, locked_until: null },
      });

      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText(/Locked until/);
      fireEvent.click(screen.getByRole('button', { name: 'Unlock' }));
      await waitFor(() => expect(unlock).toHaveBeenCalledWith('21'));
      expect(await screen.findByText("Unlocked Ana Cruz's worker number.")).toBeTruthy();
      await waitFor(() => expect(screen.queryByText(/Locked until/)).toBeNull());
    });
  });

  describe('devices and lockout', () => {
    it('shows a Paused badge with reopen time and pause count, and unlocks the device', async () => {
      const paused: AdminKioskDevice = {
        ...device,
        lock: { state: 'paused', scope: 'device', paused_until: iso(15 * 60_000), retry_after_seconds: 900, requires_manager: false, trigger: 'hourly_device' },
        pause_count_24h: 2,
      };
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace')
        .mockResolvedValueOnce(workspace({ devices: [paused] }))
        .mockResolvedValue(workspace());
      const unlock = vi.spyOn(timekeepingKiosksApi, 'unlockDevice').mockResolvedValue({ device });

      renderPage();
      const row = await screen.findByTestId('device-row-10');
      expect(within(row).getByText('Paused')).toBeTruthy();
      expect(within(row).getByText(/^Reopens at /)).toBeTruthy();
      expect(within(row).getByText('Paused 2 times in the last 24 hours')).toBeTruthy();
      expect(screen.getByTestId('kiosk-tab-count-devices').textContent).toBe('1');

      fireEvent.click(within(row).getByRole('button', { name: 'Unlock' }));
      await waitFor(() => expect(unlock).toHaveBeenCalledWith('10'));
      expect(await screen.findByText('Unlocked "Lobby Tablet". It takes sign-ins again.')).toBeTruthy();
      await waitFor(() => expect(within(screen.getByTestId('device-row-10')).queryByText('Paused')).toBeNull());
      expect(screen.queryByTestId('kiosk-tab-count-devices')).toBeNull();
    });

    it('says a manager-only pause needs an unlock and that admins were alerted', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        devices: [{
          ...device,
          lock: { state: 'paused', scope: 'device', paused_until: null, retry_after_seconds: 3600, requires_manager: true, trigger: 'repeat_pause' },
          pause_count_24h: 3,
        }],
      }));

      renderPage();
      const row = await screen.findByTestId('device-row-10');
      expect(within(row).getByText('Manager unlock required')).toBeTruthy();
      expect(within(row).getByText(/Kiosk admins were emailed about possible PIN guessing/)).toBeTruthy();
    });

    it('unlocks every time clock after a company pause', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace')
        .mockResolvedValueOnce(workspace({
          company_lock: { state: 'paused', scope: 'company', paused_until: null, retry_after_seconds: 3600, requires_manager: true, trigger: 'daily_company', pause_count_24h: 1 },
        }))
        .mockResolvedValue(workspace());
      const unlockAll = vi.spyOn(timekeepingKiosksApi, 'unlockAllDevices').mockResolvedValue({ unlocked: true, devices_count: 1 });

      renderPage();
      const banner = await screen.findByText('All time clocks are paused');
      expect(banner.closest('[role="alert"]')?.textContent).toContain('Manager unlock required');
      const row = screen.getByTestId('device-row-10');
      expect(within(row).getByText('Paused')).toBeTruthy();
      // A company pause can't be cleared from one device.
      expect(within(row).queryByRole('button', { name: 'Unlock' })).toBeNull();

      fireEvent.click(screen.getByRole('button', { name: /Unlock all time clocks/ }));
      await waitFor(() => expect(unlockAll).toHaveBeenCalled());
      expect(await screen.findByText('Unlocked all time clocks (1). They take sign-ins again.')).toBeTruthy();
      await waitFor(() => expect(screen.queryByText('All time clocks are paused')).toBeNull());
    });

    it('shows Setup ends in N days from 7 days out and renews', async () => {
      const expiring = { ...device, expires_at: iso(3 * DAY - 60_000) };
      const renewed = { ...device, expires_at: '2027-01-06T08:00:00+10:00' };
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace')
        .mockResolvedValueOnce(workspace({ devices: [expiring, { ...device, id: '11', name: 'Back Tablet', expires_at: iso(8 * DAY) }] }))
        .mockResolvedValue(workspace({ devices: [renewed] }));
      const renew = vi.spyOn(timekeepingKiosksApi, 'renewDevice').mockResolvedValue({ device: renewed });

      renderPage();
      const row = await screen.findByTestId('device-row-10');
      expect(within(row).getByText('Setup ends in 3 days')).toBeTruthy();
      expect(within(screen.getByTestId('device-row-11')).queryByText(/Setup ends in/)).toBeNull();

      fireEvent.click(within(row).getByRole('button', { name: 'Renew' }));
      await waitFor(() => expect(renew).toHaveBeenCalledWith('10'));
      expect(await screen.findByText('Renewed "Lobby Tablet". Setup now ends Jan 6, 2027.')).toBeTruthy();
    });

    it('explains a renew refusal and blocks Renew at the 90-day cap', async () => {
      const atCap = { ...device, id: '11', name: 'Back Tablet', paired_at: iso(-85 * DAY), expires_at: iso(5 * DAY) };
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({ devices: [device, atCap] }));
      vi.spyOn(timekeepingKiosksApi, 'renewDevice').mockRejectedValue(apiError(422, {
        code: 'renew_not_allowed',
        error: 'This kiosk can’t be renewed.',
        reason: 'max_age',
      }));

      renderPage();
      const capRow = await screen.findByTestId('device-row-11');
      expect((within(capRow).getByRole('button', { name: 'Renew' }) as HTMLButtonElement).disabled).toBe(true);
      expect(within(capRow).getByText(/Setup already runs to the 90-day limit/)).toBeTruthy();

      const row = screen.getByTestId('device-row-10');
      fireEvent.click(within(row).getByRole('button', { name: 'Renew' }));
      await waitFor(() => {
        expect(screen.getByTestId('device-feedback-10').textContent)
          .toBe('This time clock was paired 90 days ago, so it must be paired again with a new code.');
      });
    });
  });

  describe('Didn’t save list', () => {
    it('shows the open badge, the entry details and pages with the cursor', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({ unsaved_open_count: 2 }));
      const list = vi.spyOn(timekeepingKiosksApi, 'listUnsavedActions')
        .mockResolvedValueOnce({ unsaved_actions: [unsavedEntry], next_cursor: 'c2' })
        .mockResolvedValueOnce({
          unsaved_actions: [{
            ...unsavedEntry,
            id: 'i2',
            worker: { employee_id: '22', display_name: 'Ben Santos' },
            action_kind: 'break_end_clock_out',
            outcome: 'dropped',
            outcome_reason: 'slept',
            worker_told_at: '2026-12-08T03:32:00Z',
            leaving_reported_at: null,
          }],
          next_cursor: null,
        });

      renderPage();
      await screen.findByTestId('device-row-10');
      expect(screen.getByTestId('kiosk-tab-count-unsaved').textContent).toBe('2');
      fireEvent.click(screen.getByRole('tab', { name: /Didn’t save/ }));

      const row = await screen.findByTestId('unsaved-row-i1');
      expect(list).toHaveBeenCalledWith({ state: 'open' });
      expect(within(row).getByText('Ana Cruz')).toBeTruthy();
      expect(within(row).getByText('Clock in')).toBeTruthy();
      expect(within(row).getByText('Mon, Dec 7, 7:00 AM')).toBeTruthy();
      expect(within(row).getByText('Tamuning Clinic')).toBeTruthy();
      expect(within(row).getByText('Lobby Tablet')).toBeTruthy();
      expect(within(row).getByText('The tablet stopped trying to send it')).toBeTruthy();
      expect(within(row).getByText('Not told yet')).toBeTruthy();
      expect(within(row).getByText('Worker reported leaving at 3:32 PM')).toBeTruthy();
      expect(screen.getByRole('button', { name: 'Open (2)' }).getAttribute('aria-pressed')).toBe('true');

      fireEvent.click(screen.getByRole('button', { name: /Load more/ }));
      const second = await screen.findByTestId('unsaved-row-i2');
      expect(list).toHaveBeenLastCalledWith({ state: 'open', cursor: 'c2' });
      expect(within(second).getByText('End break and go home')).toBeTruthy();
      expect(within(second).getByText('The tablet went to sleep during the countdown')).toBeTruthy();
      expect(within(second).getByText('Told at sign-in, Tue, Dec 8, 1:32 PM')).toBeTruthy();
      expect(screen.queryByRole('button', { name: /Load more/ })).toBeNull();
    });

    it('lists handled entries with who handled them and the note', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({ unsaved_open_count: 0 }));
      const list = vi.spyOn(timekeepingKiosksApi, 'listUnsavedActions')
        .mockResolvedValueOnce({ unsaved_actions: [], next_cursor: null })
        .mockResolvedValueOnce({
          unsaved_actions: [{ ...unsavedEntry, handled: { by: 'Maria Reyes', at: '2026-12-07T04:10:00Z', note: 'Added the shift' } }],
          next_cursor: null,
        });

      renderPage('/timekeeping-kiosks?tab=unsaved');
      expect(await screen.findByText('Nothing to follow up. Every clock action saved.')).toBeTruthy();
      expect(screen.queryByTestId('kiosk-tab-count-unsaved')).toBeNull();
      fireEvent.click(screen.getByRole('button', { name: 'Handled' }));

      const row = await screen.findByTestId('unsaved-row-i1');
      expect(list).toHaveBeenLastCalledWith({ state: 'handled' });
      expect(within(row).getByText('Handled by Maria Reyes, Mon, Dec 7, 2:10 PM')).toBeTruthy();
      expect(within(row).getByText('Added the shift')).toBeTruthy();
      expect(within(row).queryByRole('button', { name: 'Mark handled' })).toBeNull();
    });

    it('marks an entry handled with a note and drops the badge', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({ unsaved_open_count: 2 }));
      vi.spyOn(timekeepingKiosksApi, 'listUnsavedActions').mockResolvedValue({ unsaved_actions: [unsavedEntry], next_cursor: null });
      const handle = vi.spyOn(timekeepingKiosksApi, 'handleUnsavedAction').mockResolvedValue({});

      renderPage('/timekeeping-kiosks?tab=unsaved');
      const row = await screen.findByTestId('unsaved-row-i1');
      fireEvent.click(within(row).getByRole('button', { name: 'Mark handled' }));
      const dialog = await screen.findByRole('dialog');
      const note = within(dialog).getByLabelText('Note (optional)') as HTMLTextAreaElement;
      fireEvent.change(note, { target: { value: 'x'.repeat(600) } });
      expect(note.value).toHaveLength(500);
      expect(within(dialog).getByText('500/500')).toBeTruthy();
      fireEvent.change(note, { target: { value: '  Added the 7:00 AM shift by hand  ' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Mark handled' }));

      await waitFor(() => expect(handle).toHaveBeenCalledWith('i1', 'Added the 7:00 AM shift by hand'));
      await waitFor(() => expect(screen.queryByTestId('unsaved-row-i1')).toBeNull());
      expect(screen.getByTestId('kiosk-tab-count-unsaved').textContent).toBe('1');
      expect(screen.getByText("Marked Ana Cruz's clock in handled.")).toBeTruthy();
    });

    it('handles 409 already_handled without an error', async () => {
      const get = vi.spyOn(timekeepingKiosksApi, 'getWorkspace')
        .mockResolvedValueOnce(workspace({ unsaved_open_count: 1 }))
        .mockResolvedValue(workspace({ unsaved_open_count: 0 }));
      vi.spyOn(timekeepingKiosksApi, 'listUnsavedActions').mockResolvedValue({ unsaved_actions: [unsavedEntry], next_cursor: null });
      const handle = vi.spyOn(timekeepingKiosksApi, 'handleUnsavedAction').mockRejectedValue(apiError(409, {
        code: 'already_handled',
        error: 'Already handled.',
      }));

      renderPage('/timekeeping-kiosks?tab=unsaved');
      fireEvent.click(within(await screen.findByTestId('unsaved-row-i1')).getByRole('button', { name: 'Mark handled' }));
      fireEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Mark handled' }));

      await waitFor(() => expect(handle).toHaveBeenCalledWith('i1', undefined));
      expect(await screen.findByText('Someone already marked this handled. It’s in the Handled list.')).toBeTruthy();
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      expect(screen.queryByTestId('unsaved-row-i1')).toBeNull();
      expect(screen.queryByRole('alert')).toBeNull();
      await waitFor(() => expect(get).toHaveBeenCalledTimes(2));
      await waitFor(() => expect(screen.queryByTestId('kiosk-tab-count-unsaved')).toBeNull());
    });

    it('says the list is not available on a server without it', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace());
      vi.spyOn(timekeepingKiosksApi, 'listUnsavedActions').mockRejectedValue(apiError(404, { error: 'Not found' }));

      renderPage('/timekeeping-kiosks?tab=unsaved');
      expect(await screen.findByText('The Didn’t save list isn’t available yet.')).toBeTruthy();
    });

    it('keeps the filter in one horizontal row', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({ unsaved_open_count: 1 }));
      vi.spyOn(timekeepingKiosksApi, 'listUnsavedActions').mockResolvedValue({ unsaved_actions: [unsavedEntry], next_cursor: null });

      renderPage('/timekeeping-kiosks?tab=unsaved');
      await screen.findByTestId('unsaved-row-i1');
      const group = screen.getByRole('group', { name: 'Show' });
      expect(group.hasAttribute('data-scroll-row')).toBe(true);
      expect(group.className).toContain('flex-nowrap');
      expect(group.className).toContain('overflow-x-auto');
      expect(group.className).not.toContain('flex-wrap ');
      const tabs = screen.getByRole('tablist');
      expect(tabs.hasAttribute('data-scroll-row')).toBe(true);
      expect(tabs.className).toContain('flex-nowrap');
    });
  });

  describe('UI-07: feedback never moves the tapped control', () => {
    it('puts a renew refusal in the reserved slot under the button', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace());
      const refusal = deferred<{ device: AdminKioskDevice }>();
      vi.spyOn(timekeepingKiosksApi, 'renewDevice').mockReturnValue(refusal.promise);

      renderPage();
      const row = await screen.findByTestId('device-row-10');
      const button = within(row).getByRole('button', { name: 'Renew' });
      const slot = screen.getByTestId('device-feedback-10');
      // The slot is there, empty and sized, before the tap.
      expect(slot.textContent).toBe('');
      expect(slot.className).toContain('min-h-5');
      expect(button.compareDocumentPosition(slot) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
      const before = { index: docIndex(button), className: button.className };

      fireEvent.click(button);
      // While busy, both labels share one grid cell, so the width can't change.
      expect(button.getAttribute('aria-busy')).toBe('true');
      expect(button.textContent).toContain('Renew');
      expect(button.textContent).toContain('Renewing…');
      refusal.reject(apiError(422, { code: 'renew_not_allowed', error: 'No', reason: 'expired' }));

      await waitFor(() => expect(slot.textContent).toBe('Setup already ended. Pair this time clock again with a new code.'));
      expectUnmoved(button, before);
    });

    it('puts settings results under Save settings and recovery panels below it', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        settings: { identification_mode: 'worker_code_and_pin', break_types: ['paid_rest', 'unpaid_meal'] },
      }));
      vi.spyOn(timekeepingKiosksApi, 'updateSettings').mockRejectedValue(apiError(409, {
        code: 'pin_only_blocked', error: 'Blocked', missing_digest_count: 1, duplicate_digest_count: 0,
      }));

      renderPage('/timekeeping-kiosks?tab=settings');
      await screen.findByText('Sign-in settings');
      fireEvent.click(screen.getByRole('radio', { name: /PIN only/ }));
      const button = screen.getByRole('button', { name: 'Save settings' });
      const slot = screen.getByTestId('settings-status');
      expect(slot.className).toContain('min-h-5');
      const before = { index: docIndex(button), className: button.className };

      fireEvent.click(button);
      const panel = await screen.findByText('Some workers need a new PIN before the switch');
      expectUnmoved(button, before);
      expect(slot.textContent).toContain('Not saved');
      expect(button.compareDocumentPosition(panel) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    });

    it('shows a worker row error in place and page results as a fixed toast', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        settings: { identification_mode: 'worker_code_and_pin', break_types: ['paid_rest'] },
        workers: [worker('21', 'Ana Cruz', credential({ locked_until: iso(10 * 60_000) }))],
      }));
      vi.spyOn(timekeepingKiosksApi, 'unlockWorkerCredential').mockRejectedValue(apiError(404, { code: 'credential_not_found', error: 'Kiosk credential not found for this worker.' }));
      vi.spyOn(timekeepingKiosksApi, 'disableWorkerCredential').mockResolvedValue({ credential: credential({ status: 'disabled' }) });

      renderPage('/timekeeping-kiosks?tab=workers');
      const unlock = await screen.findByRole('button', { name: 'Unlock' });
      const slot = screen.getByTestId('worker-status-21');
      expect(slot.className).toContain('min-h-5');
      const before = { index: docIndex(unlock), className: unlock.className };
      fireEvent.click(unlock);
      await waitFor(() => expect(slot.textContent).toBe('Kiosk credential not found for this worker.'));
      expectUnmoved(unlock, before);

      const disable = screen.getByRole('button', { name: 'Disable' });
      const disableBefore = { index: docIndex(disable), className: disable.className };
      fireEvent.click(disable);
      const toast = await screen.findByText('Disabled worker kiosk credential.');
      const region = screen.getByTestId('kiosk-toast-region');
      expect(region.contains(toast)).toBe(true);
      expect(region.className).toContain('fixed');
      // The toast sits after every control in the page, so nothing above them grew.
      expect(disable.compareDocumentPosition(region) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
      expectUnmoved(disable, disableBefore);
    });

    it('shows a new pairing code below the Create pairing code button', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace());
      vi.spyOn(timekeepingKiosksApi, 'createDevice').mockResolvedValue({
        device: { ...device, id: '11', name: 'Back Desk', status: 'pending_pairing' },
        pairing_code: 'K7M9P-2Q4WX',
        pairing_expires_at: iso(10 * 60_000),
      });

      renderPage();
      await screen.findByTestId('device-row-10');
      fireEvent.change(screen.getByLabelText('Kiosk name'), { target: { value: 'Back Desk' } });
      const button = screen.getByRole('button', { name: 'Create pairing code' });
      const before = { index: docIndex(button), className: button.className };
      fireEvent.click(button);
      const code = await screen.findByText('K7M9P-2Q4WX');
      expectUnmoved(button, before);
      expect(button.compareDocumentPosition(code) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    });
  });
});
