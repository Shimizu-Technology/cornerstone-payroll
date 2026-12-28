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
  type AdminKioskWorkerRow,
  type KioskUnsavedAction,
  type TimekeepingKiosksWorkspace,
} from '@/services/timekeeping-kiosks';
import { clientKioskPinHelpApi, staffKioskPinHelpApi } from '@/services/timekeeping-kiosk-pins';
import TimekeepingKiosks from '../TimekeepingKiosks';
import { SUPPORT_SESSION_ACCESS_NOTE, setClerkImpersonating } from '@/lib/support-session';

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
    settings: { identification_mode: 'pin_only', pin_length: 6, break_types: ['paid_rest', 'unpaid_meal'], pairing_duration_days: 90, configured: true },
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
  return render(<FeedbackProvider><MemoryRouter initialEntries={[path]}><TimekeepingKiosks /></MemoryRouter></FeedbackProvider>);
}

// The app's shared toasts (portaled to the body, above dialogs).
function toastRegion(): HTMLElement {
  return screen.getByRole('region', { name: 'Notifications' });
}

async function chooseGeneratePin(): Promise<void> {
  fireEvent.click(await screen.findByRole('button', { name: 'Generate PIN' }));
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

// Swaps the iframe's window and document for stubs so a print never opens a dialog
// and the test can read what a slip frame holds.
function stubPrintFrames() {
  const proto = HTMLIFrameElement.prototype;
  const windowDescriptor = Object.getOwnPropertyDescriptor(proto, 'contentWindow');
  const documentDescriptor = Object.getOwnPropertyDescriptor(proto, 'contentDocument');
  const print = vi.fn();
  const bodies: Array<{ innerHTML: string }> = [];
  const docs = new WeakMap<object, unknown>();
  Object.defineProperty(proto, 'contentWindow', {
    configurable: true,
    get() { return { print, focus: vi.fn(), addEventListener: vi.fn() }; },
  });
  Object.defineProperty(proto, 'contentDocument', {
    configurable: true,
    get(this: HTMLIFrameElement) {
      if (!docs.has(this)) {
        const body = { innerHTML: '' };
        bodies.push(body);
        docs.set(this, { open: vi.fn(), write: (html: string) => { body.innerHTML = html; }, close: vi.fn(), body });
      }
      return docs.get(this);
    },
  });
  return {
    print,
    bodies,
    restore() {
      if (windowDescriptor) Object.defineProperty(proto, 'contentWindow', windowDescriptor);
      if (documentDescriptor) Object.defineProperty(proto, 'contentDocument', documentDescriptor);
    },
  };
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
    vi.spyOn(staffKioskPinHelpApi, 'getHelp').mockResolvedValue({
      scope: 'company',
      review_groups_assigned: true,
      module_open: true,
      can_reset: true,
      identification_mode: 'pin_only',
      kiosk_pauses: { company_paused: false, paused_device_count: 0, requires_manager: false },
      locked_count: 0,
      workers: [],
    });
  });

  afterEach(() => {
    cleanup();
    setClerkImpersonating(false);
  });

  it('during Sign in as says once why there is no pairing, renewing or PIN giving', async () => {
    setClerkImpersonating(true);
    vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
      devices: [{ ...device, id: '11', name: 'Back Door Tablet', status: 'pending_pairing' }],
    }));
    renderPage();
    expect(await screen.findByText('Back Door Tablet')).toBeTruthy();
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(screen.queryByText('Pair a new kiosk')).toBeNull();
    expect(screen.queryByRole('button', { name: /^(Renew|New code)$/ })).toBeNull();

    fireEvent.click(screen.getByRole('tab', { name: /Workers/ }));
    expect(await screen.findByText('Ana Cruz')).toBeTruthy();
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(screen.queryByRole('button', { name: /PIN/ })).toBeNull();
  });

  it('during Sign in as lists kiosks but offers no lock, unlock, move or revoke, and shows the settings read only', async () => {
    setClerkImpersonating(true);
    const paused: AdminKioskDevice = {
      ...device, id: '12', name: 'Paused Tablet',
      lock: { state: 'paused', scope: 'device', paused_until: iso(15 * 60_000), retry_after_seconds: 900, requires_manager: false, trigger: 'hourly_device' },
    };
    vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
      devices: [device, paused],
      sites: [...workspace().sites, { ...workspace().sites[0], id: '6', name: 'Dededo Clinic' }],
    }));
    renderPage();
    expect(await screen.findByText('Paused Tablet')).toBeTruthy();
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(screen.queryByRole('button', {
      name: /Lock all time clocks|Unlock all time clocks|^Unlock$|Change site|Revoke kiosk|Remove old pairing/,
    })).toBeNull();

    fireEvent.click(screen.getByRole('tab', { name: /Settings/ }));
    expect(await screen.findByText('How long a time clock stays connected')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Save settings' })).toBeNull();
    // Every choice sits in a disabled fieldset, so nothing can be picked.
    const fieldsets = screen.getByRole('region', { name: 'Sign-in settings' }).querySelectorAll('fieldset');
    expect(fieldsets.length).toBeGreaterThan(0);
    for (const fieldset of fieldsets) expect(fieldset.disabled).toBe(true);
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
  });

  it('saves client breaks once and omits them from subsequent kiosk settings writes', async () => {
    vi.spyOn(clientKioskPinHelpApi, 'getHelp').mockImplementation(staffKioskPinHelpApi.getHelp);
    const policy = {
      version: 4, rest_break_minutes: 10,
      long_rest_threshold_minutes: 20, long_meal_threshold_minutes: 60, break_types: ['paid_rest', 'unpaid_meal'],
    };
    const get = vi.spyOn(api, 'get').mockImplementation(async (path) =>
      path === '/client/timekeeping_break_settings' ? policy : workspace());
    const patch = vi.spyOn(api, 'patch').mockResolvedValue({
      ...policy, version: 5, rest_break_minutes: 12, break_types: [...policy.break_types, 'on_duty_meal'],
    });
    const put = vi.spyOn(api, 'put').mockResolvedValue({ settings: workspace().settings });
    render(<FeedbackProvider><MemoryRouter initialEntries={['/companies/1/timekeeping-kiosks?tab=settings']}>
      <TimekeepingKiosks audience="client" />
    </MemoryRouter></FeedbackProvider>);
    fireEvent.change(await screen.findByLabelText('Paid rest length (minutes)'), { target: { value: '12' } });
    expect(screen.getAllByLabelText(/^Short paid breaks \(rest\)/)).toHaveLength(1);
    fireEvent.click(screen.getByLabelText(/^On-duty meal \(advanced\)/));
    fireEvent.click(screen.getByRole('button', { name: 'Save break settings' }));
    await screen.findByText('Break settings saved.');
    expect(patch).toHaveBeenCalledWith('/client/timekeeping_break_settings', {
      settings: { rest_break_minutes: 12, break_types: ['paid_rest', 'unpaid_meal', 'on_duty_meal'] }, expected_version: 4,
    }, { companyId: 1 });
    fireEvent.click(screen.getByRole('radio', { name: /6 months/ }));
    fireEvent.click(screen.getByRole('button', { name: 'Save settings' }));
    await waitFor(() => expect(put).toHaveBeenCalledWith('/client/timekeeping_kiosks/settings', {
      identification_mode: 'pin_only', pairing_duration_days: 180,
    }));
    expect(get.mock.calls.every(([path]) => path.startsWith('/client/'))).toBe(true);
  });

  it('lets a staff manager edit breaks without permission to approve wording', async () => {
    vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace());
    const policy = {
      version: 4, kiosk_wording: { can_manage: false }, break_types: ['paid_rest', 'unpaid_meal'],
      settings: { rest_break_minutes: 10,
        long_rest_threshold_minutes: 20, long_meal_threshold_minutes: 60 },
    };
    vi.spyOn(api, 'get').mockResolvedValue(policy);
    const put = vi.spyOn(api, 'put').mockResolvedValue({
      ...policy, version: 5, settings: { ...policy.settings },
    });
    renderPage('/timekeeping-kiosks?tab=settings');
    fireEvent.change(await screen.findByLabelText('Paid rest length (minutes)'), { target: { value: '12' } });
    expect(screen.queryByText('Timekeeping policy')).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Save break settings' }));
    await screen.findByText('Break settings saved.');
    expect(put).toHaveBeenCalledWith('/admin/timekeeping_policy_settings', {
      settings: { rest_break_minutes: 12 }, expected_version: 4,
    }, { companyId: 1 });
  });

  describe('settings card', () => {
    it('shows the PIN setup callout as soon as PIN-only is selected', async () => {
      const save = vi.spyOn(timekeepingKiosksApi, 'updateSettings');
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        settings: { identification_mode: 'worker_code_and_pin', break_types: ['paid_rest', 'unpaid_meal'] },
        workers: [worker('21', 'Ana Cruz', credential({ pin_assigned: false })), worker('22', 'Ben Santos', credential())],
      }));
      renderPage('/timekeeping-kiosks?tab=settings');
      await screen.findByText('Sign-in settings');
      fireEvent.click(screen.getByRole('radio', { name: /PIN only/ }));
      expect(screen.getByText('1 active worker still needs a PIN before this sign-in setup is ready.')).toBeTruthy();
      expect(screen.getByRole('button', { name: /Give PINs to workers who need one/ })).toBeTruthy();
      expect(save).not.toHaveBeenCalled();
    });

    it('leaves workers whose AIRE PIN is waiting out of the PIN setup counts', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        settings: { identification_mode: 'pin_only', break_types: ['paid_rest', 'unpaid_meal'] },
        workers: [
          { ...worker('21', 'Ana Cruz', null), legacy_pin_waiting: true },
          { ...worker('22', 'Ben Santos', credential({ pin_assigned: false })), legacy_pin_waiting: true },
          worker('23', 'Cai Reyes', credential({ pin_assigned: false })),
        ],
      }));
      renderPage('/timekeeping-kiosks?tab=settings');
      await screen.findByText('Sign-in settings');
      // Only Cai needs a PIN; Ana and Ben move their AIRE PIN at first sign-in.
      expect(screen.getByText('1 active worker still needs a PIN before this sign-in setup is ready.')).toBeTruthy();
      expect(document.body.textContent).not.toMatch(/2 active workers still need/);
      expect(document.body.textContent).not.toMatch(/not have a time clock login yet/);
    });

    it('switches to PIN only without overwriting break settings and refreshes', async () => {
      const getSpy = vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        settings: { identification_mode: 'worker_code_and_pin', break_types: ['paid_rest', 'unpaid_meal', 'on_duty_meal'] },
      }));
      const saveSpy = vi.spyOn(timekeepingKiosksApi, 'updateSettings').mockResolvedValue({
        settings: { identification_mode: 'pin_only', break_types: ['paid_rest', 'on_duty_meal'] },
      });

      renderPage('/timekeeping-kiosks?tab=settings');
      await screen.findByText('Sign-in settings');
      const save = screen.getByRole('button', { name: 'Save settings' }) as HTMLButtonElement;
      expect(save.disabled).toBe(true);

      fireEvent.click(screen.getByRole('radio', { name: /PIN only/ }));
      fireEvent.click(save);

      await waitFor(() => {
        expect(saveSpy).toHaveBeenCalledWith({
          identification_mode: 'pin_only',
          pairing_duration_days: 90,
        });
      });
      await waitFor(() => {
        expect(screen.getByTestId('settings-status').textContent).toBe(
          'Settings saved. Sign-in rules apply at the next sign-in; setup length applies to new setups and renewals.',
        );
      });
      expect(getSpy).toHaveBeenCalledTimes(2);
    });

    it('offers Give PINs to workers who need one when the switch is blocked', async () => {
      // A live server answers every load with a new object, so the card must not reset on that alone.
      const getSpy = vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockImplementation(async () => workspace({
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
      expect(getSpy).toHaveBeenCalledTimes(2);
      // The reload brought a fresh settings object, but the pending choice stays.
      expect((screen.getByRole('radio', { name: /PIN only/ }) as HTMLInputElement).checked).toBe(true);
      expect((screen.getByRole('button', { name: 'Save settings' }) as HTMLButtonElement).disabled).toBe(false);
    });

    it('takes a changed saved setting from a reload but not an unchanged one', async () => {
      const getSpy = vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockImplementation(async () => workspace({
        settings: { identification_mode: 'worker_code_and_pin', break_types: ['paid_rest', 'unpaid_meal'] },
      }));
      vi.spyOn(timekeepingKiosksApi, 'assignAllWorkerPins').mockResolvedValue({ pins: [], assigned_count: 0 });
      vi.spyOn(timekeepingKiosksApi, 'updateSettings').mockRejectedValue(apiError(409, {
        code: 'pin_only_blocked', error: 'x', missing_digest_count: 1, duplicate_digest_count: 0,
      }));

      renderPage('/timekeeping-kiosks?tab=settings');
      await screen.findByText('Sign-in settings');
      fireEvent.click(screen.getByRole('radio', { name: /PIN only/ }));
      fireEvent.click(screen.getByRole('button', { name: 'Save settings' }));
      await screen.findByText('Some workers need a new PIN before the switch');
      fireEvent.click(await screen.findByRole('button', { name: /Give PINs to workers who need one/ }));
      await waitFor(() => expect(getSpy).toHaveBeenCalledTimes(2));
      expect((screen.getByRole('radio', { name: /PIN only/ }) as HTMLInputElement).checked).toBe(true);
    });

    it('names the company’s PIN range instead of a fixed 6', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        settings: { identification_mode: 'pin_only', pin_length: 4, pin_max: 8, break_types: ['paid_rest'] },
      }));
      renderPage('/timekeeping-kiosks?tab=settings');
      await screen.findByText('Sign-in settings');
      expect(screen.getByText(/Workers type their PIN \(4 to 8 digits\)/)).toBeTruthy();
      fireEvent.click(screen.getByRole('tab', { name: /Workers/ }));
      expect(screen.getByText(/Workers sign in with their PIN \(4 to 8 digits\)/)).toBeTruthy();
    });

    it('lets the admin choose the shortest PIN allowed and saves only that change', async () => {
      const save = vi.spyOn(timekeepingKiosksApi, 'updateSettings').mockResolvedValue({
        settings: { identification_mode: 'pin_only', pin_length: 4, pin_max: 8, break_types: ['paid_rest'] },
        pin_only_limit: 100,
        active_credential_count: 0,
      } as never);
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        settings: { identification_mode: 'pin_only', pin_length: 6, pin_max: 8, break_types: ['paid_rest'] },
      }));
      renderPage('/timekeeping-kiosks?tab=settings');
      await screen.findByText('Sign-in settings');
      const group = screen.getByTestId('pin-minimum');
      expect(group.textContent).toContain('Shortest PIN allowed');
      expect(group.textContent).toContain('Workers can pick a longer one, up to 8.');
      expect(group.textContent).toContain('Not allowed: one digit repeated (1111), a straight run (1234 or 4321)');
      expect((within(group).getByRole('radio', { name: '6 digits' }) as HTMLInputElement).checked).toBe(true);
      fireEvent.click(within(group).getByRole('radio', { name: '4 digits' }));
      expect(group.textContent).toContain('time clocks pause sooner after wrong PINs');
      fireEvent.click(screen.getByRole('button', { name: 'Save settings' }));
      await waitFor(() => expect(save).toHaveBeenCalledTimes(1));
      expect(save.mock.calls[0][0]).toMatchObject({ identification_mode: 'pin_only', pin_length: 4 });
    });

    it('shows a client manager the PIN minimum read only, since staff set it', async () => {
      vi.spyOn(clientKioskPinHelpApi, 'getHelp').mockImplementation(staffKioskPinHelpApi.getHelp);
      vi.spyOn(api, 'get').mockImplementation(async (path) =>
        String(path).includes('break_settings')
          ? { version: 1, rest_break_minutes: 10, long_rest_threshold_minutes: 20, long_meal_threshold_minutes: 60, break_types: ['paid_rest'] }
          : workspace({ settings: { identification_mode: 'pin_only', pin_length: 6, pin_max: 8, break_types: ['paid_rest'] } }));
      render(<FeedbackProvider><MemoryRouter initialEntries={['/companies/1/timekeeping-kiosks?tab=settings']}>
        <TimekeepingKiosks audience="client" />
      </MemoryRouter></FeedbackProvider>);
      await screen.findByText('Sign-in settings');
      const group = screen.getByTestId('pin-minimum') as HTMLFieldSetElement;
      expect(group.disabled).toBe(true);
      expect(group.textContent).toContain('Cornerstone staff set this.');
    });

    it('hides the PIN minimum in worker number + PIN mode', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        settings: { identification_mode: 'worker_code_and_pin', pin_length: 6, break_types: ['paid_rest'] },
      }));
      renderPage('/timekeeping-kiosks?tab=settings');
      await screen.findByText('Sign-in settings');
      expect(screen.queryByTestId('pin-minimum')).toBeNull();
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
      // The Settings panel stays mounted but hidden; the Workers one shows the warning too.
      expect(within(screen.getByRole('tabpanel')).getByText(warning)).toBeTruthy();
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

    it('lets managers pick from the 4 setup lengths (30d, 90d default, 6mo, 1yr) with no infinite option', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace());
      const saveSpy = vi.spyOn(timekeepingKiosksApi, 'updateSettings').mockResolvedValue({
        settings: {
          identification_mode: 'pin_only',
          pin_length: 6,
          break_types: ['paid_rest', 'unpaid_meal'],
          pairing_duration_days: 180,
          configured: true,
        },
      });

      renderPage('/timekeeping-kiosks?tab=settings');
      await screen.findByText('How long a time clock stays connected');

      const durationRadios = screen.getAllByRole('radio', { name: /30 days|90 days \(recommended\)|6 months|1 year/ });
      expect(durationRadios).toHaveLength(4);
      expect((screen.getByRole('radio', { name: /90 days \(recommended\)/ }) as HTMLInputElement).checked).toBe(true);
      expect(screen.queryByText(/doesn’t expire|doesn't expire|never expires|infinite/i)).toBeNull();
      expect(screen.getByText(/renew with one click up to 1 year from original pairing/i)).toBeTruthy();

      const save = screen.getByRole('button', { name: 'Save settings' }) as HTMLButtonElement;
      expect(save.disabled).toBe(true);

      fireEvent.click(screen.getByRole('radio', { name: /6 months/ }));
      expect(save.disabled).toBe(false);
      fireEvent.click(save);

      await waitFor(() => {
        expect(saveSpy).toHaveBeenCalledWith({
          identification_mode: 'pin_only',
          pairing_duration_days: 180,
        });
      });
    });
  });

  describe('worker PINs', () => {
    it('lets a worker self-set a PIN and distinguishes the waiting status', async () => {
      let loads = 0;
      const get = vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockImplementation(async () => workspace({
        workers: [worker('21', 'Ana Cruz', ++loads > 1 ? credential({ pin_assigned: false, pin_self_set_pending: true }) : null)],
      }));
      const assign = vi.spyOn(timekeepingKiosksApi, 'assignWorkerPin').mockResolvedValue({
        pin: null, mode: 'worker_self_set', credential: credential({ pin_assigned: false, pin_self_set_pending: true }),
      });
      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      expect(screen.queryByRole('columnheader', { name: 'Worker number' })).toBeNull();
      fireEvent.click(screen.getByRole('button', { name: 'Assign PIN' }));
      fireEvent.click(await screen.findByRole('radio', { name: 'Let them set it in the app' }));
      fireEvent.click(screen.getByRole('button', { name: 'Ask worker to set PIN' }));
      await waitFor(() => expect(assign).toHaveBeenCalledWith('21', { mode: 'worker_self_set' }));
      expect(await screen.findByText('Waiting for worker to set PIN')).toBeTruthy();
      expect(get).toHaveBeenCalledTimes(2);
      expect(within(toastRegion()).getByText('Ana Cruz can now set their PIN in the employee app.')).toBeTruthy();
    });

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
      await chooseGeneratePin();

      await waitFor(() => expect(assign).toHaveBeenCalledWith('21', { mode: 'generate' }));
      await screen.findByText('PIN slip for Ana Cruz');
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
      expect(within(confirm).getByText('Change Ana Cruz’s time clock PIN')).toBeTruthy();
      expect(assign).not.toHaveBeenCalled();
      fireEvent.click(within(confirm).getByRole('button', { name: 'Generate PIN' }));

      await waitFor(() => expect(assign).toHaveBeenCalledWith('21', { mode: 'generate' }));
      expect(await screen.findByText('135 792')).toBeTruthy();
      expect(within(toastRegion()).getByText('PIN saved for Ana Cruz. Hand them the slip.')).toBeTruthy();
    });

    it('says why a typed PIN can’t be used before Save, and takes the company’s range', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace());
      const check = vi.spyOn(timekeepingKiosksApi, 'checkWorkerPin').mockImplementation(async (_id, pin) => (pin === '482917'
        ? { available: false, code: 'pin_in_use', error: 'That PIN is already in use at this company. Pick a different one.' }
        : { available: true }));
      const assign = vi.spyOn(timekeepingKiosksApi, 'assignWorkerPin').mockResolvedValue({ pin: null, mode: 'custom', credential: credential() });

      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      fireEvent.click(screen.getByRole('button', { name: 'Assign PIN' }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.click(within(dialog).getByRole('radio', { name: "I'll type one" }));
      const input = within(dialog).getByLabelText('PIN (6–8 digits)');
      const save = within(dialog).getByRole('button', { name: 'Save PIN' }) as HTMLButtonElement;

      fireEvent.change(input, { target: { value: '48291' } });
      expect(check).not.toHaveBeenCalled();
      fireEvent.change(input, { target: { value: '482917' } });
      expect(save.disabled).toBe(true);
      expect(await within(dialog).findByText('That PIN is already in use at this company. Pick a different one.')).toBeTruthy();
      expect(check).toHaveBeenCalledWith('21', '482917');
      expect(input.getAttribute('aria-invalid')).toBe('true');
      expect(save.disabled).toBe(true);

      // Up to 8 digits; with nothing wrong, the status line says which PINs are refused.
      expect(input.getAttribute('maxlength')).toBe('8');
      fireEvent.change(input, { target: { value: '58203917' } });
      await waitFor(() => expect(save.disabled).toBe(false));
      expect(within(dialog).getByTestId('worker-custom-pin-status').textContent).toContain('Not allowed: one digit repeated (1111)');
      fireEvent.click(save);

      await waitFor(() => expect(assign).toHaveBeenCalledWith('21', { mode: 'custom', pin: '58203917' }));
      expect(await within(toastRegion()).findByText('PIN saved for Ana Cruz.')).toBeTruthy();
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    });

    it('locks the typed PIN while saving and clears it on Cancel', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace());
      vi.spyOn(timekeepingKiosksApi, 'checkWorkerPin').mockResolvedValue({ available: true });
      const pending = deferred<{ pin: null; mode: 'custom'; credential: AdminKioskCredential }>();
      vi.spyOn(timekeepingKiosksApi, 'assignWorkerPin').mockReturnValue(pending.promise);

      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      fireEvent.click(screen.getByRole('button', { name: 'Assign PIN' }));
      let dialog = await screen.findByRole('dialog');
      fireEvent.click(within(dialog).getByRole('radio', { name: "I'll type one" }));
      fireEvent.change(within(dialog).getByLabelText('PIN (6–8 digits)'), { target: { value: '246810' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());

      fireEvent.click(screen.getByRole('button', { name: 'Assign PIN' }));
      dialog = await screen.findByRole('dialog');
      fireEvent.click(within(dialog).getByRole('radio', { name: "I'll type one" }));
      const input = within(dialog).getByLabelText('PIN (6–8 digits)') as HTMLInputElement;
      expect(input.value).toBe('');
      expect(input.getAttribute('autocomplete')).toBe('off');
      fireEvent.change(input, { target: { value: '739184' } });
      const save = within(dialog).getByRole('button', { name: 'Save PIN' }) as HTMLButtonElement;
      await waitFor(() => expect(save.disabled).toBe(false));
      fireEvent.click(save);
      await waitFor(() => expect(input.readOnly).toBe(true));
      await act(async () => { pending.resolve({ pin: null, mode: 'custom', credential: credential() }); });
    });

    it('keeps a PIN the server refuses on save in the dialog, with the reason', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace());
      vi.spyOn(timekeepingKiosksApi, 'checkWorkerPin').mockResolvedValue({ available: true });
      const assign = vi.spyOn(timekeepingKiosksApi, 'assignWorkerPin').mockRejectedValue(apiError(422, {
        code: 'pin_in_use', error: 'That PIN is already in use at this company. Pick a different one.',
      }));

      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      fireEvent.click(screen.getByRole('button', { name: 'Assign PIN' }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.click(within(dialog).getByRole('radio', { name: "I'll type one" }));
      fireEvent.change(within(dialog).getByLabelText('PIN (6–8 digits)'), { target: { value: '739184' } });
      const save = within(dialog).getByRole('button', { name: 'Save PIN' }) as HTMLButtonElement;
      await waitFor(() => expect(save.disabled).toBe(false));
      fireEvent.click(save);

      await waitFor(() => expect(assign).toHaveBeenCalledTimes(1));
      expect(await within(dialog).findByText('That PIN is already in use at this company. Pick a different one.')).toBeTruthy();
      expect(screen.getByRole('dialog')).toBe(dialog);
      expect((within(dialog).getByLabelText('PIN (6–8 digits)') as HTMLInputElement).value).toBe('739184');
      await waitFor(() => expect(save.disabled).toBe(true));
      expect(screen.getByTestId('worker-status-21').textContent).toBe('');
      expect(within(toastRegion()).queryByText(/PIN saved/)).toBeNull();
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
      await chooseGeneratePin();

      const alert = await screen.findByRole('alert');
      expect(alert.textContent).toContain('PIN only allows at most 100 workers');
      fireEvent.click(within(alert).getByRole('button', { name: 'Switch to worker number + PIN' }));
      await waitFor(() => {
        expect(save).toHaveBeenCalledWith({ identification_mode: 'worker_code_and_pin' });
      });
      expect(await screen.findByText(/Switched to worker number \+ PIN/)).toBeTruthy();
    });

    it('at 99 of 100 PIN-only workers, gives one PIN and says the other two still need one', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        active_credential_count: 99,
        workers: [worker('21', 'Ana Cruz', null), worker('22', 'Ben Santos', null), worker('23', 'Cai Reyes', null)],
        bulk_pins: { repair_count: 0, create_count: 1, skipped_for_limit_count: 2, rotate_count: 99, rotate_slip_count: 100 },
      }));
      const assignAll = vi.spyOn(timekeepingKiosksApi, 'assignAllWorkerPins').mockResolvedValue({
        pins: [{ employee_id: '21', full_name: 'Ana Cruz', worker_code: '1001', credential_id: '30', pin: '482913' }],
        assigned_count: 1,
        created_count: 1,
        skipped_for_limit_count: 2,
      });

      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      expect(screen.getByTestId('workers-pin-count').textContent).toContain('1 worker needs a PIN');
      expect(screen.getByTestId('workers-pin-skipped').textContent).toContain('2 more workers need a PIN');
      fireEvent.click(screen.getByRole('button', { name: /Give PINs to workers who need one/ }));

      await waitFor(() => expect(assignAll).toHaveBeenCalledWith());
      expect(await within(toastRegion()).findByText(/Gave new PINs to 1 worker\. Hand out the slips\. 2 workers still need a PIN, but PIN only is full at 100 workers/)).toBeTruthy();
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
      expect(within(toastRegion()).getByText('Gave new PINs to 1 worker. Hand out the slips.')).toBeTruthy();
      // The slips dialog makes the page inert; the toast stays outside it, above the backdrop.
      expect(toastRegion().closest('[inert]')).toBeNull();
      expect(toastRegion().className).toContain('z-[10000]');
      expect(within(dialog).queryByText('Ben Santos')).toBeNull();
      expect(within(dialog).queryByText(/worker number 1001/i)).toBeNull();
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
      expect(within(toastRegion()).getByText('Changed 2 PINs. Hand out the new slips.')).toBeTruthy();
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
      // It asks first, as Lock all does; nothing is unlocked until the reviewer confirms.
      const confirm = await screen.findByRole('dialog', { name: 'Unlock all time clocks?' });
      expect(unlockAll).not.toHaveBeenCalled();
      fireEvent.click(within(confirm).getByRole('button', { name: /Unlock all time clocks/ }));
      await waitFor(() => expect(unlockAll).toHaveBeenCalled());
      expect(await screen.findByText('Unlocked all time clocks (1). They take sign-ins again.')).toBeTruthy();
      await waitFor(() => expect(screen.queryByText('All time clocks are paused')).toBeNull());
      // Unlock all is gone now, so focus lands on the panel heading instead of the page body.
      await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('heading', { name: 'Paired and pending kiosks' })));
    });

    it('locks every time clock only with a reason, then shows who locked them and why (AP-2)', async () => {
      const managerLock = {
        state: 'paused' as const, scope: 'company' as const, paused_until: null, retry_after_seconds: 3600, requires_manager: true,
        trigger: 'manager_lock' as const, pause_count_24h: 0,
        manager_lock: { locked_at: '2026-12-07T09:00:00+10:00', locked_by: 'Mia Santos', reason: 'Front tablet is missing' },
      };
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace')
        .mockResolvedValueOnce(workspace())
        .mockResolvedValue(workspace({ company_lock: managerLock }));
      const lockAll = vi.spyOn(timekeepingKiosksApi, 'lockAllDevices').mockResolvedValue({
        locked: true, already_locked: false, devices_count: 1, lock_event_id: '55', company_lock: managerLock,
      });

      renderPage();
      fireEvent.click(await screen.findByRole('button', { name: /^Lock all time clocks$/ }));
      const dialog = await screen.findByRole('dialog');
      const submit = within(dialog).getByRole('button', { name: /Lock all time clocks/ }) as HTMLButtonElement;
      // A blank or spaces-only reason can't be sent.
      expect(submit.disabled).toBe(true);
      fireEvent.change(within(dialog).getByLabelText('Reason (required)'), { target: { value: '   ' } });
      expect(submit.disabled).toBe(true);
      expect(lockAll).not.toHaveBeenCalled();

      fireEvent.change(within(dialog).getByLabelText('Reason (required)'), { target: { value: '  Front tablet is missing ' } });
      fireEvent.click(submit);
      await waitFor(() => expect(lockAll).toHaveBeenCalledWith('Front tablet is missing'));
      expect(await screen.findByText('Locked all time clocks (1). No one can sign in until you unlock them.')).toBeTruthy();

      const banner = await screen.findByTestId('kiosk-manager-lock');
      expect(banner.textContent).toContain('All time clocks are locked');
      expect(banner.textContent).toContain('Mia Santos locked them');
      // In the site's zone, like the device rows (9:00 AM Guam, whatever the test machine's zone).
      expect(banner.textContent).toContain('on Mon, Dec 7, 9:00 AM');
      expect(banner.textContent).toContain('Reason: Front tablet is missing');
      // Never the wrong-PIN wording, and Lock all hides while the lock lasts.
      expect(screen.queryByText('All time clocks are paused')).toBeNull();
      expect(screen.queryByText(/possible PIN guessing/)).toBeNull();
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      expect(within(screen.getByTestId('kiosk-lock-actions')).queryByRole('button', { name: /^Lock all time clocks$/ })).toBeNull();
      expect(within(screen.getByTestId('kiosk-lock-actions')).getByRole('button', { name: /Unlock all time clocks/ })).toBeTruthy();
      // The tab counts a manager lock as locked, never with the wrong-PIN word "paused".
      const badge = screen.getByTestId('kiosk-tab-count-devices');
      expect(badge.textContent).toBe('1 locked');
      expect(badge.getAttribute('aria-label')).toBe('1 locked');
    });

    it('offers Unlock all time clocks only while something is locked, and Cancel keeps the lock', async () => {
      const managerLock = {
        state: 'paused' as const, scope: 'company' as const, paused_until: null, retry_after_seconds: 3600, requires_manager: true,
        trigger: 'manager_lock' as const, pause_count_24h: 0,
        manager_lock: { locked_at: '2026-12-07T09:00:00+10:00', locked_by: 'Demo Admin', reason: 'Front tablet is missing' },
      };
      const getWorkspace = vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace());
      const unlockAll = vi.spyOn(timekeepingKiosksApi, 'unlockAllDevices').mockResolvedValue({ unlocked: true, devices_count: 1 });
      const first = renderPage();
      await screen.findByRole('button', { name: /^Lock all time clocks$/ });
      expect(screen.queryByRole('button', { name: /Unlock all time clocks/ })).toBeNull();
      first.unmount();

      getWorkspace.mockResolvedValue(workspace({ company_lock: managerLock }));
      renderPage();
      fireEvent.click(await screen.findByRole('button', { name: /Unlock all time clocks/ }));
      const confirm = await screen.findByRole('dialog', { name: 'Unlock all time clocks?' });
      expect(confirm.textContent).toContain('Locked because: Front tablet is missing');
      fireEvent.click(within(confirm).getByRole('button', { name: 'Cancel' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      expect(unlockAll).not.toHaveBeenCalled();
      // Cancel leaves the button in place, so focus goes back to it.
      await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('button', { name: /Unlock all time clocks/ })));
      expect(screen.getByTestId('kiosk-manager-lock')).toBeTruthy();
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

    it('allows one-click Renew past 90 days up to 1 year, handles no-op renew accurately, guards double-submit, and blocks 365-day setups', async () => {
      const longLived = {
        ...device,
        id: '11',
        name: 'Back Tablet',
        paired_at: iso(-85 * DAY),
        expires_at: iso(5 * DAY),
        renew_limit_at: iso(280 * DAY),
        renewable: true,
      };
      const annualTablet = {
        ...device,
        id: '12',
        name: 'Annual Tablet',
        paired_at: iso(-10 * DAY),
        expires_at: iso(355 * DAY),
        renew_limit_at: iso(355 * DAY),
        renewable: false,
      };
      const pendingRenew = deferred<{ device: AdminKioskDevice; extended: boolean }>();
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        settings: { identification_mode: 'pin_only', pin_length: 6, break_types: ['paid_rest', 'unpaid_meal'], pairing_duration_days: 30, configured: true },
        devices: [device, longLived, annualTablet],
      }));
      const renewSpy = vi.spyOn(timekeepingKiosksApi, 'renewDevice')
        .mockReturnValueOnce(pendingRenew.promise)
        .mockResolvedValueOnce({
          device: { ...device, expires_at: '2027-06-03T08:00:00+10:00' },
          extended: false,
        })
        .mockRejectedValueOnce(apiError(422, {
          code: 'renew_not_allowed',
          error: 'This kiosk can’t be renewed.',
          reason: 'pairing_age_limit',
        }));

      renderPage();
      const longRow = await screen.findByTestId('device-row-11');
      const longRenewBtn = within(longRow).getByRole('button', { name: 'Renew' }) as HTMLButtonElement;
      expect(longRenewBtn.disabled).toBe(false);
      expect(longRenewBtn.className).toContain('min-h-11');

      // 365-day setup is non-renewable once paired and prompts re-pairing by the 1-year limit.
      const annualRow = screen.getByTestId('device-row-12');
      expect((within(annualRow).getByRole('button', { name: 'Renew' }) as HTMLButtonElement).disabled).toBe(true);
      expect(within(annualRow).getByText(/Set up again by .* with a new code \(1-year limit\)\./)).toBeTruthy();

      // Rapid double-click only sends one renew request.
      fireEvent.click(longRenewBtn);
      fireEvent.click(longRenewBtn);
      expect(renewSpy).toHaveBeenCalledTimes(1);
      await act(async () => {
        pendingRenew.resolve({ device: { ...longLived, expires_at: '2027-03-11T08:00:00+10:00' }, extended: true });
      });
      expect(await screen.findByText('Renewed "Back Tablet". Setup now ends Mar 11, 2027.')).toBeTruthy();

      // No-op renew (extended: false) explains why expiry didn't move instead of saying "Renewed ...".
      const row = screen.getByTestId('device-row-10');
      fireEvent.click(within(row).getByRole('button', { name: 'Renew' }));
      expect(await screen.findByText(
        'Lobby Tablet already runs through Jun 3, 2027, which is longer than the current 30-day setting.',
      )).toBeTruthy();
      expect(screen.queryByText(/Renewed "Lobby Tablet"/)).toBeNull();

      // Server 422 pairing_age_limit explains the 1-year limit inline.
      fireEvent.click(within(row).getByRole('button', { name: 'Renew' }));
      await waitFor(() => {
        expect(screen.getByTestId('device-feedback-10').textContent)
          .toBe('This time clock has reached its 1-year limit, so it must be set up again with a new code.');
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
      vi.spyOn(timekeepingKiosksApi, 'listUnsavedActions').mockResolvedValue({
        unsaved_actions: [unsavedEntry, { ...unsavedEntry, id: 'i2' }],
        next_cursor: null,
      });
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
      const region = toastRegion();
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
  describe('review fixes', () => {
    it('sends one assignment when Generate PIN is clicked twice', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace());
      const pending = deferred<{ pin: string; credential: AdminKioskCredential }>();
      const assign = vi.spyOn(timekeepingKiosksApi, 'assignWorkerPin').mockReturnValue(pending.promise);
      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      fireEvent.click(screen.getByRole('button', { name: 'Assign PIN' }));
      const submit = await screen.findByRole('button', { name: 'Generate PIN' });
      fireEvent.click(submit);
      fireEvent.click(submit);
      await waitFor(() => expect(assign).toHaveBeenCalledTimes(1));
      pending.resolve({ pin: '246810', credential: credential() });
      expect(await screen.findByText('246 810')).toBeTruthy();
      expect(assign).toHaveBeenCalledTimes(1);
    });

    it('keeps a PIN request owned when the admin switches tabs mid-assign', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace());
      const pending = deferred<{ pin: string; credential: AdminKioskCredential }>();
      const assign = vi.spyOn(timekeepingKiosksApi, 'assignWorkerPin').mockReturnValue(pending.promise);
      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      fireEvent.click(screen.getByRole('button', { name: 'Assign PIN' }));
      await chooseGeneratePin();
      await waitFor(() => expect(assign).toHaveBeenCalledTimes(1));

      fireEvent.click(screen.getByRole('tab', { name: /Settings/ }));
      fireEvent.click(screen.getByRole('tab', { name: /Workers/ }));
      const again = screen.getByRole('button', { name: /Working/ }) as HTMLButtonElement;
      expect(again.disabled).toBe(true);
      fireEvent.click(again);
      expect(assign).toHaveBeenCalledTimes(1);

      pending.resolve({ pin: '246810', credential: credential() });
      expect(await screen.findByText('246 810')).toBeTruthy();
    });

    it('does not restore "Copied." on the next slip batch after Done', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace());
      vi.spyOn(timekeepingKiosksApi, 'assignWorkerPin').mockResolvedValue({ pin: '246810', credential: credential() });
      const copy = deferred<void>();
      Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText: vi.fn(() => copy.promise) } });
      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      fireEvent.click(screen.getByRole('button', { name: 'Assign PIN' }));
      await chooseGeneratePin();
      await screen.findByText('PIN slip for Ana Cruz');
      const dialog = await screen.findByRole('dialog');
      fireEvent.click(within(dialog).getByRole('button', { name: 'Copy' }));
      fireEvent.click(within(dialog).getByRole('button', { name: 'Done' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      fireEvent.click(screen.getByRole('button', { name: 'Assign PIN' }));
      await chooseGeneratePin();
      await screen.findByText('PIN slip for Ana Cruz');
      await screen.findByRole('dialog');
      copy.resolve();
      await Promise.resolve();
      await Promise.resolve();
      expect(screen.getByTestId('pin-slip-status').textContent).toBe('');
    });

    it('shows the server limit in the PIN-only warning and ignores expired timed pauses', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        pin_only_limit: 50,
        pin_only_warning_at: 40,
        active_credential_count: 45,
        devices: [{ ...device, lock: { state: 'paused', scope: 'device', paused_until: iso(-60_000), retry_after_seconds: 0, requires_manager: false } }],
      }));
      renderPage('/timekeeping-kiosks?tab=settings');
      await screen.findByText('Sign-in settings');
      fireEvent.click(screen.getByRole('radio', { name: /PIN only/ }));
      expect(screen.getByText(/PIN-only limit of 50 workers/)).toBeTruthy();
      expect(screen.queryByTestId('kiosk-tab-count-devices')).toBeNull();
    });
  });

  describe('PIN slips are never lost or left behind', () => {
    async function openSlip() {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace());
      vi.spyOn(timekeepingKiosksApi, 'assignWorkerPin').mockResolvedValue({ pin: '246810', credential: credential() });
      const view = renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      fireEvent.click(screen.getByRole('button', { name: 'Assign PIN' }));
      await chooseGeneratePin();
      await screen.findByText('PIN slip for Ana Cruz');
      const dialog = await screen.findByRole('dialog');
      return { view, dialog };
    }

    it('survives a backdrop click and Escape, and closes only on Done', async () => {
      const { dialog } = await openSlip();
      const portal = document.querySelector('[data-dialog-portal]') as HTMLElement;
      fireEvent.click(document.querySelector('[data-dialog-backdrop]') as HTMLElement);
      fireEvent.click(portal.children[1] as HTMLElement);
      fireEvent.keyDown(document, { key: 'Escape' });
      expect(screen.getByRole('dialog')).toBe(dialog);
      expect(screen.getByText('246 810')).toBeTruthy();

      fireEvent.click(within(dialog).getByRole('button', { name: 'Done' }));
      await waitFor(() => expect(screen.queryByText('246 810')).toBeNull());
    });

    it('removes the plaintext print frame at once on Done and keeps only one frame', async () => {
      const frames = stubPrintFrames();
      try {
        const { dialog } = await openSlip();
        const print = within(dialog).getByRole('button', { name: /Print slips/ });
        fireEvent.click(print);
        fireEvent.click(print);
        expect(frames.print).toHaveBeenCalledTimes(2);
        expect(document.querySelectorAll('iframe')).toHaveLength(1);
        expect(frames.bodies[0].innerHTML).toBe('');
        expect(frames.bodies[1].innerHTML).toContain('246 810');

        fireEvent.click(within(dialog).getByRole('button', { name: 'Done' }));
        expect(document.querySelectorAll('iframe')).toHaveLength(0);
        expect(frames.bodies[1].innerHTML).toBe('');
      } finally {
        frames.restore();
      }
    });

    it('removes the plaintext print frame when the page unmounts', async () => {
      const frames = stubPrintFrames();
      try {
        const { view, dialog } = await openSlip();
        fireEvent.click(within(dialog).getByRole('button', { name: /Print slips/ }));
        expect(document.querySelectorAll('iframe')).toHaveLength(1);
        view.unmount();
        expect(document.querySelectorAll('iframe')).toHaveLength(0);
        expect(frames.bodies[0].innerHTML).toBe('');
      } finally {
        frames.restore();
      }
    });

    it('keeps the copy result below the buttons', async () => {
      Object.defineProperty(navigator, 'clipboard', { value: { writeText: vi.fn().mockResolvedValue(undefined) }, configurable: true });
      const { dialog } = await openSlip();
      const done = within(dialog).getByRole('button', { name: 'Done' });
      const status = within(dialog).getByTestId('pin-slip-status');
      expect(done.compareDocumentPosition(status) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
      const before = { index: docIndex(done), className: done.className };
      fireEvent.click(within(dialog).getByRole('button', { name: 'Copy' }));
      await waitFor(() => expect(status.textContent).toContain('Copied'));
      expectUnmoved(done, before);
    });
  });

  describe('double Enter never repeats a request', () => {
    it('rotates all PINs once and locks the confirm field while it runs', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        workers: [
          worker('21', 'Ana Cruz', credential()),
          worker('22', 'Ben Santos', credential({ id: '31', employee_id: '22', worker_code: '1002' })),
        ],
      }));
      const gate = deferred<Awaited<ReturnType<typeof timekeepingKiosksApi.assignAllWorkerPins>>>();
      const assignAll = vi.spyOn(timekeepingKiosksApi, 'assignAllWorkerPins').mockReturnValue(gate.promise);

      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      fireEvent.click(screen.getByRole('button', { name: /Rotate all PINs/ }));
      const dialog = await screen.findByRole('dialog');
      const input = within(dialog).getByLabelText(/Type ROTATE 2 to confirm/) as HTMLInputElement;
      fireEvent.change(input, { target: { value: 'ROTATE 2' } });
      const form = input.closest('form') as HTMLFormElement;
      fireEvent.submit(form);
      fireEvent.submit(form);

      expect(assignAll).toHaveBeenCalledTimes(1);
      expect(input.readOnly).toBe(true);
      gate.resolve({ pins: [], assigned_count: 0 });
      expect(await screen.findByText('No worker had a PIN to change.')).toBeTruthy();
    });

    it('creates one pairing code and saves one worker PIN per submit', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        settings: { identification_mode: 'worker_code_and_pin', break_types: ['paid_rest'] },
      }));
      const createGate = deferred<Awaited<ReturnType<typeof timekeepingKiosksApi.createDevice>>>();
      const create = vi.spyOn(timekeepingKiosksApi, 'createDevice').mockReturnValue(createGate.promise);
      const saveGate = deferred<Awaited<ReturnType<typeof timekeepingKiosksApi.configureWorkerCredential>>>();
      const save = vi.spyOn(timekeepingKiosksApi, 'configureWorkerCredential').mockReturnValue(saveGate.promise);

      renderPage();
      await screen.findByTestId('device-row-10');
      const name = screen.getByLabelText('Kiosk name') as HTMLInputElement;
      fireEvent.change(name, { target: { value: 'Back Desk' } });
      const pairForm = name.closest('form') as HTMLFormElement;
      fireEvent.submit(pairForm);
      fireEvent.submit(pairForm);
      expect(create).toHaveBeenCalledTimes(1);
      expect(name.readOnly).toBe(true);
      createGate.resolve({ device: { ...device, id: '11', name: 'Back Desk' }, pairing_code: 'K7M9P-2Q4WX', pairing_expires_at: iso(60_000) });
      await screen.findByText('K7M9P-2Q4WX');

      fireEvent.click(screen.getByRole('tab', { name: /Workers/ }));
      fireEvent.click(await screen.findByRole('button', { name: 'Set PIN' }));
      const pin = screen.getByLabelText(/PIN \(4–8 digits\)/) as HTMLInputElement;
      expect(pin.getAttribute('autocomplete')).toBe('new-password');
      fireEvent.change(pin, { target: { value: '1234' } });
      const form = pin.closest('form') as HTMLFormElement;
      fireEvent.submit(form);
      fireEvent.submit(form);
      expect(save).toHaveBeenCalledTimes(1);
      expect(pin.readOnly).toBe(true);
      saveGate.resolve({ credential: credential() });
      expect(await screen.findByText('Saved worker kiosk credential.')).toBeTruthy();
    });

    it('marks an entry handled once', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({ unsaved_open_count: 1 }));
      vi.spyOn(timekeepingKiosksApi, 'listUnsavedActions').mockResolvedValue({ unsaved_actions: [unsavedEntry], next_cursor: null });
      const gate = deferred<Awaited<ReturnType<typeof timekeepingKiosksApi.handleUnsavedAction>>>();
      const handle = vi.spyOn(timekeepingKiosksApi, 'handleUnsavedAction').mockReturnValue(gate.promise);

      renderPage('/timekeeping-kiosks?tab=unsaved');
      fireEvent.click(within(await screen.findByTestId('unsaved-row-i1')).getByRole('button', { name: 'Mark handled' }));
      const dialog = await screen.findByRole('dialog');
      const note = within(dialog).getByLabelText('Note (optional)') as HTMLTextAreaElement;
      const form = note.closest('form') as HTMLFormElement;
      fireEvent.submit(form);
      fireEvent.submit(form);
      expect(handle).toHaveBeenCalledTimes(1);
      expect(note.readOnly).toBe(true);
      gate.resolve({});
      await waitFor(() => expect(screen.queryByTestId('unsaved-row-i1')).toBeNull());
    });
  });

  describe('rotate and Give PINs wording', () => {
    it('says Rotate 1 PIN and that every active worker gets one', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        workers: [worker('21', 'Ana Cruz', credential()), worker('22', 'Ben Santos', credential({ id: '31', employee_id: '22', pin_assigned: false }))],
        active_credential_count: 2,
      }));
      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      fireEvent.click(screen.getByRole('button', { name: /Rotate all PINs/ }));
      const dialog = await screen.findByRole('dialog');
      expect(within(dialog).getByRole('button', { name: 'Rotate 1 PIN' })).toBeTruthy();
      expect(dialog.textContent).toContain('Every active worker who isn’t setting their own PIN gets a new PIN, including any who don’t have one yet.');
      expect(dialog.textContent).toContain('1 current PIN stops working right away');
      expect(dialog.textContent).toContain('hand out 2 new slips');
      const submit = within(dialog).getByRole('button', { name: 'Rotate 1 PIN' });
      expect(within(dialog).getByTestId('rotate-status').compareDocumentPosition(submit) & Node.DOCUMENT_POSITION_PRECEDING).toBeTruthy();
    });

    it('warns that PINs may have changed after a network error, and reloads', async () => {
      const get = vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        workers: [worker('21', 'Ana Cruz', credential())],
      }));
      vi.spyOn(timekeepingKiosksApi, 'assignAllWorkerPins').mockRejectedValue(new TypeError('Failed to fetch'));

      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      fireEvent.click(screen.getByRole('button', { name: /Rotate all PINs/ }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText(/Type ROTATE 1 to confirm/), { target: { value: 'ROTATE 1' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Rotate 1 PIN' }));

      await waitFor(() => expect(within(dialog).getByTestId('rotate-status').textContent).toContain('may already have changed'));
      await waitFor(() => expect(get).toHaveBeenCalledTimes(2));
    });

    it('warns the same way when Give PINs loses the network', async () => {
      const get = vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace());
      vi.spyOn(timekeepingKiosksApi, 'assignAllWorkerPins').mockRejectedValue(new TypeError('Failed to fetch'));

      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      fireEvent.click(screen.getByRole('button', { name: /Give PINs to workers who need one/ }));
      expect(await screen.findByText(/Some PINs may already have changed\. Check the Workers list/)).toBeTruthy();
      await waitFor(() => expect(get).toHaveBeenCalledTimes(2));
    });
  });

  describe('stale rows reload on a conflict', () => {
    const paused: AdminKioskDevice = {
      ...device,
      lock: { state: 'paused', scope: 'device', paused_until: iso(15 * 60_000), retry_after_seconds: 900, requires_manager: false },
    };

    it('reloads after a failed unlock or renew on a time clock', async () => {
      const get = vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({ devices: [paused] }));
      vi.spyOn(timekeepingKiosksApi, 'unlockDevice').mockRejectedValue(apiError(404, { error: 'Kiosk not found.' }));
      vi.spyOn(timekeepingKiosksApi, 'renewDevice').mockRejectedValue(apiError(422, { code: 'renew_not_allowed', error: 'No', reason: 'revoked' }));

      renderPage();
      const row = await screen.findByTestId('device-row-10');
      fireEvent.click(within(row).getByRole('button', { name: 'Unlock' }));
      await waitFor(() => expect(screen.getByTestId('device-feedback-10').textContent).toBe('Kiosk not found.'));
      await waitFor(() => expect(get).toHaveBeenCalledTimes(2));

      fireEvent.click(within(screen.getByTestId('device-row-10')).getByRole('button', { name: 'Renew' }));
      await waitFor(() => expect(screen.getByTestId('device-feedback-10').textContent).toBe('This time clock was revoked, so it can’t be renewed.'));
      await waitFor(() => expect(get).toHaveBeenCalledTimes(3));
    });

    it('reloads after a failed worker unlock or disable', async () => {
      const locked = credential({ locked_until: iso(10 * 60_000) });
      const get = vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        settings: { identification_mode: 'worker_code_and_pin', break_types: ['paid_rest'] },
        workers: [worker('21', 'Ana Cruz', locked)],
      }));
      vi.spyOn(timekeepingKiosksApi, 'unlockWorkerCredential').mockRejectedValue(apiError(404, { error: 'Kiosk credential not found for this worker.' }));
      vi.spyOn(timekeepingKiosksApi, 'disableWorkerCredential').mockRejectedValue(apiError(409, { error: 'Already disabled.' }));

      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText(/Locked until/);
      fireEvent.click(screen.getByRole('button', { name: 'Unlock' }));
      await waitFor(() => expect(screen.getByTestId('worker-status-21').textContent).toContain('not found'));
      await waitFor(() => expect(get).toHaveBeenCalledTimes(2));
      fireEvent.click(screen.getByRole('button', { name: 'Disable' }));
      await waitFor(() => expect(screen.getByTestId('worker-status-21').textContent).toBe('Already disabled.'));
      await waitFor(() => expect(get).toHaveBeenCalledTimes(3));
    });

    it('reloads after a failed PIN assignment', async () => {
      const get = vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace());
      vi.spyOn(timekeepingKiosksApi, 'assignWorkerPin').mockRejectedValue(apiError(422, { error: 'Worker is not eligible.' }));
      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      fireEvent.click(screen.getByRole('button', { name: 'Assign PIN' }));
      await chooseGeneratePin();
      await waitFor(() => expect(screen.getByTestId('worker-status-21').textContent).toBe('Worker is not eligible.'));
      await waitFor(() => expect(get).toHaveBeenCalledTimes(2));
    });

    it('does not reload for an ordinary server error', async () => {
      const get = vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({ devices: [paused] }));
      vi.spyOn(timekeepingKiosksApi, 'unlockDevice').mockRejectedValue(apiError(500, { error: 'Boom.' }));
      renderPage();
      fireEvent.click(within(await screen.findByTestId('device-row-10')).getByRole('button', { name: 'Unlock' }));
      await waitFor(() => expect(screen.getByTestId('device-feedback-10').textContent).toBe('Boom.'));
      expect(get).toHaveBeenCalledTimes(1);
    });
  });

  describe('UI-07: one row’s feedback never shifts another row', () => {
    it('keeps a worker row’s alert when another row is tapped', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        workers: [worker('21', 'Ana Cruz', null), worker('22', 'Ben Santos', null)],
      }));
      vi.spyOn(timekeepingKiosksApi, 'assignWorkerPin')
        .mockRejectedValueOnce(apiError(422, { code: 'pin_only_size_limit', error: 'Too many.', limit: 100 }))
        .mockRejectedValueOnce(apiError(403, { error: 'Not allowed.' }));

      renderPage('/timekeeping-kiosks?tab=workers');
      await screen.findByText('Ana Cruz');
      const [first, second] = screen.getAllByRole('button', { name: 'Assign PIN' });
      fireEvent.click(first);
      await chooseGeneratePin();
      const alert = await screen.findByRole('alert');
      const secondBefore = { index: docIndex(second), className: second.className };

      fireEvent.click(second);
      await chooseGeneratePin();
      await waitFor(() => expect(screen.getByTestId('worker-status-22').textContent).toBe('Not allowed.'));
      expect(alert.isConnected).toBe(true);
      expect(alert.textContent).toContain('PIN only allows at most 100 workers');
      expectUnmoved(second, secondBefore);
    });

    it('keeps each time clock’s own error', async () => {
      const paused = (id: string, name: string): AdminKioskDevice => ({
        ...device,
        id,
        name,
        lock: { state: 'paused', scope: 'device', paused_until: iso(15 * 60_000), retry_after_seconds: 900, requires_manager: false },
      });
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({ devices: [paused('10', 'Lobby Tablet'), paused('11', 'Back Tablet')] }));
      vi.spyOn(timekeepingKiosksApi, 'unlockDevice')
        .mockRejectedValueOnce(apiError(500, { error: 'First failed.' }))
        .mockRejectedValueOnce(apiError(500, { error: 'Second failed.' }));

      renderPage();
      fireEvent.click(within(await screen.findByTestId('device-row-10')).getByRole('button', { name: 'Unlock' }));
      await waitFor(() => expect(screen.getByTestId('device-feedback-10').textContent).toBe('First failed.'));
      fireEvent.click(within(screen.getByTestId('device-row-11')).getByRole('button', { name: 'Unlock' }));
      await waitFor(() => expect(screen.getByTestId('device-feedback-11').textContent).toBe('Second failed.'));
      expect(screen.getByTestId('device-feedback-10').textContent).toBe('First failed.');
    });

    it('keeps the toast live region mounted at the top of the screen', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace());
      renderPage();
      await screen.findByTestId('device-row-10');
      const region = toastRegion();
      // The shared feedback region: portaled to the body, so dialogs never cover it.
      expect(region.hasAttribute('data-feedback-portal')).toBe(true);
      expect(region.parentElement).toBe(document.body);
      expect(region.className).toContain('fixed');
      expect(region.className).toContain('top-(--feedback-top)');
      expect(region.className).not.toContain('bottom-');
      expect(region.textContent).toBe('');
    });

    it('puts dialog error text below the buttons', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({ unsaved_open_count: 1 }));
      vi.spyOn(timekeepingKiosksApi, 'listUnsavedActions').mockResolvedValue({ unsaved_actions: [unsavedEntry], next_cursor: null });
      vi.spyOn(timekeepingKiosksApi, 'handleUnsavedAction').mockRejectedValue(apiError(500, { error: 'A long failure that wraps onto a second line.' }));

      renderPage('/timekeeping-kiosks?tab=unsaved');
      fireEvent.click(within(await screen.findByTestId('unsaved-row-i1')).getByRole('button', { name: 'Mark handled' }));
      const dialog = await screen.findByRole('dialog');
      const submit = within(dialog).getByRole('button', { name: 'Mark handled' });
      const before = { index: docIndex(submit), className: submit.className };
      fireEvent.click(submit);
      const error = await within(dialog).findByText('A long failure that wraps onto a second line.');
      expect(submit.compareDocumentPosition(error) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
      expectUnmoved(submit, before);
    });
  });

  describe('Didn’t save list edge cases', () => {
    it('offers Load more items instead of "Nothing to follow up" while pages remain', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({ unsaved_open_count: 2 }));
      const list = vi.spyOn(timekeepingKiosksApi, 'listUnsavedActions')
        .mockResolvedValueOnce({ unsaved_actions: [unsavedEntry], next_cursor: 'c2' })
        .mockResolvedValueOnce({ unsaved_actions: [{ ...unsavedEntry, id: 'i2' }], next_cursor: null });
      vi.spyOn(timekeepingKiosksApi, 'handleUnsavedAction').mockResolvedValue({});

      renderPage('/timekeeping-kiosks?tab=unsaved');
      fireEvent.click(within(await screen.findByTestId('unsaved-row-i1')).getByRole('button', { name: 'Mark handled' }));
      fireEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Mark handled' }));
      await waitFor(() => expect(screen.queryByTestId('unsaved-row-i1')).toBeNull());

      expect(screen.queryByText(/Nothing to follow up/)).toBeNull();
      fireEvent.click(screen.getByRole('button', { name: 'Load more items' }));
      expect(await screen.findByTestId('unsaved-row-i2')).toBeTruthy();
      expect(list).toHaveBeenLastCalledWith({ state: 'open', cursor: 'c2' });
    });

    it('corrects the badge when the full open list is shorter than the count', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({ unsaved_open_count: 5 }));
      vi.spyOn(timekeepingKiosksApi, 'listUnsavedActions').mockResolvedValue({ unsaved_actions: [unsavedEntry], next_cursor: null });

      renderPage();
      await screen.findByTestId('device-row-10');
      expect(screen.getByTestId('kiosk-tab-count-unsaved').textContent).toBe('5');
      fireEvent.click(screen.getByRole('tab', { name: /Didn’t save/ }));
      await screen.findByTestId('unsaved-row-i1');
      await waitFor(() => expect(screen.getByTestId('kiosk-tab-count-unsaved').textContent).toBe('1'));
    });

    it('does not leave Load more stuck after the filter changes mid-load', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({ unsaved_open_count: 2 }));
      const more = deferred<Awaited<ReturnType<typeof timekeepingKiosksApi.listUnsavedActions>>>();
      vi.spyOn(timekeepingKiosksApi, 'listUnsavedActions').mockImplementation(async (params) => {
        if (params.cursor === 'c2') return more.promise;
        if (params.state === 'handled') return { unsaved_actions: [{ ...unsavedEntry, id: 'h1', handled: { at: '2026-12-07T01:00:00Z', by: 'Lee', note: null } }], next_cursor: 'h2' };
        return { unsaved_actions: [unsavedEntry], next_cursor: 'c2' };
      });

      renderPage('/timekeeping-kiosks?tab=unsaved');
      await screen.findByTestId('unsaved-row-i1');
      fireEvent.click(screen.getByRole('button', { name: 'Load more items' }));
      expect(await screen.findByRole('button', { name: /Loading more/ })).toBeTruthy();

      fireEvent.click(screen.getByRole('button', { name: 'Handled' }));
      await screen.findByTestId('unsaved-row-h1');
      const loadMore = screen.getByRole('button', { name: 'Load more items' }) as HTMLButtonElement;
      expect(loadMore.disabled).toBe(false);
      more.resolve({ unsaved_actions: [{ ...unsavedEntry, id: 'late' }], next_cursor: null });
      await Promise.resolve();
      expect(screen.queryByTestId('unsaved-row-late')).toBeNull();
      expect(screen.getByRole('button', { name: 'Load more items' })).toBeTruthy();
    });
  });

  describe('device pause precedence and Unlock all', () => {
    it('shows a manager-only device pause ahead of a timed company pause', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        company_lock: { state: 'paused', scope: 'company', paused_until: iso(10 * 60_000), retry_after_seconds: 600, requires_manager: false },
        devices: [{
          ...device,
          lock: { state: 'paused', scope: 'device', paused_until: null, retry_after_seconds: 3600, requires_manager: true },
        }],
      }));
      renderPage();
      const row = await screen.findByTestId('device-row-10');
      expect(within(row).getByText('Manager unlock required')).toBeTruthy();
      expect(within(row).getByRole('button', { name: 'Unlock' })).toBeTruthy();
    });

    it('keeps Unlock all time clocks while the company is paused with only revoked time clocks', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        company_lock: { state: 'paused', scope: 'company', paused_until: null, retry_after_seconds: 3600, requires_manager: true },
        devices: [{ ...device, status: 'revoked', revoked_at: iso(-DAY) }],
      }));
      renderPage();
      await screen.findByText('All time clocks are paused');
      expect(screen.getByRole('button', { name: /Unlock all time clocks/ })).toBeTruthy();
    });

    it('uses renew_limit_at from the server when it sends one', async () => {
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValue(workspace({
        devices: [{ ...device, paired_at: iso(-10 * DAY), expires_at: iso(5 * DAY), renew_limit_at: iso(5 * DAY) }],
      }));
      renderPage();
      const row = await screen.findByTestId('device-row-10');
      expect((within(row).getByRole('button', { name: 'Renew' }) as HTMLButtonElement).disabled).toBe(true);
      expect(within(row).getByText(/Set up again by .* with a new code \(1-year limit\)\./)).toBeTruthy();
    });

    it('hides Change site while the module is paused and updates an active pairing banner when a pending kiosk moves', async () => {
      const secondSite = { id: '6', name: 'Hagatna Annex', code: 'HAG', timezone: 'Pacific/Guam', status: 'active' as const };
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace').mockResolvedValueOnce(workspace({
        module_open: false,
        sites: [workspace().sites[0], secondSite],
      }));
      const firstRender = renderPage();
      const pausedRow = await screen.findByTestId('device-row-10');
      expect(within(pausedRow).queryByRole('button', { name: 'Change site' })).toBeNull();
      firstRender.unmount();

      const pendingDevice: AdminKioskDevice = {
        ...device,
        id: '11',
        name: 'Back Desk',
        status: 'pending_pairing',
        paired_at: null,
        expires_at: null,
        pairing_expires_at: iso(15 * 60_000),
      };
      const movedPending: AdminKioskDevice = {
        ...pendingDevice,
        id: '12',
        site_id: '6',
        site_name: 'Hagatna Annex',
      };
      vi.spyOn(timekeepingKiosksApi, 'getWorkspace')
        .mockResolvedValueOnce(workspace({ sites: [workspace().sites[0], secondSite], devices: [] }))
        .mockResolvedValueOnce(workspace({ sites: [workspace().sites[0], secondSite], devices: [pendingDevice] }))
        .mockResolvedValue(workspace({ sites: [workspace().sites[0], secondSite], devices: [movedPending] }));
      vi.spyOn(timekeepingKiosksApi, 'createDevice').mockResolvedValue({
        device: pendingDevice,
        pairing_code: 'M0V3-C0DE',
        pairing_expires_at: iso(15 * 60_000),
      });
      vi.spyOn(timekeepingKiosksApi, 'changeDeviceSite').mockResolvedValue({ device: movedPending });

      renderPage();
      fireEvent.change(await screen.findByLabelText('Kiosk name'), { target: { value: 'Back Desk' } });
      fireEvent.click(screen.getByRole('button', { name: 'Create pairing code' }));
      expect(await screen.findByText(/Back Desk \(Tamuning Clinic\)/)).toBeTruthy();

      const pendingRow = await screen.findByTestId('device-row-11');
      fireEvent.click(within(pendingRow).getByRole('button', { name: 'Change site' }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.click(within(dialog).getByRole('button', { name: 'Move time clock' }));

      expect(await screen.findByText(/Back Desk \(Hagatna Annex\)/)).toBeTruthy();
    });
  });
});
